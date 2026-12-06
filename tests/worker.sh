#!/usr/bin/env bash
# Exercises orca-sbx-worker against a fake `orca` and a fake `sbx`: no workspace, terminal or
# sandbox is ever created. The fake `orca` plays the part of orca-sbx-run when the test says the
# project is sandboxed: it leaves a live agent marker and lists the sandbox as running.
set -euo pipefail

sandbox_dir=$(cd "$(dirname "$0")/../sandbox" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/worker.XXXXXXXX")
trap 'kill $(cat "$fixture/pids" 2>/dev/null) 2>/dev/null || true; rm -rf -- "$fixture"' EXIT
export FIXTURE="$fixture"
mkdir -p "$fixture/bin" "$fixture/runtime/orca-sbx" "$fixture/home" "$fixture/links"
: >"$fixture/pids"

cat >"$fixture/bin/sbx" <<'STUB'
#!/bin/bash
set -eu
echo "$*" >>"$FIXTURE/sbx-calls"
case "$1 ${2:-}" in
  'daemon status') [[ -e $FIXTURE/daemon-down ]] && echo 'Status: stopped' || echo 'Status:  ● running' ;;
  'ls --json') cat "$FIXTURE/ls.json" ;;
  *) echo "unexpected sbx $*" >&2; exit 1 ;;
esac
STUB

cat >"$fixture/bin/orca" <<'STUB'
#!/bin/bash
set -eu
echo "$*" >>"$FIXTURE/calls"
mode() { [[ -e $FIXTURE/$1 ]]; }
name_of_path() { python3 - "$1" "$2" <<'PY'
import hashlib, re, sys
path, agent = sys.argv[1:]
folder = path.rstrip("/").split("/")[-1].lower()
readable = re.sub(r"-+$", "", re.sub(r"^-+|-+$", "", re.sub(r"[^a-z0-9]+", "-", folder))[:30])
print(f"orcasbx-{readable or 'workspace'}-{agent}-{hashlib.sha256(path.encode()).hexdigest()[:10]}")
PY
}
arg_after() { local flag=$1; shift; while [[ $# -gt 1 ]]; do [[ $1 == "$flag" ]] && { echo "$2"; return; }; shift; done; }

# Plays orca-sbx-run for the workspace at $1 with agent $2.
run_in_sandbox() {
  local name status=running
  name=$(name_of_path "$1" "$2")
  mode sandbox-stopped && status=stopped
  printf '[{"name":"%s","id":"id-1","agent":"%s","status":"%s","mounts":[]}]\n' "$name" "$2" "$status" >"$FIXTURE/ls.json"
  mkdir -p "$XDG_RUNTIME_DIR/orca-sbx/$name.agents"
  sleep 300 >/dev/null 2>&1 </dev/null &
  echo $! >>"$FIXTURE/pids"
  mode dead-marker && kill $! || true
  : >"$XDG_RUNTIME_DIR/orca-sbx/$name.agents/$!"
}

launch_reply() { # worktree-path agent [kind]
  printf '{"ok":true,"result":{"worktree":{"id":"repo-1::%s","path":"%s"},"launch":{"outcome":{"kind":"%s","handle":"term_%s"}}}}\n' "$1" "$1" "${3:-terminal}" "$2"
}

case "$1 $2" in
  'worktree create')
    mode fail-create && { echo "create refused by the test" >&2; exit 1; }
    path=/ws/my-project/$(arg_after --name "$@")
    agent=$(arg_after --agent "$@")
    ! mode inside || run_in_sandbox "$path" "$agent"
    launch_reply "$path" "$agent" "$(mode chat && echo chat || echo terminal)" ;;
  'worktree show')
    printf '{"ok":true,"result":{"worktree":{"id":"repo-1::/ws/my-project/existing","path":"/ws/my-project/existing"}}}\n' ;;
  'agent launch')
    agent=$(arg_after --agent "$@")
    ! mode inside || run_in_sandbox /ws/my-project/existing "$agent"
    printf '{"ok":true,"result":{"outcome":{"kind":"terminal","handle":"term_%s"}}}\n' "$agent" ;;
  'terminal wait')
    mode hang-wait && exec /usr/bin/sleep 60
    mode fail-wait && { echo "timed out" >&2; exit 1; } || echo '{"ok":true}' ;;
  'terminal read')
    if mode launch-error; then
      printf 'orca-sbx: error: sbx could not run claude in sandbox x (exit status 125)\norca-sbx: error: The agent is NOT running.\n'
    elif mode menu; then
      printf 'Bypass Permissions mode\n\n  1. No, exit\n  2. Yes, I accept\n'
    else
      printf '>  Try "fix lint errors"\n'
    fi ;;
  'terminal close') echo '{"ok":true}' ;;
  'worktree rm') echo '{"ok":true}' ;;
  'orchestration worker-start')
    mode fail-start && { echo "worker-start refused by the test" >&2; exit 1; }
    echo '{"ok":true,"result":{"dispatch":{"id":"ctx_dispatch1"}}}' ;;
  *) echo "unexpected orca $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$fixture/bin/"*

