#!/usr/bin/env bash
# Exercises orca-broker.py over HTTP with a fake `orca` that records what it was asked to run.
set -euo pipefail

sandbox_dir=$(cd "$(dirname "$0")/../sandbox" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/broker.XXXXXXXX")
broker_pid=
trap '[[ -z $broker_pid ]] || kill "$broker_pid" 2>/dev/null || true; rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/work/sub" "$fixture/outside" "$fixture/copies"
touch "$fixture/work/note.txt" "$fixture/outside/secret.txt"

printf 'inner fixture\n' >"$fixture/work/inner.txt"
printf 'outside fixture\n' >"$fixture/outside/secret.txt"

# The fake records what it was given and, for --body-file, plays the sandbox's race: it swaps
# the link the file name goes through for one pointing outside, then reads the path it got.
cat >"$fixture/orca" <<'STUB'
#!/bin/bash
FIXTURE=$(cd "$(dirname "$0")" && pwd)  # the broker does not pass its own environment on
printf '%s\0' "$@" >>"$FIXTURE/ran"
env >"$FIXTURE/child-env"
pwd -P >"$FIXTURE/child-cwd"
for arg in "$@"; do
  case "$arg" in
    --body-file=*)
      path=${arg#--body-file=}
      echo "$path" >"$FIXTURE/file-arg"
      cat "$path" >"$FIXTURE/body-before"
      if [[ -L $FIXTURE/work/link ]]; then
        ln -sfn "$FIXTURE/outside/secret.txt" "$FIXTURE/work/link"
        ln -sfn "$FIXTURE/outside" "$FIXTURE/work/dirlink"
      fi
      cat "$path" >"$FIXTURE/body-after"
      ;;
  esac
done
echo "fake orca ran: $*"
STUB
chmod +x "$fixture/orca"

export FIXTURE="$fixture"
# Synthetic selectors and an unrelated secret: none may reach the `orca` child.
ORCA_ENVIRONMENT=remote-test ORCA_PAIRING_CODE=fake-code ORCA_REMOTE_PAIRING=1 UNRELATED_SECRET=hunter2 \
  ORCA_AGENT_SESSION_ID=session-1 ORCA_TERMINAL_HANDLE=term-1 \
  ORCA_CLI_COMMAND="$fixture/orca" ORCA_SBX_BROKER_TOKEN=s3cret ORCA_SBX_BROKER_ROOTS="$fixture/work" \
  ORCA_SBX_BROKER_COPY_DIR="$fixture/copies" ORCA_SBX_BROKER_PARENT=$$ \
  python3 "$sandbox_dir/orca-broker.py" >"$fixture/port" 2>"$fixture/broker.err" &
broker_pid=$!
for _ in $(seq 50); do [[ -s $fixture/port ]] && break; sleep 0.1; done
port=$(head -n1 "$fixture/port")
[[ -n $port ]] || { cat "$fixture/broker.err" >&2; echo "broker did not start" >&2; exit 1; }

# call <expected-status> <description> <json-argv> [cwd]
call() {
  local expected=$1 description=$2 argv=$3 cwd=${4:-$fixture/work}
  PORT=$port ARGV=$argv CWD=$cwd EXPECTED=$expected DESCRIPTION=$description python3 - <<'PY'
import http.client, json, os, sys
body = json.dumps({"argv": json.loads(os.environ["ARGV"]), "cwd": os.environ["CWD"]})
c = http.client.HTTPConnection("127.0.0.1", int(os.environ["PORT"]), timeout=10)
c.request("POST", "/orca", body=body, headers={"Authorization": "Bearer s3cret"})
status = c.getresponse().status
if str(status) != os.environ["EXPECTED"]:
    sys.exit(f"FAIL {os.environ['DESCRIPTION']}: expected {os.environ['EXPECTED']}, got {status}")
print(f"ok: {os.environ['DESCRIPTION']} -> {status}")
PY
  if [[ $expected != 200 && -e $fixture/ran ]]; then
    echo "FAIL $description: orca ran although the call was refused" >&2
    exit 1
  fi
}

allowed() { call 200 "allow $1" "$2"; }
refused() { call 403 "refuse $1" "$2" "${3:-$fixture/work}"; rm -f "$fixture/ran"; }

allowed 'orchestration send' '["orchestration","send","--to","run:r1","--subject","hi","--type","worker_done"]'
allowed 'orchestration ask' '["orchestration","ask","--question","why?"]'
allowed 'orchestration check' '["orchestration","check","--wait"]'
allowed 'orchestration reply' '["orchestration","reply","--id","m1","--body","ok"]'
allowed 'orchestration task-update' '["orchestration","task-update","--note","working"]'
allowed 'worktree current' '["worktree","current","--json"]'
allowed 'worktree ps' '["worktree","ps"]'
allowed 'worktree show' '["worktree","show","--worktree","active"]'
allowed 'status' '["status","--json"]'
allowed 'body from a file inside the mounts' '["orchestration","send","--subject","s","--body-file","note.txt"]'
allowed 'body from stdin' '["orchestration","reply","--id","m","--body-file","-"]'
allowed 'cwd in a subfolder of a mount' '["worktree","current"]' "$fixture/work/sub"
allowed 'flag text that only looks like a denied flag' '["orchestration","send","--subject","s","--body","use --environment x"]'
rm -f "$fixture/ran"

refused 'terminal send' '["terminal","send","--terminal","t","--text","rm -rf ~","--enter"]'
refused 'terminal create' '["terminal","create","--command","sh"]'
refused 'plugin' '["plugin","install","evil","--approve"]'
refused 'computer' '["computer","click"]'
refused 'browser (eval)' '["eval","--expression","1"]'
refused 'repo' '["repo","add","--path","/"]'
refused 'automations' '["automations","create"]'
refused 'worktree create' '["worktree","create","--name","x"]'
refused 'worktree rm' '["worktree","rm","--worktree","x"]'
refused 'orchestration worker-start' '["orchestration","worker-start","--spec","x"]'
refused 'empty argv' '[]'
refused 'empty command word' '[""]'
refused 'command without a subcommand' '["orchestration"]'
refused 'command followed by a flag' '["orchestration","--json","send"]'
refused 'flag before the subcommand' '["--json","orchestration","send"]'
refused 'flag with value before the subcommand' '["--environment","x","orchestration","send"]'
refused '--environment after an allowed command' '["orchestration","check","--environment","x"]'
refused '--environment=value' '["worktree","current","--environment=remote"]'
refused 'abbreviated --environ' '["worktree","current","--environ","remote"]'
refused '--pairing-code' '["worktree","current","--pairing-code","orca://pair"]'
refused '--pairing-code=value' '["status","--pairing-code=orca://pair"]'
refused 'abbreviated --pairing' '["status","--pairing=x"]'
refused '--on (another server)' '["orchestration","send","--subject","s","--on","remote-test"]'
refused '--on=value' '["orchestration","send","--subject","s","--on=remote-test"]'
refused '--on-client' '["orchestration","send","--subject","s","--to","bot:x","--on-client","laptop"]'
refused '--on on reply' '["orchestration","reply","--id","m","--on","remote-test"]'
refused '--file consuming --environment=value' '["orchestration","send","--subject","s","--file","--environment=remote-test"]'
refused '--body-file consuming --environment=value' '["orchestration","send","--subject","s","--body-file","--environment=remote-test"]'
refused 'value that looks like a flag' '["orchestration","send","--subject","--environment=remote-test"]'
refused '--file attachment' '["orchestration","send","--subject","s","--file","note.txt"]'
refused '--chat' '["orchestration","send","--subject","s","--chat","new"]'
refused '--item' '["orchestration","send","--subject","s","--item","3"]'
refused 'send to another bot' '["orchestration","send","--subject","s","--to","bot:my-bot","--type","handoff"]'
refused 'send to another bot (=, upper case)' '["orchestration","send","--subject","s","--to=BOT:my-bot"]'
for target in 'agent-session:abc' 'structured-agent-session-abc' 'orca_session_id:abc' ' bot:my-bot' $'bot:my-bot\nrun:r1' \
  '@all' '@workers' 'term_abc' 'BOT:my-bot' 'Bot:my-bot' 'bot :my-bot' 'x' '' 'run:' 'run: r1' ' run:r1' 'run:r1 ' 'RUN:r1' \
  'run:r1,bot:my-bot' 'run:orca_session_id:abc' $'run:r1\n' $'orcaSessionId: abc\nrun:r1'; do
  refused "recipient '${target//$'\n'/\\n}'" "$(python3 -c 'import json, sys; print(json.dumps(["orchestration", "send", "--subject", "s", "--to", sys.argv[1]]))' "$target")"
  refused "recipient '${target//$'\n'/\\n}' (= form, ask)" "$(python3 -c 'import json, sys; print(json.dumps(["orchestration", "ask", "--question", "q", "--to=" + sys.argv[1]]))' "$target")"
done
for kind in handoff dispatch decision_gate reply STATUS 'status ' 'worker_done,handoff' ''; do
  refused "message type '$kind'" "$(python3 -c 'import json, sys; print(json.dumps(["orchestration", "send", "--subject", "s", "--type", sys.argv[1]]))' "$kind")"
done
refused 'report path outside the mounts' '["orchestration","send","--subject","s","--type","worker_done","--report-path","../outside/secret.txt"]'
refused 'absolute report path outside the mounts' '["orchestration","send","--subject","s","--report-path=/home/alice/.ssh/id_ed25519"]'
refused 'ask another bot' '["orchestration","ask","--question","q","--to","bot:my-bot"]'
refused 'unknown flag' '["worktree","current","--surprise"]'
refused 'abbreviated allowed flag' '["orchestration","send","--subj","s"]'
refused 'flag not listed for the subcommand' '["worktree","current","--limit","3"]'
refused '--terminal of another agent' '["orchestration","check","--terminal","term_other"]'
refused 'bare --' '["orchestration","check","--","--environment","x"]'
refused 'stray positional' '["orchestration","check","extra"]'
refused 'value given to a switch' '["orchestration","check","--wait=false"]'
refused 'host file outside the mounts' '["orchestration","send","--subject","s","--body-file","../outside/secret.txt"]'
refused 'absolute host file' '["orchestration","send","--subject","s","--body-file=/etc/passwd"]'
refused 'repeated --body-file' '["orchestration","send","--subject","s","--body-file","note.txt","--body-file","note.txt"]'
refused 'repeated --body-file (= form)' '["orchestration","send","--body-file=note.txt","--body-file","inner.txt"]'
refused 'repeated --note-file' '["orchestration","task-update","--note-file","note.txt","--note-file=inner.txt"]'
refused 'file flag without a value' '["orchestration","send","--subject","s","--body-file"]'
refused 'cwd outside the mounts' '["worktree","current"]' "$fixture/outside"
refused 'cwd that does not exist' '["worktree","current"]' "$fixture/work/missing"
refused 'cwd that escapes through ..' '["worktree","current"]' "$fixture/work/../outside"
refused 'argv that is not a list' '"orchestration send"'
ln -s "$fixture/outside" "$fixture/work/escape"
refused 'cwd through a symlink out of the mounts' '["worktree","current"]' "$fixture/work/escape"

allowed 'send to a run and a dispatch' '["orchestration","send","--to=dispatch:d1","--subject","s","--task-id","t","--files-modified","a,b"]'
for kind in status worker_done escalation question; do
  allowed "message type $kind" "[\"orchestration\",\"send\",\"--subject\",\"s\",\"--type\",\"$kind\"]"
done
allowed 'send with no recipient' '["orchestration","send","--subject","s","--body","hi"]'
allowed 'report path inside the mounts' '["orchestration","send","--subject","s","--type","worker_done","--report-path","sub/report.md"]'
tr '\0' '\n' <"$fixture/ran" | grep -Fxq -- "--report-path=$(realpath "$fixture/work")/sub/report.md" ||
  { echo "FAIL: orca was not given the resolved report path" >&2; exit 1; }
rm -f "$fixture/ran"
ln -s "$fixture/outside/secret.txt" "$fixture/work/report-link"
refused 'report path behind a link out of the mounts' '["orchestration","send","--subject","s","--report-path","report-link"]'
rm -f "$fixture/work/report-link"
allowed 'ask a run' '["orchestration","ask","--to","run:r1","--question","q","--timeout-ms","1000"]'
allowed 'body that starts with one dash' '["orchestration","send","--subject","s","--body","- item"]'
allowed 'body starting with -- in the = form' '["orchestration","send","--subject","s","--body=--- title"]'
rm -f "$fixture/ran"

# --- the child gets a minimal explicit environment, and runs in the folder it was asked for
call 200 'status for the environment check' '["status"]'
grep -q '^ORCA_AGENT_SESSION_ID=session-1$' "$fixture/child-env" || { echo "FAIL: agent identity not passed to orca" >&2; exit 1; }
grep -q '^ORCA_TERMINAL_HANDLE=term-1$' "$fixture/child-env" || { echo "FAIL: terminal handle not passed to orca" >&2; exit 1; }
if grep -E '^(ORCA_ENVIRONMENT|ORCA_PAIRING_CODE|ORCA_REMOTE_PAIRING|UNRELATED_SECRET|ORCA_SBX_[A-Z_]*)=' "$fixture/child-env"; then
  echo "FAIL: a server selector or an unrelated variable reached orca" >&2; exit 1
fi
echo 'ok: orca child environment is explicit (no ORCA_ENVIRONMENT, ORCA_PAIRING_CODE or unrelated variables)'
call 200 'cwd check' '["worktree","current"]' "$fixture/work/sub"
[[ $(cat "$fixture/child-cwd") == "$(realpath "$fixture/work/sub")" ]] || { echo "FAIL: orca ran in $(cat "$fixture/child-cwd")" >&2; exit 1; }
echo 'ok: orca runs in the requested folder'
rm -f "$fixture/ran"

# --- --body-file: orca reads a private copy, so swapping the link afterwards changes nothing
ln -s "$fixture/work/inner.txt" "$fixture/work/link"
call 200 'body file behind a link that is swapped mid-call' '["orchestration","send","--subject","s","--body-file","link"]'
[[ $(cat "$fixture/body-before") == 'inner fixture' ]] || { echo "FAIL: copy does not hold the file's content" >&2; exit 1; }
[[ $(cat "$fixture/body-after") == 'inner fixture' ]] || { echo "FAIL: orca read $(cat "$fixture/body-after") after the link was swapped" >&2; exit 1; }
[[ $(cat "$fixture/file-arg") != "$fixture/work/"* ]] || { echo "FAIL: orca was handed the sandbox's path" >&2; exit 1; }
[[ -z $(ls -A "$fixture/copies") ]] || { echo "FAIL: copies left behind: $(ls -A "$fixture/copies")" >&2; exit 1; }
echo 'ok: link swapped during the call: orca reads the private copy, not the outside file'
# The link now points outside: the next call is refused.
rm -f "$fixture/ran"
refused 'body file behind a link that now points outside' '["orchestration","send","--subject","s","--body-file","link"]'
refused 'body file through a folder link that points outside' '["orchestration","send","--subject","s","--body-file","dirlink/secret.txt"]'
rm -f "$fixture/work/link" "$fixture/work/dirlink"
mkfifo "$fixture/work/pipe"
refused 'body file that is a FIFO' '["orchestration","send","--subject","s","--body-file","pipe"]'
rm -f "$fixture/work/pipe"
refused 'body file that is a folder' '["orchestration","send","--subject","s","--body-file","sub"]'

# --- the walk that opens files and folders refuses links swapped in after the check
ORCA_SBX_BROKER_TOKEN=x ORCA_SBX_BROKER_ROOTS="$fixture/work" FIXTURE="$fixture" SANDBOX_DIR="$sandbox_dir" python3 -I -B - <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("broker", os.path.join(os.environ["SANDBOX_DIR"], "orca-broker.py"))
broker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(broker)
work = os.path.join(os.environ["FIXTURE"], "work")
outside = os.path.join(os.environ["FIXTURE"], "outside")

os.makedirs(os.path.join(work, "race"))
open(os.path.join(work, "race", "f.txt"), "w").write("inner fixture\n")
index, parts = broker.locate(os.path.join(work, "race", "f.txt"))
assert parts == ["race", "f.txt"], parts
# The check passed; now the folder is replaced by a link to the outside.
os.rename(os.path.join(work, "race"), os.path.join(work, "race.old"))
os.symlink(outside, os.path.join(work, "race"))
for flags in (os.O_RDONLY, os.O_RDONLY | os.O_DIRECTORY):
    try:
        os.close(broker.open_beneath(broker.ROOTS[index], parts if flags == os.O_RDONLY else parts[:1], flags))
    except broker.Refused:
        pass
    else:
        sys.exit("FAIL: a folder swapped for a link was followed")
# Same for the working directory: a request for a folder that is now a link is refused.
try:
    broker.checked_cwd(os.path.join(work, "race"))
except broker.Refused:
    pass
else:
    sys.exit("FAIL: cwd swapped for a link was accepted")
print("ok: open_beneath refuses a folder swapped for a link after the check (file and cwd)")

# One request cannot make the broker copy more than a fixed number of bytes in all.
copies = os.path.join(os.environ["FIXTURE"], "copies")
big = os.path.join(work, "big.txt")
open(big, "wb").write(b"x" * 6)
budget = broker.CopyBudget(10)
os.unlink(broker.copy_file("big.txt", work, copies, budget))
assert budget.remaining == 4, budget.remaining
try:
    broker.copy_file("big.txt", work, copies, budget)
except broker.Refused:
    pass
else:
    sys.exit("FAIL: the copy budget of a request was exceeded")
assert os.listdir(copies) == [], os.listdir(copies)
os.unlink(big)
print("ok: the files of one request share a byte budget")

# A failure while opening the cwd or making the copy folder must not leak a descriptor.
descriptors = len(os.listdir("/proc/self/fd"))
for cwd in (os.path.join(work, "missing"), "/"):
    try:
        broker.run_orca({"argv": ["status"], "cwd": cwd}, os.path.join(work, "no-such-copy-root"))
    except broker.Refused:
        pass
bad_root = os.path.join(work, "inner.txt")  # a file: mkdtemp fails after the cwd was opened
try:
    broker.run_orca({"argv": ["status"], "cwd": work}, bad_root)
except OSError:
    pass
else:
    sys.exit("FAIL: test premise: mkdtemp should have failed")
assert len(os.listdir("/proc/self/fd")) == descriptors, "FAIL: run_orca leaked a descriptor"
print("ok: run_orca closes the cwd descriptor when it fails before running orca")

# The sandbox picks the timeout of the call, but only inside a fixed range and never "none".
assert broker.bounded_timeout(None) == broker.DEFAULT_TIMEOUT
assert broker.bounded_timeout(5) == 5
assert broker.bounded_timeout(10**9) == broker.MAX_TIMEOUT
assert broker.bounded_timeout(0) == broker.MIN_TIMEOUT and broker.bounded_timeout(-3) == broker.MIN_TIMEOUT
for bad in ("60", True, float("nan"), [1], {}):
    try:
        broker.bounded_timeout(bad)
    except broker.Refused:
        continue
    sys.exit(f"FAIL: timeoutSeconds {bad!r} was accepted")
print("ok: timeoutSeconds is a number in a fixed range, never unlimited")
PY
rm -rf "$fixture/work/race" "$fixture/work/race.old"
rm -f "$fixture/ran"

# Raw requests: bad token and bad Content-Length must be answered, not crash or hang the broker.
PORT=$port python3 - <<'PY'
import http.client, json, os, socket

port = int(os.environ["PORT"])


def raw(request: bytes) -> int:
    with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
        s.sendall(request)
        return int(s.recv(4096).split(b" ", 2)[1])


def post(authorization: bytes, length: bytes, body: bytes = b"") -> bytes:
    return (b"POST /orca HTTP/1.0\r\nAuthorization: " + authorization +
            b"\r\nContent-Length: " + length + b"\r\n\r\n" + body)


timeout_body = json.dumps({"argv": ["status"], "cwd": os.environ["FIXTURE"] + "/work", "timeoutSeconds": "forever"}).encode()
checks = [
    ("non-ASCII token", post("Bearer sécret".encode("utf-8"), b"2", b"{}"), 403),
    ("wrong token", post(b"Bearer nope", b"2", b"{}"), 403),
    ("no token", b"POST /orca HTTP/1.0\r\nContent-Length: 2\r\n\r\n{}", 403),
    ("wrong path", b"POST /other HTTP/1.0\r\nAuthorization: Bearer s3cret\r\nContent-Length: 2\r\n\r\n{}", 403),
    ("negative Content-Length", post(b"Bearer s3cret", b"-1"), 400),
    ("non-numeric Content-Length", post(b"Bearer s3cret", b"abc"), 400),
    ("missing Content-Length", b"POST /orca HTTP/1.0\r\nAuthorization: Bearer s3cret\r\n\r\n", 400),
    ("oversized Content-Length", post(b"Bearer s3cret", str(8 * 1024 * 1024 + 1).encode()), 413),
    ("zero Content-Length", post(b"Bearer s3cret", b"0"), 200),
    ("timeout that is not a number", post(b"Bearer s3cret", str(len(timeout_body)).encode(), timeout_body), 403),
]
for name, request, expected in checks:
    status = raw(request)
    assert status == expected, f"FAIL {name}: expected {expected}, got {status}"
    print(f"ok: {name} -> {status}")

# The broker is still serving after all of that.
c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
c.request("POST", "/orca", body='{"argv":["status"],"cwd":"/"}', headers={"Authorization": "Bearer s3cret"})
assert c.getresponse().status == 403  # cwd "/" is outside the mounts, but the broker answers
PY
rm -f "$fixture/ran"
kill -0 "$broker_pid"
if grep -q Traceback "$fixture/broker.err"; then cat "$fixture/broker.err" >&2; exit 1; fi

# Importing the broker for the unit checks must not leave bytecode in the repository.
[[ ! -e $sandbox_dir/__pycache__ ]] || { echo "FAIL: the tests left $sandbox_dir/__pycache__" >&2; exit 1; }

# A launcher that died before the broker could tie itself to it: the pid the launcher passed is
# not the broker's parent (here: init-like pid 1), so the broker must not keep serving.
status=0
ORCA_SBX_BROKER_TOKEN=x ORCA_SBX_BROKER_ROOTS="$fixture/work" ORCA_SBX_BROKER_PARENT=1 \
  timeout 10 python3 "$sandbox_dir/orca-broker.py" >"$fixture/orphan.out" 2>"$fixture/orphan.err" || status=$?
[[ $status == 1 && ! -s $fixture/orphan.out ]] || { echo "FAIL: an orphaned broker kept running or printed a port (status $status)" >&2; exit 1; }
grep -Fq 'the launcher is gone' "$fixture/orphan.err" || { echo "FAIL: no message for the orphaned broker" >&2; cat "$fixture/orphan.err" >&2; exit 1; }
echo 'ok: a broker whose launcher is not its parent exits'

# The broker refuses to start without a token or without mount roots.
if ORCA_SBX_BROKER_ROOTS="$fixture/work" python3 "$sandbox_dir/orca-broker.py" >/dev/null 2>&1; then exit 1; fi
if ORCA_SBX_BROKER_TOKEN=x python3 "$sandbox_dir/orca-broker.py" >/dev/null 2>&1; then exit 1; fi
echo 'Broker: allowlist, flag bypasses, cwd, non-ASCII token and invalid Content-Length'
