#!/usr/bin/env python3
"""Runs `orca` on the host for an agent that lives inside a Docker Sandbox.

The wrapper starts one broker per agent launch, so the broker inherits that agent's
ORCA_* environment (session id, terminal handle, hook token) and every `orca` call made
from inside the sandbox acts as that agent. It listens on 127.0.0.1 only; the sandbox
reaches it through host.docker.internal with a rule scoped to its own sandbox, and each
request must carry the per-launch token.

Only a short allowlist of `orca` subcommands is served (what a worker needs to report to its
coordinator and to look at its own state); everything else is refused before `orca` runs, so a
hostile repo or prompt cannot use the broker to act on the host. `cwd` must lie inside the
sandbox's mounts, listed in ORCA_SBX_BROKER_ROOTS.

Each subcommand has its own list of accepted flags (anything else is refused), the `orca` child
gets a minimal explicit environment, files the sandbox names (`--body-file`, `--note-file`) are
opened without following links and handed to `orca` as private copies, and the working
directory is passed as an open descriptor, so nothing the sandbox swaps afterwards is used.
The broker dies with its parent (PR_SET_PDEATHSIG); the launcher passes its pid in
ORCA_SBX_BROKER_PARENT so that a launcher that died before the broker started is noticed.

Prints the chosen port on the first line of stdout, then serves until killed.
"""
import ctypes
import hmac
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = os.environ.pop("ORCA_SBX_BROKER_TOKEN", "")
ORCA = os.environ.get("ORCA_CLI_COMMAND") or "orca"
ROOTS = [
    os.path.realpath(root)
    for root in os.environ.pop("ORCA_SBX_BROKER_ROOTS", "").split(os.pathsep)
    if root
]
# Where private copies of the files the sandbox names are written (the launcher cleans it up
# if this process is killed); a fresh private folder when run on its own.
COPY_DIR = os.environ.pop("ORCA_SBX_BROKER_COPY_DIR", "")
# The pid of the launcher that started this broker, as the launcher itself knows it. Reading
# our own parent after start-up is too late: if the launcher died in between, that would be
# whoever adopted us.
PARENT = os.environ.pop("ORCA_SBX_BROKER_PARENT", "")
MAX_BODY = 8 * 1024 * 1024
MAX_FILE = 8 * 1024 * 1024
# All the files one request makes the broker copy, together: the folder they go to is a tmpfs.
MAX_COPIED = 8 * 1024 * 1024
# How long one `orca` call may run; the sandbox may ask for less, never for more or for none.
DEFAULT_TIMEOUT = 3600
MIN_TIMEOUT = 1
MAX_TIMEOUT = 3600

# What the `orca` child may see. Everything else is dropped, above all the variables that
# choose which Orca server it talks to (ORCA_ENVIRONMENT, ORCA_PAIRING_CODE, ...): a sandboxed
# agent must only ever act as itself on this machine.
CHILD_ENV_NAMES = (
    "PATH", "HOME", "USER", "LOGNAME", "LANG", "LANGUAGE", "TERM", "TMPDIR",
    "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
    # The agent's own identity.
    "ORCA_AGENT_SESSION_ID", "ORCA_AGENT_SESSION_SPAWN_TOKEN", "ORCA_TERMINAL_HANDLE",
    "ORCA_STRUCTURED_SESSION", "ORCA_USER_DATA_PATH", "ORCA_APP_VERSION",
)
CHILD_ENV_PREFIXES = ("LC_",)