printf 'Read the repository and print its HEAD.\n' >"$fixture/spec.md"

reset() {
  rm -f "$fixture"/{calls,sbx-calls,inside,chat,menu,launch-error,hang-wait,fail-create,fail-wait,fail-start,sandbox-stopped,dead-marker,daemon-down,out,err}
  rm -rf "$fixture/runtime/orca-sbx"/* "$fixture/ls.json"
  echo '[]' >"$fixture/ls.json"
}

# worker [args...]: runs orca-sbx-worker with the fakes; status in $status.
worker() {
  status=0
  env -i FIXTURE="$fixture" HOME="$fixture/home" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture" \
    PATH="$fixture/bin:/usr/bin:/bin" ORCA_CLI_COMMAND="$fixture/bin/orca" \
    ORCA_SBX_WORKER_CONFIRM_TIMEOUT=2 ORCA_SBX_WORKER_IDLE_TIMEOUT=5 ORCA_SBX_WORKER_POLL=1 ORCA_SBX_ADMIN_TIMEOUT=10 \
    bash "$sandbox_dir/orca-sbx-worker" "$@" >"$fixture/out" 2>"$fixture/err" || status=$?
}

fail() { echo "FAIL: $1" >&2; sed 's/^/  stderr: /' "$fixture/err" >&2 || true; sed 's/^/  stdout: /' "$fixture/out" >&2 || true; exit 1; }
expect_status() { [[ $status == "$1" ]] || fail "$2: expected exit $1, got $status"; }
calls_have() { grep -Eq -- "$1" "$fixture/calls" || fail "expected an orca call matching: $1"; }
calls_lack() { ! grep -Eq -- "$1" "$fixture/calls" 2>/dev/null || fail "unexpected orca call matching: $1"; }
out_has() { grep -Fxq -- "$1" "$fixture/out" || fail "expected the output line: $1"; }
err_has() { grep -Fq -- "$1" "$fixture/err" || fail "expected on stderr: $1"; }

common=(--repo name:my-project --name feature --spec-file "$fixture/spec.md")

# --- happy path, claude -------------------------------------------------------------------
reset; : >"$fixture/inside"
worker "${common[@]}" --agent claude
expect_status 0 'claude inside the sandbox'
expected_name=$(python3 -c 'import hashlib,sys; print("orcasbx-feature-claude-" + hashlib.sha256(b"/ws/my-project/feature").hexdigest()[:10])')
out_has 'worktree-id: repo-1::/ws/my-project/feature'
out_has 'worktree-path: /ws/my-project/feature'
out_has 'terminal: term_claude'
out_has 'dispatch-id: ctx_dispatch1'
out_has 'sandbox: inside'
out_has "sandbox-name: $expected_name"
[[ $(wc -l <"$fixture/out") == 6 ]] || fail "stdout must be exactly the six stable lines"
calls_have '^worktree create --repo name:my-project --name feature --agent claude --surface terminal --setup skip --json$'
calls_have '^terminal wait --terminal term_claude --for tui-idle --timeout-ms 1000$'
calls_have "^orchestration worker-start --terminal term_claude --spec-file $fixture/spec.md --json$"
calls_lack 'worktree rm|terminal close|terminal send|--prompt|--worktree new-child'
# The task is handed over only after the sandbox was confirmed, and only sbx reads were made.
[[ $(grep -n 'worker-start' "$fixture/calls" | cut -d: -f1) -gt $(grep -n 'terminal read' "$fixture/calls" | cut -d: -f1) ]] || fail "worker-start came before the checks"
[[ $(sort -u "$fixture/sbx-calls" | tr '\n' ';') == 'daemon status;ls --json;' ]] || fail "sbx was called for something else than reading: $(cat "$fixture/sbx-calls")"
echo 'Worker: claude starts inside its sandbox, six stable lines, no typing into the terminal'

# --- happy path, codex, every option ------------------------------------------------------
reset; : >"$fixture/inside"
worker --repo id:abc-123 --name fix-1.2_x --agent codex --spec-file "$fixture/spec.md" --item 7 --base-branch release/1.0 --for msg_42 --model gpt-5.2
expect_status 0 'codex with options'
out_has 'terminal: term_codex'
out_has 'sandbox: inside'
calls_have '^worktree create --repo id:abc-123 --name fix-1.2_x --agent codex --surface terminal --setup skip --base-branch release/1.0 --model gpt-5.2 --json$'
calls_have "^orchestration worker-start --terminal term_codex --spec-file $fixture/spec.md --item 7 --for msg_42 --json$"
echo 'Worker: codex starts inside its sandbox, options reach orca as separate arguments'

# --- a relative spec path becomes absolute -------------------------------------------------
reset; : >"$fixture/inside"
(cd "$fixture" && status=0 && env -i FIXTURE="$fixture" HOME="$fixture/home" XDG_RUNTIME_DIR="$fixture/runtime" PATH="$fixture/bin:/usr/bin:/bin" \
  ORCA_CLI_COMMAND="$fixture/bin/orca" ORCA_SBX_WORKER_CONFIRM_TIMEOUT=2 bash "$sandbox_dir/orca-sbx-worker" --repo name:p --name rel --agent claude --spec-file spec.md) >"$fixture/out" 2>"$fixture/err" || fail "relative spec path"
calls_have "--spec-file $fixture/spec.md"
echo 'Worker: a relative --spec-file is passed as an absolute path'

# --- project not activated ----------------------------------------------------------------
reset
worker "${common[@]}" --agent codex
expect_status 3 'project not sandboxed'
err_has 'Sandboxed projects'
err_has 'not running inside a sandbox'
calls_lack 'worker-start'
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
[[ ! -s $fixture/out ]] || fail "nothing may be printed on stdout when the sandbox is not confirmed"
echo 'Worker: a project that is not sandboxed fails with how to activate it, before the task is handed over; its workspace is removed'

# --- --allow-unsandboxed ------------------------------------------------------------------
reset
worker "${common[@]}" --agent codex --allow-unsandboxed
expect_status 0 'allow-unsandboxed'
out_has 'sandbox: outside'
out_has 'sandbox-name: -'
calls_have 'orchestration worker-start'
calls_lack 'worktree rm'
echo 'Worker: --allow-unsandboxed goes on and says outside'

# --- sandbox not confirmed: stopped, dead agent, daemon down --------------------------------
for broken in sandbox-stopped dead-marker; do
  reset; : >"$fixture/inside"; : >"$fixture/$broken"
  worker "${common[@]}" --agent claude
  expect_status 3 "sandbox not confirmed ($broken)"
  calls_lack 'worker-start'
  calls_have 'worktree rm --worktree id:repo-1::/ws/my-project/feature --force'
done
reset; : >"$fixture/inside"; : >"$fixture/daemon-down"
worker "${common[@]}" --agent claude
expect_status 3 'daemon down'
[[ $(sort -u "$fixture/sbx-calls") == 'daemon status' ]] || fail "sbx must not be asked anything else when its daemon is down (it would start it here)"
# A marker that was there before the launch is not proof (existing workspace).
reset
name=$(python3 -c 'import hashlib; print("orcasbx-existing-claude-" + hashlib.sha256(b"/ws/my-project/existing").hexdigest()[:10])')
printf '[{"name":"%s","id":"id-1","agent":"claude","status":"running","mounts":[]}]\n' "$name" >"$fixture/ls.json"
mkdir -p "$fixture/runtime/orca-sbx/$name.agents"
sleep 300 >/dev/null 2>&1 & echo $! >>"$fixture/pids"; : >"$fixture/runtime/orca-sbx/$name.agents/$!"
worker --existing-worktree id:repo-1::/ws/my-project/existing --agent claude --spec-file "$fixture/spec.md"
expect_status 3 'an agent that was already there is not proof'
calls_lack 'worker-start'
echo 'Worker: stopped sandbox, dead agent, daemon down and a pre-existing agent are not confirmation'

# --- existing workspace --------------------------------------------------------------------
reset; : >"$fixture/inside"
worker --existing-worktree id:repo-1::/ws/my-project/existing --agent claude --spec-file "$fixture/spec.md"
expect_status 0 'existing workspace'
calls_have '^agent launch --agent claude --worktree id:repo-1::/ws/my-project/existing --surface terminal --json$'
calls_lack 'worktree create'
out_has 'sandbox: inside'
reset
worker --existing-worktree id:repo-1::/ws/my-project/existing --agent claude --spec-file "$fixture/spec.md"
expect_status 3 'existing workspace outside'
calls_have '^terminal close --terminal term_claude$'
calls_lack 'worktree rm'
echo 'Worker: an existing workspace is used, and only the terminal this run opened is closed'

# --- start-up menu ------------------------------------------------------------------------
reset; : >"$fixture/inside"; : >"$fixture/menu"
worker "${common[@]}" --agent claude
expect_status 4 'start-up menu'
err_has 'Bypass Permissions mode'
err_has '2. Yes, I accept'
calls_lack 'terminal send|worker-start'
calls_have 'worktree rm --worktree id:repo-1::/ws/my-project/feature --force'
echo 'Worker: a start-up menu returns exit 4 with the screen, accepts nothing, removes the workspace'

# --- failures half way, cleanup ------------------------------------------------------------
reset; : >"$fixture/inside"; : >"$fixture/fail-start"
worker "${common[@]}" --agent codex
expect_status 1 'worker-start fails'
err_has 'worker-start failed'
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
reset; : >"$fixture/inside"; : >"$fixture/fail-wait"
worker "${common[@]}" --agent codex
expect_status 1 'the agent never idles'
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
reset; : >"$fixture/inside"; : >"$fixture/launch-error"; : >"$fixture/fail-wait"
start=$SECONDS
worker "${common[@]}" --agent claude
expect_status 1 'the agent failed to start'
(( SECONDS - start < 4 )) || fail "a failed start was only reported after $((SECONDS - start)) s"
err_has 'The agent is NOT running'
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
calls_lack 'worker-start'
# A signal during a call is handled at once, and the workspace is still removed.
reset; : >"$fixture/inside"; : >"$fixture/hang-wait"
env -i FIXTURE="$fixture" HOME="$fixture/home" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture" PATH="$fixture/bin:/usr/bin:/bin" ORCA_CLI_COMMAND="$fixture/bin/orca" \
  bash "$sandbox_dir/orca-sbx-worker" "${common[@]}" --agent claude >"$fixture/out" 2>"$fixture/err" &
worker_pid=$!
for _ in $(seq 50); do grep -q 'terminal wait' "$fixture/calls" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$worker_pid"
status=0; wait "$worker_pid" || status=$?
expect_status 143 'terminated while waiting'
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
reset; : >"$fixture/inside"; : >"$fixture/chat"
worker "${common[@]}" --agent codex
expect_status 1 'started as chat'
err_has "not in a terminal"
calls_have '^worktree rm --worktree id:repo-1::/ws/my-project/feature --force$'
calls_lack 'worker-start'
reset; : >"$fixture/fail-create"
worker "${common[@]}" --agent codex
expect_status 1 'create fails'
calls_lack 'worktree rm|terminal close|worker-start'
echo 'Worker: a failure after the workspace exists removes that workspace by its id; a failed creation removes nothing'

# --- invalid arguments: nothing reaches orca -------------------------------------------------
reset
: >"$fixture/empty.md"; mkdir -p "$fixture/dir"; head -c 1048577 /dev/zero >"$fixture/big.md"
ln -s "$fixture/spec.md" "$fixture/spec-link.md"
bad() { # description args...
  local description=$1; shift
  reset
  worker "$@"
  expect_status 2 "$description"
  [[ ! -e $fixture/calls ]] || fail "$description: orca was called"
}
ok_args=(--repo name:my-project --name feature --agent claude --spec-file "$fixture/spec.md")
bad 'no arguments'
bad 'unknown option' "${ok_args[@]}" --force
bad 'option without a value' --repo
bad 'a flag as the repo' --repo --setup run --name feature --agent claude --spec-file "$fixture/spec.md"
bad 'flag injection in the name' --repo name:p --name '--run-hooks' --agent claude --spec-file "$fixture/spec.md"
bad 'a name with a space' --repo name:p --name 'a b' --agent claude --spec-file "$fixture/spec.md"
bad 'a name with a separator' --repo name:p --name 'a;rm' --agent claude --spec-file "$fixture/spec.md"
bad 'a name with a newline' --repo name:p --name $'a\nb' --agent claude --spec-file "$fixture/spec.md"
bad 'a repo with a newline' --repo $'name:p\n--run-hooks' --name feature --agent claude --spec-file "$fixture/spec.md"
bad 'an agent that is not sandboxed' --repo name:p --name feature --agent opencode --spec-file "$fixture/spec.md"
bad 'no agent' --repo name:p --name feature --spec-file "$fixture/spec.md"
bad 'no spec file' --repo name:p --name feature --agent claude
bad 'a spec file that does not exist' --repo name:p --name feature --agent claude --spec-file "$fixture/missing.md"
bad 'a spec file that is a folder' --repo name:p --name feature --agent claude --spec-file "$fixture/dir"
bad 'standard input as the spec' --repo name:p --name feature --agent claude --spec-file -
bad 'an empty spec file' --repo name:p --name feature --agent claude --spec-file "$fixture/empty.md"
bad 'a spec file over 1 MiB' --repo name:p --name feature --agent claude --spec-file "$fixture/big.md"
bad 'a spec file with a newline in its path' --repo name:p --name feature --agent claude --spec-file $'/x\n--run-hooks'
bad 'an item that is not a number' "${ok_args[@]}" --item '1; --run-hooks'
bad 'a base branch that is a flag' "${ok_args[@]}" --base-branch --run-hooks
bad 'a base branch with ..' "${ok_args[@]}" --base-branch a..b
bad 'a message id with a space' "${ok_args[@]}" --for 'a b'
bad 'a model that is a flag' "${ok_args[@]}" --model --effort
bad 'a repeated option' "${ok_args[@]}" --agent codex
bad 'repo and existing worktree' "${ok_args[@]}" --existing-worktree id:x
bad 'existing worktree and a name' --existing-worktree id:x --name feature --agent claude --spec-file "$fixture/spec.md"
bad 'an existing worktree that is a flag' --existing-worktree --force --agent claude --spec-file "$fixture/spec.md"
bad 'no repo' --name feature --agent claude --spec-file "$fixture/spec.md"
# A link to a regular file is fine: it is read through the link and passed by its real path.
reset; : >"$fixture/inside"
worker --repo name:p --name feature --agent claude --spec-file "$fixture/spec-link.md"
expect_status 0 'a spec file given by a link'
calls_have "--spec-file $fixture/spec.md"
echo 'Worker: flag injection, odd names and paths, missing or oversized specs and conflicting options are refused before orca is called'

# --- install -------------------------------------------------------------------------------
reset
worker install --dir "$fixture/links"
expect_status 0 'install'
[[ $(readlink "$fixture/links/orca-sbx-worker") == "$sandbox_dir/orca-sbx-worker" ]] || fail "install did not link the command"
worker install --dir "$fixture/links"
expect_status 0 'install again'
rm "$fixture/links/orca-sbx-worker"; echo not-a-link >"$fixture/links/orca-sbx-worker"
worker install --dir "$fixture/links"
expect_status 1 'install over a file'
[[ $(<"$fixture/links/orca-sbx-worker") == not-a-link ]] || fail "install replaced a file"
rm "$fixture/links/orca-sbx-worker"; ln -s /usr/bin/true "$fixture/links/orca-sbx-worker"
worker install --dir "$fixture/links"
expect_status 1 'install over a link to something else'
[[ $(readlink "$fixture/links/orca-sbx-worker") == /usr/bin/true ]] || fail "install replaced a link to something else"
worker install --dir "$fixture/nowhere"
expect_status 1 'install into a missing folder'
rm "$fixture/links/orca-sbx-worker"; ln -s "$sandbox_dir/orca-sbx-worker" "$fixture/links/orca-sbx-worker"
reset; : >"$fixture/inside"
status=0; env -i FIXTURE="$fixture" HOME="$fixture/home" XDG_RUNTIME_DIR="$fixture/runtime" PATH="$fixture/bin:/usr/bin:/bin" ORCA_CLI_COMMAND="$fixture/bin/orca" \
  ORCA_SBX_WORKER_CONFIRM_TIMEOUT=2 "$fixture/links/orca-sbx-worker" "${common[@]}" --agent claude >"$fixture/out" 2>"$fixture/err" || status=$?
expect_status 0 'run through the link'
echo 'Worker: install links the command only over its own link, and the link works'

echo 'Worker: all checks passed'