# Every flag below is spelled out per subcommand: anything not listed (`--on`, `--on-client`,
# `--environment`, `--pairing-code`, `--file`, abbreviations, `--`) is refused. Value is True
# when the flag takes a value, "path" when that value names a file the broker will read.
_COMMON = {"--json": False, "--full": False, "--help": False}
_RETRY = {"--retry-request": True}
_AS = {"--from": True, "--run": True, "--dispatch-capability": True}
ALLOWED = {
    "orchestration": {
        "send": {
            **_COMMON, **_RETRY, **_AS,
            "--to": True, "--subject": True, "--body": True, "--body-file": "path",
            "--type": True, "--priority": True, "--thread-id": True, "--payload": True,
            "--task-id": True, "--dispatch-id": True, "--outcome": True,
            "--files-modified": True, "--report-path": "located", "--phase": True, "--interrupt": False,
        },
        "ask": {
            **_COMMON, **_RETRY, **_AS,
            "--to": True, "--question": True, "--resume": True, "--options": True,
            "--wait": False, "--timeout-ms": True,
        },
        "check": {
            **_COMMON, **_RETRY, "--run": True, "--ack": True, "--unread": False, "--peek": False,
            "--all": False, "--types": True, "--format": False, "--wait": False,
            "--timeout-ms": True,
        },
        "reply": {
            **_COMMON, **_RETRY, **_AS,
            "--id": True, "--body": True, "--body-file": "path",
        },
        "inbox": {**_COMMON, "--limit": True, "--run": True},
        "task-list": {
            **_COMMON, "--status": True, "--ready": False, "--brief": False, "--run": True,
            "--from": True,
        },
        "task-update": {
            **_COMMON, **_RETRY, **_AS,
            "--id": True, "--status": True, "--result": True, "--note": True,
            "--note-file": "path",
        },
        "dispatch-show": {**_COMMON, "--task": True, "--preamble": False, "--from": True},
        "brief": {**_COMMON, "--dispatch": True},
    },
    "worktree": {
        "current": {**_COMMON},
        "show": {**_COMMON, "--worktree": True},
        "list": {**_COMMON, "--repo": True, "--limit": True},
        "ps": {**_COMMON, "--since": True, "--limit": True, "--agent-wait": False},
    },
    "status": {**_COMMON},  # no subcommand
}
# Who a sandboxed worker may write to: nobody in particular (`orca` then picks its coordinator),
# or the run or dispatch it belongs to. Everything else is refused, because `orca` also takes a
# bot, a chat session (`orca_session_id:`, `agent-session:`, `structured-agent-session-`, a
# copied tab reference), a terminal handle or a group (`@all`), and another bot would take the
# message as a handoff and run as the owner. fullmatch: `$` would let a trailing newline through.
RECIPIENT = re.compile(r"(?:run|dispatch):[A-Za-z0-9][A-Za-z0-9_.-]*")
# What a worker reports: its state, its result, a blocker, a question. Not handoffs or dispatches.
MESSAGE_TYPES = ("status", "worker_done", "escalation", "question")


def check_recipient(value):
    if not RECIPIENT.fullmatch(value):
        raise Refused("'--to' may only be a run:<id> or a dispatch:<id> from a sandbox (or be left out)")


def check_message_type(value):
    if value not in MESSAGE_TYPES:
        raise Refused(f"'--type' must be one of {', '.join(MESSAGE_TYPES)} from a sandbox")


# (command, subcommand) -> flag -> check of its value
VALUE_CHECKS = {
    ("orchestration", "send"): {"--to": check_recipient, "--type": check_message_type},
    ("orchestration", "ask"): {"--to": check_recipient},
}


class Refused(Exception):
    pass


def locate(path, base="/"):
    """Resolves `path` and returns (root index, components below that root); Refused if it is
    outside every root. The answer is only a hint: it is re-walked without following links by
    open_beneath before anything is opened."""
    resolved = os.path.realpath(os.path.join(base, path))
    for index, root in enumerate(ROOTS):
        if resolved == root:
            return index, []
        if resolved.startswith(root + os.sep):
            return index, resolved[len(root) + 1:].split(os.sep)
    raise Refused(f"path '{path}' is outside the sandbox mounts")


def open_beneath(root, parts, flags):
    """Opens root/parts without ever following a symbolic link below `root`.

    The sandbox can swap any folder or file under its mounts for a link at any moment, so a
    check on a path name proves nothing about what is opened later. Each component is opened
    relative to the previous descriptor with O_NOFOLLOW; a link anywhere is a refusal. The
    root itself is a mount point the sandbox cannot replace."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for index, part in enumerate(parts):
            last = index == len(parts) - 1
            kind = flags if last else os.O_RDONLY | os.O_DIRECTORY
            try:
                nxt = os.open(part, kind | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
            except OSError as error:
                raise Refused(f"cannot open '{part}' safely: {error.strerror}") from error
            os.close(fd)
            fd = nxt
        return fd
    except BaseException:
        os.close(fd)
        raise


def checked_cwd(cwd):
    """Opens the working directory safely; returns a descriptor the child will chdir into."""
    if not isinstance(cwd, str) or not cwd or not os.path.isdir(cwd):
        raise Refused("cwd is missing or not a directory")
    index, parts = locate(cwd)
    return open_beneath(ROOTS[index], parts, os.O_RDONLY | os.O_DIRECTORY)


class CopyBudget:
    """The bytes one request may still make the broker copy."""

    def __init__(self, total=MAX_COPIED):
        self.remaining = total


def copy_file(path, cwd_real, copies, budget):
    """Copies the file `path` (relative to the cwd) to a private file and returns its path;
    Refused if it is larger than MAX_FILE or than what is left of the request's `budget`."""
    index, parts = locate(path, cwd_real)
    if not parts:
        raise Refused(f"'{path}' is not a file")
    fd = open_beneath(ROOTS[index], parts, os.O_RDONLY | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Refused(f"'{path}' is not a regular file")
        with os.fdopen(fd, "rb", closefd=False) as source:
            data = source.read(min(MAX_FILE, budget.remaining) + 1)
    finally:
        os.close(fd)
    if len(data) > MAX_FILE:
        raise Refused(f"'{path}' is too large")
    if len(data) > budget.remaining:
        raise Refused("the files named in this call are too large together")
    budget.remaining -= len(data)
    handle, private = tempfile.mkstemp(prefix="file-", dir=copies)
    with os.fdopen(handle, "wb") as target:
        target.write(data)
    return private


def parse_args(argv):
    """Raises Refused unless `orca <argv>` is something a sandboxed worker may run. Returns
    the arguments as a list of ("arg", text) and ("file", path) so file values can be swapped
    for private copies."""
    if not argv:
        raise Refused("no subcommand")
    command = argv[0]
    if command.startswith("-"):
        raise Refused("flags before the subcommand are not allowed")
    if command not in ALLOWED:
        raise Refused(f"'orca {command}' is not allowed from a sandbox")
    options = ALLOWED[command]
    checks = {}
    rest = argv[1:]
    out = [("arg", command)]
    if "--json" not in options:  # a command with subcommands
        if not rest or rest[0].startswith("-"):
            raise Refused(f"'orca {command}' needs an explicit subcommand")
        if rest[0] not in options:
            raise Refused(f"'orca {command} {rest[0]}' is not allowed from a sandbox")
        checks = VALUE_CHECKS.get((command, rest[0]), {})
        options = options[rest[0]]
        out.append(("arg", rest[0]))
        rest = rest[1:]
    index = 0
    file_options = set()
    while index < len(rest):
        arg = rest[index]
        index += 1
        if not arg.startswith("--") or arg == "--":
            raise Refused(f"unexpected argument '{arg}'")
        name, has_value, value = arg.partition("=")
        if name not in options:
            raise Refused(f"'{name}' is not allowed from a sandbox")
        kind = options[name]
        if not kind:
            if has_value:
                raise Refused(f"'{name}' does not take a value")
            out.append(("arg", name))
            continue
        if not has_value:
            if index >= len(rest):
                raise Refused(f"missing value for '{name}'")
            value = rest[index]
            index += 1
            # A value that looks like a flag could be read by `orca` as one.
            if value.startswith("--"):
                raise Refused(f"the value of '{name}' starts with '--'; write {name}=<value>")
        if name in checks:
            checks[name](value)
        if kind == "path":
            # `orca` only uses the last one, so a repeat can only be a way to copy the same
            # file over and over.
            if name in file_options:
                raise Refused(f"'{name}' may be given only once")
            file_options.add(name)
        if kind == "path" and value != "-":
            out.append(("flag", name))
            out.append(("file", value))
        elif kind == "located":
            out.append(("flag", name))
            out.append(("located", value))
        else:
            out.append(("arg", f"{name}={value}"))
    return out


def bounded_timeout(requested):
    """Seconds the `orca` call may run: the default when the request says nothing (or `null`,
    which subprocess.run would take as "forever"), else the requested number held to
    [MIN_TIMEOUT, MAX_TIMEOUT]. Anything that is not a number is refused."""
    if requested is None:
        return DEFAULT_TIMEOUT
    if isinstance(requested, bool) or not isinstance(requested, (int, float)) or requested != requested:
        raise Refused("timeoutSeconds must be a number")
    return min(max(requested, MIN_TIMEOUT), MAX_TIMEOUT)


def child_env():
    env = {}
    for name, value in os.environ.items():
        if name in CHILD_ENV_NAMES or name.startswith(CHILD_ENV_PREFIXES):
            env[name] = value
    return env


def run_orca(request, copy_root):
    argv = request.get("argv")
    if not isinstance(argv, list):
        raise Refused("argv must be a list")
    parsed = parse_args([str(arg) for arg in argv])
    cwd_fd = copies = None
    try:
        cwd_fd = checked_cwd(request.get("cwd"))
        copies = tempfile.mkdtemp(prefix="call-", dir=copy_root)
        budget = CopyBudget()
        cwd_real = os.path.realpath(request["cwd"])
        final = []
        pending_flag = None
        for kind, text in parsed:
            if kind == "flag":
                pending_flag = text
            elif kind == "file":
                final.append(f"{pending_flag}={copy_file(text, cwd_real, copies, budget)}")
            elif kind == "located":
                # Not opened: the coordinator reads it later, so it has to be inside the mounts.
                # `orca` gets the resolved absolute path.
                index, parts = locate(text, cwd_real)
                final.append(f"{pending_flag}={os.path.join(ROOTS[index], *parts)}")
            else:
                final.append(text)
        stdin = request.get("stdin")
        timeout = bounded_timeout(request.get("timeoutSeconds"))
        completed = subprocess.run(
            [ORCA, *final],
            cwd=f"/proc/self/fd/{cwd_fd}",
            pass_fds=(cwd_fd,),
            env=child_env(),
            input=stdin.encode() if isinstance(stdin, str) else None,
            stdin=None if isinstance(stdin, str) else subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
        )
    finally:
        if cwd_fd is not None:
            os.close(cwd_fd)
        if copies is not None:
            shutil.rmtree(copies, ignore_errors=True)
    return {
        "code": completed.returncode,
        "stdout": completed.stdout.decode(errors="replace"),
        "stderr": completed.stderr.decode(errors="replace"),
    }


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        # http.server decodes headers as latin-1, so compare raw bytes: str comparison
        # raises TypeError on non-ASCII input.
        presented = self.headers.get("Authorization", "").encode("latin-1", "replace")
        if self.path != "/orca" or not hmac.compare_digest(presented, b"Bearer " + os.fsencode(TOKEN)):
            self.reply(403, {"error": "forbidden"})
            return
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            length = -1
        if length < 0:
            self.reply(400, {"error": "invalid Content-Length"})
            return
        if length > MAX_BODY:
            self.reply(413, {"error": "too large"})
            return
        try:
            result = run_orca(json.loads(self.rfile.read(length)), COPY_DIR)
        except Refused as error:
            self.reply(403, {"error": f"refused: {error}"})
            return
        except Exception as error:  # report it to the shim instead of dropping the call
            result = {"code": 125, "stdout": "", "stderr": f"orca-sbx broker: {error}\n"}
        self.reply(200, result)

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def die_with_parent():
    """Linux: the kernel kills this process when the launcher dies, even by SIGKILL, so a
    broker never outlives the agent it serves."""
    parent = int(PARENT) if PARENT.isdigit() else os.getppid()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(1, signal.SIGKILL, 0, 0, 0) != 0:  # PR_SET_PDEATHSIG
        sys.exit("orca-sbx broker: could not tie itself to its parent process")
    if os.getppid() != parent:  # the parent died before prctl took effect
        sys.exit("orca-sbx broker: the launcher is gone")


def main():
    global COPY_DIR
    if not TOKEN:
        sys.exit("orca-sbx broker: ORCA_SBX_BROKER_TOKEN is required")
    if not ROOTS:
        sys.exit("orca-sbx broker: ORCA_SBX_BROKER_ROOTS is required")
    die_with_parent()
    if not COPY_DIR:
        COPY_DIR = tempfile.mkdtemp(prefix="orca-sbx-broker-")
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
