#!/usr/bin/env bash
# Exercises orca-sbx-run and orca-sbx-ensure against a fake `sbx`: no sandbox is ever created.
set -euo pipefail

sandbox_dir=$(cd "$(dirname "$0")/../sandbox" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/launch.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
export FIXTURE="$fixture" SANDBOX_DIR="$sandbox_dir"
mkdir -p "$fixture/bin" "$fixture/ws" "$fixture/tmp" "$fixture/runtime" "$fixture/userhome/.codex"

cat >"$fixture/bin/sbx" <<'STUB'
#!/bin/bash
set -eu
case "$1 ${2:-}" in
  'daemon status') echo '  Status:  ● running' ;;
  'ls -q') cat "$FIXTURE/sandboxes" ;;
  'ls --json')
    # A sandbox replaced under the same name: after the Nth listing it has another id.
    if [[ -e $FIXTURE/swap-id-after-reads ]]; then
      reads=$(( $(cat "$FIXTURE/id-reads") + 1 )); echo "$reads" >"$FIXTURE/id-reads"
      if (( reads > $(cat "$FIXTURE/swap-id-after-reads") )); then sed 's/"id-1"/"id-2"/' "$FIXTURE/ls.json"; exit 0; fi
    fi
    cat "$FIXTURE/ls.json" ;;
  'policy ls')
    [[ ! -e $FIXTURE/hang-ls ]] || exec /usr/bin/sleep 30
    [[ ! -e $FIXTURE/fail-ls ]] || { echo "policy ls refused by the test" >&2; exit 1; }
    [[ ! -e $FIXTURE/fail-ls-for || $3 != "$(<"$FIXTURE/fail-ls-for")" ]] || { echo "policy ls of $3 refused by the test" >&2; exit 1; }
    [[ ! -e $FIXTURE/bad-ls-json ]] || { echo 'not json'; exit 0; }
    if [[ -e $FIXTURE/gate ]]; then
      : >"$FIXTURE/gate-hit"
      while [[ -e $FIXTURE/gate ]]; do /usr/bin/sleep 0.1; done
    fi
    # The static rules plus the sandbox-scoped ports opened and not yet closed in this run.
    python3 - <<'PY'
import json, os
f = os.environ["FIXTURE"]
rules = json.load(open(f + "/policy.json"))["rules"]
if os.path.exists(f + "/open-ports"):
    for port in open(f + "/open-ports").read().split():
        rules.append({"scope": "sandbox", "applies_to": "orcasbx-test-codex", "resources": [port]})
print(json.dumps({"rules": rules}))
PY
    ;;
  'policy allow')
    echo "$*" >>"$FIXTURE/calls"
    if [[ -e $FIXTURE/fail-allow ]]; then echo "rule refused by the test" >&2; exit 1; fi
    echo "${@: -1}" >>"$FIXTURE/open-ports"
    ;;
  'policy rm')
    echo "$*" >>"$FIXTURE/calls"
    # The real sbx asks for confirmation unless --force is given, and fails without a terminal.
    [[ " $* " == *' --force '* ]] || { echo "error: stdin is not a terminal; pass --force to skip the confirmation" >&2; exit 1; }
    if [[ -e $FIXTURE/fail-rm || ( -e $FIXTURE/fail-rm-late && -e $FIXTURE/exec-ready ) ]]; then echo "rm refused by the test" >&2; exit 1; fi
    [[ ! -e $FIXTURE/open-ports ]] || { grep -vFx -- "${@: -1}" "$FIXTURE/open-ports" >"$FIXTURE/open-ports.new" || true; mv "$FIXTURE/open-ports.new" "$FIXTURE/open-ports"; }
    ;;
  'rm '*)
    echo "$*" >>"$FIXTURE/calls"
    [[ ! -e $FIXTURE/hang-rm ]] || exec /usr/bin/sleep 30
    [[ ! -e $FIXTURE/fail-sbx-rm ]] || { echo "sbx rm refused by the test" >&2; exit 1; }
    ;;
  'create '*)
    echo "$*" >>"$FIXTURE/calls"
    # sbx must not read the terminal of the launch (a background process group is stopped by it).
    readlink /proc/$$/fd/0 >"$FIXTURE/create-stdin"
    # The new sandbox exists from now on, with the plugin mount it was asked for.
    for arg in "$@"; do [[ $arg != *:/opt/orca-sbx:ro ]] || sed -i "s|\"[^\"]*:/opt/orca-sbx:ro\"|\"$arg\"|" "$FIXTURE/ls.json"; done
    cp "$FIXTURE/userhome/.local/state/orca-sbx/owned/orcasbx-test-codex.creating" "$FIXTURE/pending-at-create" 2>/dev/null || true
    # An obstacle where orca-sbx will write the record, as a failure to write would be.
    [[ ! -e $FIXTURE/obstacle-after-create ]] || mkdir -p "$FIXTURE/userhome/.local/state/orca-sbx/owned/orcasbx-test-codex.new"
    ;;
  'exec '*)
    echo "exec" >>"$FIXTURE/calls"
    echo $$ >"$FIXTURE/sbx-pid"
    printf '%s\n' "$@" >"$FIXTURE/exec-args"
    while [[ $# -gt 0 && $1 != --env-file ]]; do shift; done
    [[ $# -gt 1 ]] || { echo "sbx exec called without --env-file" >&2; exit 1; }
    cp "$2" "$FIXTURE/env-seen"
    stat -c %a "$2" >"$FIXTURE/env-mode"
    echo "$2" >"$FIXTURE/env-path"
    # Anything in any process's command line is readable by every user of the machine.
    python3 - >"$FIXTURE/cmdline-leaks" <<'PY'
import glob, os
secret = os.environ["SECRET"].encode()
for path in glob.glob("/proc/[0-9]*/cmdline"):
    try:
        if secret in open(path, "rb").read() and path != f"/proc/{os.getpid()}/cmdline":
            print(path)
    except OSError:
        pass
PY
    : >"$FIXTURE/exec-ready"
    [[ ! -e $FIXTURE/hang ]] || while :; do /usr/bin/sleep 0.1; done
    exit "$(cat "$FIXTURE/exec-status" 2>/dev/null || echo 7)"
    ;;
  *) echo "unexpected sbx $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$fixture/bin/sbx"

ws="$fixture/ws"
sandbox=orcasbx-test-codex

# reset <plugin-folder-mounted-in-the-sandbox>
reset() {
  rm -f "$fixture"/{exec-args,exec-status,open-ports,calls,create-stdin,env-seen,env-mode,env-path,cmdline-leaks,exec-ready,fail-allow,hang,out,err}
  rm -rf "$fixture"/obstacle-after-create "$fixture"/pending-at-create "$fixture"/swap-id-after-reads "$fixture"/id-reads "$fixture"/fail-sbx-rm
  rm -f "$fixture"/{fail-ls,fail-ls-for,bad-ls-json,hang-ls,fail-rm,fail-rm-late,hang-rm,gate,gate-hit,sbx-pid}
  rm -rf "$fixture/runtime"/* "$fixture/tmp"/* "$fixture/userhome/.local" "$fixture/userhome/.config"
  echo "$sandbox" >"$fixture/sandboxes"
  printf '[{"name":"%s","id":"id-1","mounts":["%s","%s:/opt/orca-sbx:ro"]}]\n' "$sandbox" "$ws" "${1:-$sandbox_dir}" >"$fixture/ls.json"
  echo '{"rules":[]}' >"$fixture/policy.json"
  : >"$fixture/userhome/.codex/hooks.json"
  rm -f "$fixture/userhome/.codex/hooks.json"
}

# own_sandbox: records that orca-sbx created the sandbox (the id the fixture's `sbx ls` gives it).
# write_record <id> [template]: the record in the explicit format (no template: default-image).
write_record() {
  mkdir -p "$fixture/userhome/.local/state/orca-sbx/owned"
  printf 'orca-sbx-record 1\nid %s\n%s\n' "$1" "$([[ -n ${2:-} ]] && echo "template $2" || echo default-image)" >"$fixture/userhome/.local/state/orca-sbx/owned/$sandbox"
}
own_sandbox() {
  mkdir -p "$fixture/userhome/.local/state/orca-sbx/owned"
  write_record "${1:-id-1}" "${2:-}"
}
owned_dir=$fixture/userhome/.local/state/orca-sbx/owned
record_id() { sed -n 's/^id //p' "$owned_dir/$sandbox"; }
record_template_of() { sed -n 's/^template //p;s/^default-image$/default/p' "$owned_dir/$sandbox"; }
runs() { ls -A "$fixture/runtime/orca-sbx/runs" 2>/dev/null || true; }

agent_command=(codex --flag)
# launch [env assignments...]: runs the agent launcher the way a shim does.
launch() {
  (cd "$ws" && env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
    PATH="${LAUNCH_PATH:-$fixture/bin:/usr/bin}" SECRET=hunter2-secret-value ORCA_SECRET_TOKEN=hunter2-secret-value \
    ORCA_AGENT_HOOK_PORT=4545 ORCA_AGENT_SESSION_ID=session-1 ORCA_TERMINAL_HANDLE=term-1 \
    ORCA_ENVIRONMENT=remote-test ORCA_PAIRING_CODE=fake-pairing-code ORCA_REMOTE_PAIRING=1 ORCA_CLAUDE_PROFILE_POINTER=/elsewhere \
    TERM=xterm "$@" \
    bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex "${agent_command[@]}") >"$fixture/out" 2>"$fixture/err"
}

fail() { echo "FAIL: $1" >&2; sed 's/^/  stderr: /' "$fixture/err" >&2 || true; exit 1; }
calls_have() { grep -Fxq -- "$1" "$fixture/calls" || fail "expected sbx call: $1"; }
no_leftovers() {
  [[ -z $(ls -A "$fixture/tmp") ]] || fail "temporary files left in TMPDIR: $(ls -A "$fixture/tmp")"
  [[ -z $(runs) ]] || fail "run folders left behind: $(runs)"
}

# --- happy path: secrets go through a private file, stale rules are cleaned, ports are closed
reset
cat >"$fixture/policy.json" <<'JSON'
{"rules":[
 {"scope":"global","applies_to":"all","resources":["localhost:9999"]},
 {"scope":"sandbox","applies_to":"orcasbx-test-codex","resources":["localhost:4444","example.com:443"]}]}
JSON
status=0; launch || status=$?
[[ $status == 7 ]] || fail "the agent's exit status was not propagated (got $status)"
[[ ! -s $fixture/cmdline-leaks ]] || fail "secret visible in a command line: $(cat "$fixture/cmdline-leaks")"
for name in ORCA_AGENT_SESSION_ID ORCA_TERMINAL_HANDLE ORCA_AGENT_HOOK_PORT; do
  grep -q "^$name=." "$fixture/env-seen" || fail "$name (hooks and identity) not passed through the env file"
done
# The other way round: only that list goes in. Pairing and server selectors, and any other ORCA_*
# variable the launcher does not know, stay on the host.
for name in ORCA_ENVIRONMENT ORCA_PAIRING_CODE ORCA_REMOTE_PAIRING ORCA_SECRET_TOKEN ORCA_CLAUDE_PROFILE_POINTER; do
  ! grep -q "^$name=" "$fixture/env-seen" || fail "$name reached the sandbox"
done
! grep -Fq -e remote-test -e fake-pairing-code -e hunter2-secret-value "$fixture/env-seen" || fail "a value that must stay on the host reached the sandbox"
grep -q '^ORCA_SBX_BROKER_TOKEN=.\+' "$fixture/env-seen" || fail "broker token missing from the env file"
grep -Fxq 'ORCA_SBX_BROKER_ROOTS' "$fixture/env-seen" && fail "broker roots leaked to the sandbox"
grep -q '^SECRET=' "$fixture/env-seen" && fail "a non-ORCA variable was forwarded"
[[ $(cat "$fixture/env-mode") == 600 ]] || fail "env file mode is $(cat "$fixture/env-mode"), not 600"
[[ ! -e $(cat "$fixture/env-path") ]] || fail "env file not removed on exit"
calls_have "policy rm network --force --sandbox $sandbox --resource localhost:4444"
grep -Fq 'localhost:9999' "$fixture/calls" && fail "a global rule was removed"
grep -Fq 'policy allow network --sandbox orcasbx-test-codex localhost:4545' "$fixture/calls" || fail "hook port not opened"
[[ $(grep -c 'policy rm .*localhost:4545' "$fixture/calls") -ge 1 ]] || fail "hook port not closed when the last agent left"
[[ ! -s $fixture/open-ports ]] || fail "ports still open after the agent left: $(cat "$fixture/open-ports")"
no_leftovers
echo 'Launch: secrets off the command line, mode-600 file removed, localhost rules cleaned'

# --- a live neighbour keeps the hook port open
reset
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
status=0; launch || status=$?
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ $status == 7 ]] || fail "launch with a neighbour failed"
grep -Fq 'policy rm network --force --sandbox orcasbx-test-codex --resource localhost:4545' "$fixture/calls" && fail "hook port closed while another agent runs"
echo 'Another live agent in the sandbox: the hooks port stays open'

# --- signals still remove the env file
reset; touch "$fixture/hang"
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 \
  bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out" 2>"$fixture/err" &
runner=$!
for _ in $(seq 100); do [[ -e $fixture/exec-ready ]] && break; sleep 0.1; done
[[ -e $fixture/exec-ready ]] || fail "the launcher never reached sbx exec"
env_path=$(cat "$fixture/env-path")
[[ -e $env_path ]] || fail "env file missing while the agent runs"
kill -TERM -- "-$runner"
wait "$runner" || true
[[ ! -e $env_path ]] || fail "env file survived SIGTERM"
no_leftovers
echo 'SIGTERM: the environment file is removed'

# --- startup failures abort with a clear message and never reach sbx exec
expect_abort() { # description message
  local status=0
  launch "${@:3}" || status=$?
  [[ $status != 0 && $status != 7 ]] || fail "$1: expected the launch to abort (status $status)"
  grep -Fq -- "$2" "$fixture/err" || fail "$1: message '$2' not on stderr"
  [[ ! -e $fixture/exec-ready ]] || fail "$1: the agent started anyway"
  no_leftovers
  echo "Aborts with a clear error: $1"
}

reset
mkdir -p "$fixture/nopython"
for tool in /usr/bin/*; do [[ ${tool##*/} == python3* ]] || ln -s "$tool" "$fixture/nopython/${tool##*/}"; done
ln -s "$fixture/bin/sbx" "$fixture/nopython/sbx"
LAUNCH_PATH="$fixture/nopython" expect_abort 'missing python3' "'python3' is required"

# The preflight names the platform it refuses.
mkdir -p "$fixture/notlinux"
for tool in /usr/bin/*; do ln -sf "$tool" "$fixture/notlinux/${tool##*/}"; done
rm -f "$fixture/notlinux/uname"
printf '#!/bin/sh\necho Darwin\n' >"$fixture/notlinux/uname"
chmod +x "$fixture/notlinux/uname"
ln -sf "$fixture/bin/sbx" "$fixture/notlinux/sbx"
reset
LAUNCH_PATH="$fixture/notlinux" expect_abort 'not Linux' 'only Linux is supported (found Darwin)'

reset; touch "$fixture/fail-allow"
expect_abort 'sbx policy allow fails' 'could not open host port'

# A broker that never reports a port, and one that dies right after printing it.
mkdir -p "$fixture/badbroker"
for tool in /usr/bin/*; do ln -sf "$tool" "$fixture/badbroker/${tool##*/}"; done
ln -sf "$fixture/bin/sbx" "$fixture/badbroker/sbx"
rm "$fixture/badbroker/python3"
cat >"$fixture/badbroker/python3" <<'STUB'
#!/bin/bash
if [[ $1 == */orca-broker.py ]]; then
  echo "broker crashed on purpose" >&2
  [[ ${BROKER_MODE:-} != dies-after-port ]] || { echo 4321; exit 1; }
  exit 1
fi
exec /usr/bin/python3 "$@"
STUB
chmod +x "$fixture/badbroker/python3"
reset
LAUNCH_PATH="$fixture/badbroker" expect_abort 'broker reports no port' 'did not report a port'
reset
LAUNCH_PATH="$fixture/badbroker" expect_abort 'broker dies' 'exited right after starting' BROKER_MODE=dies-after-port

# --- a corrupt hooks.json warns and the agent still starts, without hooks
reset
echo '{ not json' >"$fixture/userhome/.codex/hooks.json"
status=0; launch || status=$?
[[ $status == 7 ]] || fail "corrupt hooks.json stopped the agent"
grep -Fq 'cannot use the Codex hooks' "$fixture/err" || fail "no warning about the corrupt hooks.json"
grep -Fq 'starting codex without Orca hooks' "$fixture/err" || fail "no notice that hooks are off"
grep -q '^ORCA_SBX_CODEX_HOOKS=' "$fixture/env-seen" && fail "hooks passed despite the corrupt file"
echo 'Corrupt hooks.json: warning on stderr and the agent starts'

# --- stale /opt/orca-sbx mount: the sandbox is recreated, unless agents run in it
reset "$fixture/old-plugin-folder"; own_sandbox
status=0; launch || status=$?
[[ $status == 7 ]] || fail "stale mount: launch failed"
calls_have "rm --force $sandbox"
grep -Fq "create --no-progress --name $sandbox" "$fixture/calls" || fail "stale mount: sandbox not recreated"
grep -Fq 'recreating it' "$fixture/err" || fail "stale mount: no notice on stderr"
echo 'Outdated /opt/orca-sbx mount of a sandbox orca-sbx created: recreated, ownership kept'

reset
status=0; launch || status=$?
[[ $status == 7 ]] || fail "up-to-date sandbox: launch failed"
grep -Fq 'rm --force' "$fixture/calls" && fail "an up-to-date sandbox was removed"

reset "$fixture/old-plugin-folder"; own_sandbox
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
expect_abort 'stale mount with live agents' 'has agents running'
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ ! -e $fixture/calls ]] || ! grep -Fq 'rm --force' "$fixture/calls" || fail "a sandbox with live agents was removed"


# --- ownership: only a sandbox orca-sbx created is deleted, and only with the id it recorded
reset "$fixture/old-plugin-folder"; own_sandbox
status=0; launch || status=$?
[[ $(record_id) == id-1 ]] || fail "ownership not recorded after recreating the sandbox"

reset "$fixture/old-plugin-folder"   # same name and a stale mount, but orca-sbx has no record of it
expect_abort 'foreign sandbox with the name and a stale mount' 'no valid record of creating it'
grep -Fq 'sbx rm orcasbx-test-codex' "$fixture/err" || fail "the message does not say how to remove the sandbox by hand"
[[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "a sandbox orca-sbx did not create was removed: $(cat "$fixture/calls")"

reset "$fixture/old-plugin-folder"; own_sandbox id-of-a-sandbox-that-was-deleted-and-replaced
expect_abort 'sandbox recreated by someone else under the same name' 'no valid record of creating it'
[[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "a replaced sandbox was removed"

reset   # fresh creation records the id; an existing up-to-date sandbox without a record is used, not adopted
echo "" >"$fixture/sandboxes"
status=0; launch || status=$?
[[ $status == 7 ]] || fail "creating a sandbox failed"
grep -Fq "create --no-progress --name $sandbox" "$fixture/calls" || fail "sandbox not created"
[[ $(record_id) == id-1 ]] || fail "ownership not recorded on creation"
reset
status=0; launch || status=$?
[[ $status == 7 ]] || fail "an up-to-date sandbox without a record was not used"
[[ ! -e $fixture/userhome/.local/state/orca-sbx/owned/$sandbox ]] || fail "using a sandbox without a record wrote an ownership record for it"
echo 'Ownership: only sandboxes recorded by orca-sbx are deleted; foreign and replaced ones are left alone'

# --- policy errors are not hidden: no verified clean policy, no agent
reset; touch "$fixture/fail-ls"
expect_abort 'sbx policy ls fails' 'could not list the network rules'
reset; touch "$fixture/bad-ls-json"
expect_abort 'sbx policy ls prints garbage' 'could not read the network rules'
reset; touch "$fixture/fail-rm"
cat >"$fixture/policy.json" <<'JSON'
{"rules":[{"scope":"sandbox","applies_to":"orcasbx-test-codex","resources":["localhost:4444"]}]}
JSON
expect_abort 'sbx policy rm fails' 'could not remove the rule for localhost:4444'
grep -Fq 'not starting the agent' "$fixture/err" || fail "the abort does not say the policy could not be verified"

# A failure while leaving is logged, the agent's status is kept, and the next launch finishes the job.
reset; touch "$fixture/fail-rm-late"
status=0; launch || status=$?
[[ $status == 7 ]] || fail "a cleanup failure changed the agent's exit status ($status)"
grep -Fq 'may be left open' "$fixture/err" || fail "the failed cleanup was not reported"
[[ $(runs | wc -l) == 1 ]] || fail "the run folder of the failed cleanup is gone: $(runs)"
for leftover_env in "$fixture"/runtime/orca-sbx/runs/*/env; do
  [[ ! -e $leftover_env ]] || fail "the environment file survived a failed cleanup"
done
leftover_port=$(cut -d: -f2 "$fixture/open-ports" | head -n1)
[[ -n $leftover_port ]] || fail "no rule was left open by the failing cleanup"
rm -f "$fixture/fail-rm-late" "$fixture/exec-ready" "$fixture/calls"
status=0; launch || status=$?
[[ $status == 7 ]] || fail "the launch after a failed cleanup failed"
grep -Fq 'cleaning up a launch that was killed' "$fixture/err" || fail "the next launch did not recover the leftovers"
calls_have "policy rm network --force --sandbox $sandbox --resource localhost:$leftover_port"
no_leftovers
echo 'A failing cleanup is reported and the next launch removes the rule and the run folder'

# --- SIGKILL: the broker dies with its launcher; the next launch removes the leftovers, and the
# rule of the dead launch even while another agent keeps the sandbox busy
reset; touch "$fixture/hang"
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 \
  bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out" 2>"$fixture/err" &
runner=$!
for _ in $(seq 100); do [[ -e $fixture/exec-ready ]] && break; sleep 0.1; done
[[ -e $fixture/exec-ready ]] || fail "the launcher never reached sbx exec"
broker=
for pid in $(pgrep -P "$runner" || true); do
  if tr '\0' ' ' <"/proc/$pid/cmdline" | grep -Fq orca-broker.py; then broker=$pid; fi
done
[[ -n $broker ]] || fail "could not find the broker of the launch"
env_path=$(cat "$fixture/env-path")
dead_port=$(cut -d: -f2 "$fixture/open-ports" | head -n1)
kill -KILL "$runner"
kill "$(cat "$fixture/sbx-pid")" 2>/dev/null || true   # the fake sbx exec outlives its parent
wait "$runner" 2>/dev/null || true
for _ in $(seq 50); do kill -0 "$broker" 2>/dev/null || break; sleep 0.1; done
! kill -0 "$broker" 2>/dev/null || { kill "$broker"; fail "the broker outlived its SIGKILLed launcher"; }
[[ -e $env_path ]] || fail "test premise: SIGKILL cannot clean up, the env file should still be there"
grep -Fq "$dead_port" "$fixture/open-ports" || fail "test premise: the dead launch's rule should still be open"
rm -f "$fixture/hang" "$fixture/exec-ready" "$fixture/calls"
# A live neighbour keeps the sandbox busy: only the dead launch's own rule may be removed.
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
status=0; launch || status=$?
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ $status == 7 ]] || fail "the launch after a SIGKILL failed ($status)"
[[ ! -e $env_path ]] || fail "the environment file of the killed launch was not removed"
calls_have "policy rm network --force --sandbox $sandbox --resource localhost:$dead_port"
grep -Fq 'cleaning up a launch that was killed' "$fixture/err" || fail "no notice about the recovery"
no_leftovers
echo 'SIGKILL: the broker dies with the launcher; the next launch removes the env file and the rule'

# --- an unrelated live launch is never touched by the recovery
reset
mkdir -p "$fixture/runtime/orca-sbx/runs/run.live"
sleep 30 & other=$!
printf '%s %s\n' "$other" "$(bash -c 'source "$1"; process_start "$2"' _ "$sandbox_dir/orca-sbx-common.sh" "$other")" >"$fixture/runtime/orca-sbx/runs/run.live/owner"
echo "$sandbox" >"$fixture/runtime/orca-sbx/runs/run.live/sandbox"
echo 4242 >"$fixture/runtime/orca-sbx/runs/run.live/port"
: >"$fixture/runtime/orca-sbx/runs/run.live/env"
status=0; launch || status=$?
kill "$other"; wait "$other" 2>/dev/null || true
[[ $status == 7 ]] || fail "launch next to a live launch failed"
[[ -e $fixture/runtime/orca-sbx/runs/run.live/env ]] || fail "the run folder of a live launch was removed"
echo 'Recovery leaves the run folders of live launches alone'

# --- administrative sbx calls time out; the agent itself is not timed
reset; touch "$fixture/hang-ls"
start=$SECONDS
expect_abort 'sbx policy ls hangs' 'could not list the network rules' ORCA_SBX_ADMIN_TIMEOUT=1
(( SECONDS - start < 20 )) || fail "a hanging sbx policy ls stalled the launch for $((SECONDS - start))s"
reset "$fixture/old-plugin-folder"; own_sandbox; touch "$fixture/hang-rm"
start=$SECONDS
expect_abort 'sbx rm hangs' 'could not remove the outdated sandbox' ORCA_SBX_ADMIN_TIMEOUT=1
(( SECONDS - start < 20 )) || fail "a hanging sbx rm stalled the launch for $((SECONDS - start))s"
reset; touch "$fixture/hang"   # a long-running agent is never cut short by the admin timeout
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 ORCA_SBX_ADMIN_TIMEOUT=1 \
  bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out" 2>"$fixture/err" &
runner=$!
for _ in $(seq 100); do [[ -e $fixture/exec-ready ]] && break; sleep 0.1; done
sleep 3
kill -0 "$runner" 2>/dev/null || fail "the agent was cut short after the admin timeout"
kill -TERM -- "-$runner"; wait "$runner" || true
no_leftovers
echo 'Administrative sbx calls time out; the interactive agent is not timed'

# --- one lock protocol: a launch that already passed ensure cannot lose its sandbox to another
# plugin version that wants to recreate it
reset; own_sandbox; touch "$fixture/gate"
cp -r "$sandbox_dir" "$fixture/other-plugin"
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 \
  bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out-a" 2>"$fixture/err-a" &
first=$!
for _ in $(seq 100); do [[ -e $fixture/gate-hit ]] && break; sleep 0.1; done
[[ -e $fixture/gate-hit ]] || fail "the first launch never reached the registration step"
touch "$fixture/hang"
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 \
  bash "$fixture/other-plugin/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out-b" 2>"$fixture/err-b" &
second=$!
sleep 1.5
kill -0 "$second" 2>/dev/null || fail "the second launch did not wait for the first one: $(cat "$fixture/err-b")"
! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "the sandbox was removed while an agent was about to register"
rm -f "$fixture/gate"
status=0; wait "$second" || status=$?
[[ $status != 0 ]] || fail "the second launch went on although an agent is running"
grep -Fq 'has agents running' "$fixture/err-b" || fail "the second launch did not stop for the running agent: $(cat "$fixture/err-b")"
! grep -Fq 'rm --force' "$fixture/calls" || fail "the sandbox of a registered agent was removed"
kill -TERM -- "-$first"; wait "$first" || true
no_leftovers
echo 'Locks: recreation waits for the agent that is about to register, then refuses to delete its sandbox'

# --- recovery outside a launch: recover_other <sandbox> runs what a launch of <sandbox> does first
# shellcheck disable=SC2016  # the single quotes are the point: the inner shell expands them
recover_other() {
  env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
    PATH="$fixture/bin:/usr/bin" "$@" \
    bash -c 'HERE=$1; source "$HERE/orca-sbx-common.sh"; recover_orphans "$2"' _ "$sandbox_dir" "$other_sandbox" >"$fixture/out" 2>"$fixture/err"
}
other_sandbox=orcasbx-other-codex
# dead_run <name> <sandbox> <port>: a run folder whose launcher is gone
dead_run() {
  local dir=$fixture/runtime/orca-sbx/runs/$1
  mkdir -p "$dir"
  printf '%s\n' "99999999 1" >"$dir/owner"
  printf '%s\n' "$2" >"$dir/sandbox"
  printf '%s\n' "$3" >"$dir/port"
}

# --- SIGKILL of the last agent: nobody is left to close the hooks port, so the recovery does
reset; touch "$fixture/hang"
(cd "$ws" && exec setsid env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
  PATH="$fixture/bin:/usr/bin" SECRET=x ORCA_AGENT_HOOK_PORT=4545 \
  bash "$sandbox_dir/orca-sbx-run" "$sandbox" codex codex) >"$fixture/out" 2>"$fixture/err" &
runner=$!
for _ in $(seq 100); do [[ -e $fixture/exec-ready ]] && break; sleep 0.1; done
[[ -e $fixture/exec-ready ]] || fail "the launcher never reached sbx exec"
kill -KILL "$runner"
kill "$(cat "$fixture/sbx-pid")" 2>/dev/null || true
wait "$runner" 2>/dev/null || true
grep -Fq 'localhost:4545' "$fixture/open-ports" || fail "test premise: the hooks rule should still be open after SIGKILL"
rm -f "$fixture/hang" "$fixture/exec-ready" "$fixture/calls"
recover_other || fail "the recovery failed: $(cat "$fixture/err")"
calls_have "policy rm network --force --sandbox $sandbox --resource localhost:4545"
[[ ! -s $fixture/open-ports ]] || fail "rules left open after the last agent was killed: $(cat "$fixture/open-ports")"
[[ -z $(runs) ]] || fail "run folder left behind: $(runs)"
echo 'SIGKILL of the last agent: the recovery also removes the hooks port rule'

# A neighbour that is alive keeps the hooks port.
reset
printf 'localhost:7777\nlocalhost:4545\n' >"$fixture/open-ports"
dead_run run.dead "$sandbox" 7777
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
recover_other || fail "the recovery failed: $(cat "$fixture/err")"
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ $(cat "$fixture/open-ports") == localhost:4545 ]] || fail "the recovery touched rules other than the dead launch's: $(cat "$fixture/open-ports")"
echo 'Recovery with a live neighbour removes only the dead launch rule'

# --- a launch folder of ANOTHER sandbox that cannot be cleaned does not stop this launch
reset; printf '%s\n%s\n' "$sandbox" "$other_sandbox" >"$fixture/sandboxes"
dead_run run.other "$other_sandbox" 7777
echo "$other_sandbox" >"$fixture/fail-ls-for"
status=0; launch || status=$?
[[ $status == 7 ]] || fail "a broken folder of another sandbox stopped the launch (status $status)"
grep -Fq "launch run.other of sandbox $other_sandbox" "$fixture/err" || fail "no warning about the other sandbox's folder"
[[ -d $fixture/runtime/orca-sbx/runs/run.other ]] || fail "the folder of the other sandbox was dropped although it was not cleaned"
echo 'A pending cleanup of another sandbox only warns'

# ...but the same failure in the sandbox being started does stop it
reset; dead_run run.same "$sandbox" 7777
echo "$sandbox" >"$fixture/fail-ls-for"
status=0; launch || status=$?
[[ $status != 0 && $status != 7 && ! -e $fixture/exec-ready ]] || fail "a killed launch of this very sandbox that cannot be cleaned did not stop the launch (status $status)"
grep -Fq 'could not clean up the network rule left by a killed launch (run.same)' "$fixture/err" || fail "no message for the folder of this sandbox"
[[ -d $fixture/runtime/orca-sbx/runs/run.same ]] || fail "the folder was dropped without being cleaned"
echo 'A pending cleanup of this sandbox stops the launch'
rm -rf "$fixture/runtime"/*

# --- another sandbox's lock is waited for only briefly
reset; printf '%s\n%s\n' "$sandbox" "$other_sandbox" >"$fixture/sandboxes"
mkdir -p "$fixture/runtime/orca-sbx"
dead_run run.busy "$sandbox" 7777
( flock 9; exec sleep 60 ) 9>"$fixture/runtime/orca-sbx/$sandbox.lock" & holder=$!  # exec: the pid is the one that holds the lock
for _ in $(seq 50); do flock -n "$fixture/runtime/orca-sbx/$sandbox.lock" true || break; sleep 0.1; done
flock -n "$fixture/runtime/orca-sbx/$sandbox.lock" true && fail "test premise: the lock should be held"
start=$SECONDS
recover_other ORCA_SBX_FOREIGN_LOCK_TIMEOUT=1 ORCA_SBX_LOCK_TIMEOUT=300 || fail "a busy foreign lock stopped the launch: $(cat "$fixture/err")"
kill "$holder"; wait "$holder" 2>/dev/null || true
(( SECONDS - start < 20 )) || fail "waited $((SECONDS - start))s for another sandbox's lock"
grep -Fq 'does not stop this launch' "$fixture/err" || fail "no warning about the busy lock"
[[ -d $fixture/runtime/orca-sbx/runs/run.busy ]] || fail "the folder was dropped without being cleaned"
echo 'A busy lock of another sandbox is waited for briefly, then skipped'

# --- orca-sbx-remove (what the worker runs when a workspace is deleted): the same ownership and
# lock rules as the recreation in orca-sbx-ensure
# remove_sandbox <sandbox> [env assignments...]
remove_sandbox() {
  local name=$1; shift
  env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" \
    PATH="$fixture/bin:/usr/bin" "$@" bash "$sandbox_dir/orca-sbx-remove" "$name" ${REMOVE_EXPECT:+"$REMOVE_EXPECT"} >"$fixture/out" 2>"$fixture/err"
}
owned_record=$fixture/userhome/.local/state/orca-sbx/owned/$sandbox
expect_kept() { # description message [status]
  local status=0
  remove_sandbox "$sandbox" "${@:4}" || status=$?
  [[ $status == "${3:-3}" ]] || fail "$1: expected status ${3:-3}, got $status"
  grep -Fq -- "$2" "$fixture/err" || fail "$1: message '$2' not on stderr"
  ! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "$1: the sandbox was removed"
  echo "Removal refused: $1"
}

reset; own_sandbox
remove_sandbox "$sandbox" || fail "removing an owned sandbox failed: $(cat "$fixture/err")"
calls_have "rm --force $sandbox"
[[ ! -e $owned_record ]] || fail "the ownership record survived the removal"
echo 'Removal: an owned sandbox without agents is removed together with its record'

reset
expect_kept 'no ownership record' 'no valid record of having been created by orca-sbx'
reset; own_sandbox other-id
expect_kept 'the record belongs to another sandbox with the same name' 'no valid record of having been created by orca-sbx'
reset; own_sandbox
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
expect_kept 'an agent is running in it' 'has agents running'
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ -e $owned_record ]] || fail "the record of a sandbox that was kept is gone"
reset; own_sandbox
mkdir -p "$fixture/runtime/orca-sbx"
( flock 9; exec sleep 60 ) 9>"$fixture/runtime/orca-sbx/$sandbox.lock" & holder=$!  # exec: the pid is the one that holds the lock
for _ in $(seq 50); do flock -n "$fixture/runtime/orca-sbx/$sandbox.lock" true || break; sleep 0.1; done
start=$SECONDS
expect_kept 'its lock is held by a launch' 'is busy' 1 ORCA_SBX_REMOVE_LOCK_TIMEOUT=1
kill "$holder"; wait "$holder" 2>/dev/null || true
(( SECONDS - start < 20 )) || fail "waited $((SECONDS - start))s for the lock"
reset; own_sandbox; touch "$fixture/hang-rm"
start=$SECONDS
status=0; remove_sandbox "$sandbox" ORCA_SBX_ADMIN_TIMEOUT=1 || status=$?
[[ $status == 1 ]] || fail "a hanging sbx rm gave status $status"
grep -Fq 'could not remove sandbox' "$fixture/err" || fail "a hanging sbx rm was not reported (status $status)"
(( SECONDS - start < 20 )) || fail "a hanging sbx rm stalled the removal for $((SECONDS - start))s"
[[ -e $owned_record ]] || fail "the record was dropped although the sandbox was not removed"
status=0; remove_sandbox 'someone-elses-sandbox' || status=$?
[[ $status == 1 ]] || fail "a foreign name gave status $status"
grep -Fq 'not the name of an orca-sbx sandbox' "$fixture/err" || fail "a foreign name was not refused (status $status)"
echo 'Removal: a busy lock, a hanging sbx rm and a foreign name never delete anything'

# --- sbx could not run the agent (125: the daemon died, the sandbox is gone): say so on the terminal
reset
own_sandbox
echo 125 >"$fixture/exec-status"
status=0; launch || status=$?
[[ $status == 125 ]] || fail "sbx's status 125 was not propagated (got $status)"
grep -Fq 'orca-sbx: error: sbx could not run codex in sandbox orcasbx-test-codex' "$fixture/err" || fail "no clear error when sbx could not run the agent"
grep -Fq 'The agent is NOT running' "$fixture/err" || fail "the terminal is not told that the agent is not running"
no_leftovers
reset
echo 7 >"$fixture/exec-status"
status=0; launch || status=$?
! grep -Fq 'The agent is NOT running' "$fixture/err" || fail "the agent's own exit status 7 was reported as an sbx failure"
echo 'Agent not run: status 125 gets a clear error, any other status is the agent'"'"'s own'

# --- template: which image the sandbox is created from, and when a change recreates it
create_call() { grep -E "^create " "$fixture/calls" || fail "no sbx create call"; }
record_template() { write_record id-1 "$1"; }   # an owned sandbox that was created from this template

reset; echo "" >"$fixture/sandboxes"
status=0; launch ORCA_SBX_TEMPLATE=orcasbx-node:codex || status=$?
[[ $status == 7 ]] || fail "creating from a template failed"
create_call | grep -Fq -- "--template orcasbx-node:codex --pull missing codex $ws" || fail "the template is not in sbx create: $(create_call)"
[[ $(record_template_of) == orcasbx-node:codex ]] || fail "the template of the new sandbox was not recorded"
reset; echo "" >"$fixture/sandboxes"
status=0; launch || status=$?
create_call | grep -Fq -- '--template' && fail "a template was passed without any configured"
[[ $(record_template_of) == default ]] || fail "a default sandbox was not recorded with the explicit default-image value"
echo 'Template: passed to sbx create and recorded; none configured means sbx default'

# Precedence: the agent's variable, the general one, the agent's file, the general file.
reset; echo "" >"$fixture/sandboxes"
mkdir -p "$fixture/userhome/.config/orca-sbx"
echo from-general-file >"$fixture/userhome/.config/orca-sbx/template"
status=0; launch || status=$?
create_call | grep -Fq -- '--template from-general-file ' || fail "the general config file was not used"
reset; echo "" >"$fixture/sandboxes"
mkdir -p "$fixture/userhome/.config/orca-sbx"
echo from-general-file >"$fixture/userhome/.config/orca-sbx/template"
echo from-agent-file >"$fixture/userhome/.config/orca-sbx/template-codex"
echo from-claude-file >"$fixture/userhome/.config/orca-sbx/template-claude"
status=0; launch || status=$?
create_call | grep -Fq -- '--template from-agent-file ' || fail "the file of the agent did not win over the general one"
reset; echo "" >"$fixture/sandboxes"
mkdir -p "$fixture/userhome/.config/orca-sbx"
echo from-agent-file >"$fixture/userhome/.config/orca-sbx/template-codex"
status=0; launch ORCA_SBX_TEMPLATE=from-general-var || status=$?
create_call | grep -Fq -- '--template from-general-var ' || fail "the variable did not win over the file"
reset; echo "" >"$fixture/sandboxes"
status=0; launch ORCA_SBX_TEMPLATE=from-general-var ORCA_SBX_TEMPLATE_CODEX=from-agent-var ORCA_SBX_TEMPLATE_CLAUDE=from-claude-var || status=$?
create_call | grep -Fq -- '--template from-agent-var ' || fail "the variable of the agent did not win"
echo 'Template: agent variable, general variable, agent file, general file, in that order'

# Accepted references.
for template in orcasbx-node:codex ghcr.io/alice/img:1.2.3 alice/img@sha256:0123abcd a_b.c-d/e:f; do
  reset; echo "" >"$fixture/sandboxes"
  status=0; launch ORCA_SBX_TEMPLATE="$template" || status=$?
  [[ $status == 7 ]] || fail "template '$template' was refused: $(cat "$fixture/err")"
done
# shellcheck disable=SC2016  # the shell syntax in these values must stay literal
# Rejected: flags, spaces, line breaks, shell syntax and anything else outside the pattern. None of
# them reaches sbx, and nothing is created or removed.
for template in -oops --template=x -t 'a b' ' a' 'a ' $'a\nb' $'a\n--flag' $'a\rb' 'a;b' 'a$(x)' 'a`x`' 'a|b' 'a&b' "a'b" 'a"b' 'a*' 'a\b' '../x' '/abs' ':x' "$(printf 'a%.0s' $(seq 256))"; do
  reset; own_sandbox
  expect_abort "template '${template//$'\n'/\\n}'" 'not a valid image reference' ORCA_SBX_TEMPLATE="$template"
  [[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "an invalid template reached sbx: $(cat "$fixture/calls")"
done
reset; mkdir -p "$fixture/userhome/.config/orca-sbx"; printf -- '--flag\n' >"$fixture/userhome/.config/orca-sbx/template-codex"
expect_abort 'template from a file starting with -' 'not a valid image reference'
grep -Fq template-codex "$fixture/err" || fail "the message does not say which file is wrong"
reset; own_sandbox; mkdir -p "$fixture/userhome/.config/orca-sbx"; printf 'ok\n--flag\n' >"$fixture/userhome/.config/orca-sbx/template-codex"
echo "" >"$fixture/sandboxes"
status=0; launch || status=$?
create_call | grep -Fq -- '--template ok ' || fail "only the first line of the file must count"
create_call | grep -Fq -- '--flag' && fail "a second line of the file reached sbx"
echo 'Template: valid references accepted; flags, spaces, line breaks and shell syntax refused'

# A changed template recreates the sandbox, with the guarantees of a moved plugin folder.
reset; own_sandbox; record_template old-image:1
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status == 7 ]] || fail "template change: launch failed: $(cat "$fixture/err")"
calls_have "rm --force $sandbox"
create_call | grep -Fq -- '--template new-image:2 ' || fail "template change: not recreated from the new template"
grep -Fq "template 'old-image:1', not 'new-image:2'" "$fixture/err" || fail "template change: no notice naming both templates"
[[ $(record_template_of) == new-image:2 ]] || fail "template change: new template not recorded"
[[ $(record_id) == id-1 ]] || fail "template change: ownership not recorded again"

reset; own_sandbox; record_template same-image:1
status=0; launch ORCA_SBX_TEMPLATE=same-image:1 || status=$?
[[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "the same template recreated the sandbox"

reset; own_sandbox   # created before templates existed: the default image
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
calls_have "rm --force $sandbox"
create_call | grep -Fq -- '--template new-image:2 ' || fail "default to template: not recreated"

reset; own_sandbox; record_template old-image:1   # the template was removed from the configuration
status=0; launch || status=$?
calls_have "rm --force $sandbox"
create_call | grep -Fq -- '--template' && fail "back to the default: a template was passed"
[[ $(record_template_of) == default ]] || fail "back to the default: the record does not say so"

reset; own_sandbox; record_template old-image:1
mkdir -p "$fixture/runtime/orca-sbx/$sandbox.agents"
sleep 30 & neighbour=$!
: >"$fixture/runtime/orca-sbx/$sandbox.agents/$neighbour"
expect_abort 'template changed with live agents' 'has agents running' ORCA_SBX_TEMPLATE=new-image:2
kill "$neighbour"; wait "$neighbour" 2>/dev/null || true
[[ ! -e $fixture/calls ]] || ! grep -Fq 'rm --force' "$fixture/calls" || fail "a sandbox with live agents was removed for a template change"

# Same name and no ownership record, and it does not mount this plugin either: someone else's.
reset "$fixture/old-plugin-folder"
expect_abort 'template changed on a sandbox orca-sbx did not create' 'no valid record of creating it' ORCA_SBX_TEMPLATE=new-image:2
[[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "a sandbox orca-sbx did not create was removed for a template change"
echo 'Template change: recreated (no live agents, lock, ownership), kept otherwise'

# Mounting this plugin folder is not proof that orca-sbx created the sandbox: with no valid record
# it is neither deleted nor recreated nor adopted; it is used, and the way out is explained.
no_deletion() { [[ ! -e $fixture/calls ]] || ! grep -Eq '^(rm|create) ' "$fixture/calls" || fail "$1: $(cat "$fixture/calls")"; }
reset
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status == 7 ]] || fail "unowned sandbox with the same mount: the launch did not go on: $(cat "$fixture/err")"
no_deletion "an unowned sandbox with this plugin's mount was deleted or recreated"
grep -Fq 'no valid orca-sbx record' "$fixture/err" || fail "no warning that the template cannot be applied"
grep -Fq "sbx rm $sandbox" "$fixture/err" || fail "the warning does not give the manual step"
grep -Fq "orca-sbx-adopt $sandbox new-image:2" "$fixture/err" || fail "the warning does not name the migration command"
[[ ! -e $owned_dir/$sandbox ]] || fail "using an unowned sandbox wrote records for it"
reset
status=0; launch || status=$?
[[ $status == 7 ]] || fail "unowned sandbox, no template: the launch did not go on"
! grep -Fq warning "$fixture/err" || fail "a warning for an unowned sandbox when no template is configured"

# Whatever is at the record path and is not a complete record in format 1 is not proof: the
# sandbox is used and kept, even with a template configured that "differs" from nothing known.
legacy_case() { # description, then a command that leaves the damaged state in $owned_dir
  local description=$1; shift
  reset; mkdir -p "$owned_dir"; "$@"
  status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
  [[ $status == 7 ]] || fail "$description: the launch did not go on (status $status)"
  no_deletion "$description: the sandbox was deleted or recreated"
  grep -Fq 'no valid orca-sbx record' "$fixture/err" || fail "$description: no warning"
  # The same with a stale plugin mount: refused, not recreated.
  reset "$fixture/old-plugin-folder"; mkdir -p "$owned_dir"; "$@"
  status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
  [[ $status != 0 && $status != 7 ]] || fail "$description: a stale mount with a damaged record did not stop the launch"
  no_deletion "$description (stale mount): the sandbox was deleted"
  # And the removal of its workspace keeps it.
  reset; mkdir -p "$owned_dir"; "$@"
  status=0; remove_sandbox "$sandbox" || status=$?
  [[ $status == 3 ]] || fail "$description: the removal did not refuse (status $status)"
  ! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "$description: the removal deleted the sandbox"
}
legacy_case 'a bare id from an earlier version' bash -c "echo id-1 >'$owned_dir/$sandbox'; echo old-image:1 >'$owned_dir/$sandbox.template'"
legacy_case 'an empty record' bash -c ": >'$owned_dir/$sandbox'"
legacy_case 'a truncated record' bash -c "printf 'orca-sbx-record 1\nid id-1\ntemplate new-ima' >'$owned_dir/$sandbox'"
legacy_case 'a record with an invalid template' bash -c "printf 'orca-sbx-record 1\nid id-1\ntemplate --flag\n' >'$owned_dir/$sandbox'"
legacy_case 'a record in an unknown format' bash -c "printf 'orca-sbx-record 2\nid id-1\ndefault-image\n' >'$owned_dir/$sandbox'"
legacy_case 'a record with trailing lines' bash -c "printf 'orca-sbx-record 1\nid id-1\ndefault-image\nextra\n' >'$owned_dir/$sandbox'"
legacy_case 'a directory in place of the record' mkdir "$owned_dir/$sandbox"
legacy_case 'a dangling link in place of the record' ln -s /nonexistent/target "$owned_dir/$sandbox"
legacy_case 'a link to a valid record' bash -c "printf 'orca-sbx-record 1\nid id-1\ndefault-image\n' >'$owned_dir/real-record'; ln -s real-record '$owned_dir/$sandbox'"
echo 'Template: a sandbox without a valid record in format 1 (earlier version, damaged, odd file type) is used and never deleted, recreated or removed with its workspace'

# A valid record whose template is the configured one keeps the sandbox.
reset; own_sandbox id-1 same-image:1
status=0; launch ORCA_SBX_TEMPLATE=same-image:1 || status=$?
no_deletion "an owned sandbox with the configured template was recreated"

# A launch that stopped between `sbx create` and the end of the records leaves a pending marker:
# whatever the configuration says, the sandbox is not deleted or recreated, and the message says
# what to do. Anything at the marker path counts, a dangling link included.
pending_case() { # description, then the command that leaves the marker behind
  local description=$1; shift
  reset; own_sandbox id-1 old-image:1; "$@"
  expect_abort "pending: $description" 'did not finish' ORCA_SBX_TEMPLATE=new-image:2
  grep -Fq "sbx rm $sandbox" "$fixture/err" || fail "pending: no manual step in the message"
  grep -Fq "orca-sbx-adopt $sandbox new-image:2" "$fixture/err" || fail "pending: the message does not offer to complete the record"
  no_deletion "pending ($description): the sandbox was deleted or recreated"
  # The removal of its workspace keeps it too.
  status=0; remove_sandbox "$sandbox" || status=$?
  [[ $status == 3 ]] || fail "pending ($description): the removal did not refuse (status $status)"
  ! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "pending ($description): the removal deleted the sandbox"
  [[ -e $owned_dir/$sandbox.creating || -L $owned_dir/$sandbox.creating ]] || fail "pending ($description): the marker was removed"
}
pending_case 'an empty marker' bash -c ": >'$owned_dir/$sandbox.creating'"
pending_case 'a marker with the template' bash -c "echo old-image:1 >'$owned_dir/$sandbox.creating'"
pending_case 'a dangling link' ln -s /nonexistent/target "$owned_dir/$sandbox.creating"
pending_case 'a directory' mkdir "$owned_dir/$sandbox.creating"
# Without the sandbox, a pending marker is only the trace of a creation that never happened; the
# removal of a workspace whose sandbox is gone cleans it up, and a launch creates over it.
reset; echo "" >"$fixture/sandboxes"; mkdir -p "$owned_dir"; : >"$owned_dir/$sandbox.creating"
status=0; remove_sandbox "$sandbox" || status=$?
[[ $status == 0 && ! -e $owned_dir/$sandbox.creating ]] || fail "the removal of a gone sandbox did not clean its marker (status $status)"
reset; echo "" >"$fixture/sandboxes"; mkdir -p "$owned_dir"; : >"$owned_dir/$sandbox.creating"
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status == 7 ]] || fail "a marker without a sandbox blocked the creation"
[[ ! -e $owned_dir/$sandbox.creating ]] || fail "the pending marker stayed after a complete creation"
[[ $(record_template_of) == new-image:2 && $(record_id) == id-1 ]] || fail "records missing after a complete creation"
[[ $(head -1 "$owned_dir/$sandbox") == 'orca-sbx-record 1' ]] || fail "the record has no format header"

# The marker is on disk, with the template, while sbx create runs.
reset; echo "" >"$fixture/sandboxes"
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 <"$fixture/ls.json" || status=$?
[[ $(cat "$fixture/pending-at-create") == new-image:2 ]] || fail "no pending marker with the template when sbx create ran"
# The launch's own input is a file here, not /dev/null: sbx create must not be given it.
[[ $(cat "$fixture/create-stdin") == /dev/null ]] || fail "sbx create was given the launch's input: $(cat "$fixture/create-stdin")"
echo 'Template: a pending record blocks deletion, recreation and removal until it is completed or cleared'

# A record that cannot be written after `sbx create` (an obstacle where it is published) fails the
# launch and leaves the marker; the next launch does not delete, and completing the record with
# the migration command, which checks the sandbox, ends the stop.
reset; echo "" >"$fixture/sandboxes"; touch "$fixture/obstacle-after-create"
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status != 0 && $status != 7 ]] || fail "an unwritable record after creating did not fail the launch (status $status)"
grep -Fq 'could not record' "$fixture/err" || fail "no error for the record that could not be written"
grep -Fq 'orca-sbx-adopt' "$fixture/err" || fail "the error does not name the way to complete the record"
rm -r "$owned_dir/$sandbox.new"; rm -f "$fixture/obstacle-after-create" "$fixture/calls"
echo "$sandbox" >"$fixture/sandboxes"   # the sandbox now exists
[[ -e $owned_dir/$sandbox.creating && ! -e $owned_dir/$sandbox ]] || fail "unexpected state after the failed record"
expect_abort 'next launch after an interrupted creation' 'did not finish' ORCA_SBX_TEMPLATE=new-image:2
no_deletion "the sandbox of an interrupted creation was deleted"
adopt() { env -i FIXTURE="$fixture" HOME="$fixture/userhome" XDG_RUNTIME_DIR="$fixture/runtime" TMPDIR="$fixture/tmp" PATH="$fixture/bin:/usr/bin" bash "$sandbox_dir/orca-sbx-adopt" "$@" >"$fixture/out" 2>"$fixture/err"; }
! adopt "$sandbox" 'a b' || fail "adopt accepted an invalid template"
adopt "$sandbox" new-image:2 || fail "adopt failed: $(cat "$fixture/err")"
[[ ! -e $owned_dir/$sandbox.creating && $(record_template_of) == new-image:2 && $(record_id) == id-1 ]] || fail "adopt did not complete the record"
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status == 7 ]] || fail "the launch after adopt failed: $(cat "$fixture/err")"
no_deletion "an adopted sandbox with its own template was recreated"
# adopt keeps the data of a sandbox that has no valid record, and checks what it adopts.
reset; mkdir -p "$owned_dir"; echo id-1 >"$owned_dir/$sandbox"
adopt "$sandbox" default || fail "adopt of a legacy sandbox failed: $(cat "$fixture/err")"
[[ $(record_template_of) == default ]] || fail "adopt did not record the default image"
no_deletion "adopt deleted something"
reset "$fixture/old-plugin-folder"; ! adopt "$sandbox" default || fail "adopt accepted a sandbox that mounts another plugin folder"
[[ ! -e $owned_dir/$sandbox ]] || fail "adopt wrote a record for a refused sandbox"
reset; echo "" >"$fixture/sandboxes"; ! adopt "$sandbox" default || fail "adopt accepted a sandbox that does not exist"
reset; ! adopt someone-elses default || fail "adopt accepted a foreign name"
echo 'Template: an unwritable record fails the launch and leaves the marker; orca-sbx-adopt completes it after checking the sandbox'

# An obstacle where the marker is published stops a creation before anything is created.
reset; echo "" >"$fixture/sandboxes"; mkdir -p "$owned_dir/$sandbox.creating.new"
status=0; launch ORCA_SBX_TEMPLATE=new-image:2 || status=$?
[[ $status != 0 && $status != 7 ]] || fail "an unwritable marker did not fail the launch (status $status)"
grep -Fq 'cannot write the records' "$fixture/err" || fail "no error for the marker that could not be written"
! grep -Eq '^create ' "$fixture/calls" 2>/dev/null || fail "a sandbox was created although its records cannot be written"

# Recreating: the metadata is prepared before the first step that cannot be undone. Here the new
# marker cannot be written, so the outdated sandbox must still be there, with its record.
reset "$fixture/old-plugin-folder"; own_sandbox id-1 old-image:1; mkdir "$owned_dir/$sandbox.creating.new"
expect_abort 'recreation with metadata that cannot be written' 'not removing it'
no_deletion "the sandbox was deleted although the new records could not be prepared"
[[ $(record_id) == id-1 ]] || fail "the record of the kept sandbox changed"
reset; own_sandbox id-1 old-image:1; mkdir "$owned_dir/$sandbox.creating.new"
expect_abort 'template change with metadata that cannot be written' 'not removing it' ORCA_SBX_TEMPLATE=new-image:2
no_deletion "the sandbox was deleted for a template change although the records cannot be prepared"
# And a failing `sbx rm` leaves the sandbox usable: the marker written for the recreation goes away.
reset "$fixture/old-plugin-folder"; own_sandbox id-1 old-image:1; touch "$fixture/fail-sbx-rm"
status=0; launch || status=$?
[[ $status != 0 && $status != 7 ]] || fail "a failing sbx rm did not stop the launch"
[[ ! -e $owned_dir/$sandbox.creating && $(record_id) == id-1 ]] || fail "a sandbox that could not be removed was left with a marker or without its record"
echo 'Recreation: the records are prepared before anything is deleted; a failed removal changes nothing'

# The id is read again right before the removal: a sandbox replaced under the same name between
# the checks and `sbx rm` is kept. The fixture changes its id after the Nth listing.
reset "$fixture/old-plugin-folder"; own_sandbox id-1 old-image:1; echo 3 >"$fixture/swap-id-after-reads"; echo 0 >"$fixture/id-reads"
status=0; launch || status=$?
[[ $status != 0 && $status != 7 ]] || fail "a replaced sandbox did not stop the recreation (status $status)"
no_deletion "a sandbox replaced under the same name was deleted"
reset; own_sandbox id-1 old-image:1; echo 2 >"$fixture/swap-id-after-reads"; echo 0 >"$fixture/id-reads"
status=0; remove_sandbox "$sandbox" || status=$?
[[ $status == 3 ]] || fail "the removal of a replaced sandbox did not refuse (status $status)"
! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "a sandbox replaced under the same name was removed"
# An expected id from the caller must match.
reset; own_sandbox id-1
status=0; REMOVE_EXPECT=id-of-the-previous-generation remove_sandbox "$sandbox" || status=$?
[[ $status == 3 ]] || fail "removal with another expected id did not refuse (status $status)"
grep -Fq 'its id changed' "$fixture/err" || fail "no explanation for the id mismatch"
! grep -Fq 'rm --force' "$fixture/calls" 2>/dev/null || fail "a sandbox of another generation was removed"
reset; own_sandbox id-1
REMOVE_EXPECT=id-1 remove_sandbox "$sandbox" || fail "removal with the right expected id failed: $(cat "$fixture/err")"
calls_have "rm --force $sandbox"
echo 'Identity: the id is read again right before every deletion; a replaced sandbox or another generation is kept'

# Removing the sandbox removes its template record too.
reset; own_sandbox; record_template old-image:1
remove_sandbox "$sandbox" || fail "removal failed: $(cat "$fixture/err")"
[[ ! -e $owned_dir/$sandbox ]] || fail "the record survived the removal"

# --- GitHub over HTTPS: the launcher decides, the entry script writes the git configuration
reset
status=0; launch || status=$?
grep -Fxq 'ORCA_SBX_GITHUB_HTTPS=1' "$fixture/env-seen" || fail "the rewrite is not on by default"
reset
status=0; launch ORCA_SBX_GITHUB_HTTPS=0 || status=$?
grep -Fxq 'ORCA_SBX_GITHUB_HTTPS=0' "$fixture/env-seen" || fail "the variable did not turn the rewrite off"
reset; mkdir -p "$fixture/userhome/.config/orca-sbx"; echo 0 >"$fixture/userhome/.config/orca-sbx/github-https"
status=0; launch || status=$?
grep -Fxq 'ORCA_SBX_GITHUB_HTTPS=0' "$fixture/env-seen" || fail "the file did not turn the rewrite off"
reset
expect_abort 'invalid GitHub rewrite setting' 'must be 0 or 1' ORCA_SBX_GITHUB_HTTPS=maybe

git_env() { # prints "name=value" for what git would read, with the given extra environment
  local name=$1; shift
  env -i PATH=/usr/bin:/bin HOME="$fixture/userhome" "$@" bash "$sandbox_dir/bin/orca-sbx-entry" git config --get-all "$name"
}

# Without anything defined: two entries, in a git that really reads them.
[[ $(git_env url.https://github.com/.insteadOf ORCA_SBX_GITHUB_HTTPS=1 | tr '\n' ' ') == 'git@github.com: ssh://git@github.com/ ' ]] ||
  fail "the SSH to HTTPS rewrite is not visible to git"
# The sandbox's own entries (it brings GIT_CONFIG_COUNT=1 with KEY_0/VALUE_0) are kept; ours follow.
preexisting=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=sandbox.kept GIT_CONFIG_VALUE_0=yes)
[[ $(git_env sandbox.kept "${preexisting[@]}" ORCA_SBX_GITHUB_HTTPS=1) == yes ]] || fail "an entry the sandbox defined was overwritten"
[[ $(git_env url.https://github.com/.insteadOf "${preexisting[@]}" ORCA_SBX_GITHUB_HTTPS=1 | tr '\n' ' ') == 'git@github.com: ssh://git@github.com/ ' ]] ||
  fail "the rewrite was lost next to an existing entry"
counts=$(env -i PATH=/usr/bin:/bin "${preexisting[@]}" ORCA_SBX_GITHUB_HTTPS=1 bash "$sandbox_dir/bin/orca-sbx-entry" printenv GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_KEY_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_1 GIT_CONFIG_VALUE_2 | tr '\n' ' ')
[[ $counts == '3 sandbox.kept url.https://github.com/.insteadOf url.https://github.com/.insteadOf git@github.com: ssh://git@github.com/ ' ]] ||
  fail "unexpected GIT_CONFIG_* after the entry script: $counts"
# A count with a leading zero is a decimal number, not an invalid octal one.
[[ $(env -i PATH=/usr/bin:/bin GIT_CONFIG_COUNT=08 ORCA_SBX_GITHUB_HTTPS=1 bash "$sandbox_dir/bin/orca-sbx-entry" printenv GIT_CONFIG_COUNT) == 10 ]] || fail "GIT_CONFIG_COUNT=08 was mishandled"
# Off: nothing is added, and nothing is touched.
off=$(env -i PATH=/usr/bin:/bin "${preexisting[@]}" ORCA_SBX_GITHUB_HTTPS=0 bash "$sandbox_dir/bin/orca-sbx-entry" printenv GIT_CONFIG_COUNT GIT_CONFIG_KEY_1 || true)
[[ $off == 1 ]] || fail "the rewrite was added although it is off: $off"
# The marker stays out of the agent's environment.
! env -i PATH=/usr/bin:/bin ORCA_SBX_GITHUB_HTTPS=1 bash "$sandbox_dir/bin/orca-sbx-entry" printenv ORCA_SBX_GITHUB_HTTPS >/dev/null || fail "ORCA_SBX_GITHUB_HTTPS reached the agent"
# The repository's own configuration is not written to.
git init -q "$fixture/gitrepo"
(cd "$fixture/gitrepo" && env -i PATH=/usr/bin:/bin HOME="$fixture/userhome" ORCA_SBX_GITHUB_HTTPS=1 bash "$sandbox_dir/bin/orca-sbx-entry" git remote add origin git@github.com:alice/my-project.git)
[[ $(cat "$fixture/gitrepo/.git/config") != *insteadOf* ]] || fail "the rewrite was written to .git/config"
[[ $(cd "$fixture/gitrepo" && env -i PATH=/usr/bin:/bin HOME="$fixture/userhome" ORCA_SBX_GITHUB_HTTPS=1 bash "$sandbox_dir/bin/orca-sbx-entry" git ls-remote --get-url origin) == https://github.com/alice/my-project.git ]] ||
  fail "git does not resolve the SSH remote to HTTPS"
echo 'GitHub: SSH remotes resolve to HTTPS through GIT_CONFIG_*, existing entries stay, off switch works, .git/config untouched'


# --- Bypass mode: the launcher decides, the entry script (inside the sandbox only) acts
reset
status=0; launch || status=$?
grep -Fxq 'ORCA_SBX_BYPASS=1' "$fixture/env-seen" || fail "bypass is not on by default"
reset
status=0; launch ORCA_SBX_BYPASS=0 || status=$?
grep -Fxq 'ORCA_SBX_BYPASS=0' "$fixture/env-seen" || fail "the variable did not turn bypass off"
reset; mkdir -p "$fixture/userhome/.config/orca-sbx"; echo 0 >"$fixture/userhome/.config/orca-sbx/bypass"
status=0; launch || status=$?
grep -Fxq 'ORCA_SBX_BYPASS=0' "$fixture/env-seen" || fail "the file did not turn bypass off"
status=0; launch ORCA_SBX_BYPASS=1 || status=$?
grep -Fxq 'ORCA_SBX_BYPASS=1' "$fixture/env-seen" || fail "the variable did not win over the file"
reset
expect_abort 'invalid bypass setting' 'must be 0 or 1' ORCA_SBX_BYPASS=maybe
# The host side never adds a bypass flag: the command sbx runs is the entry script plus Orca's own arguments.
reset
status=0; launch || status=$?
[[ $(tail -n 2 "$fixture/exec-args" | tr '\n' ' ') == 'codex --flag ' ]] || fail "the launcher changed the agent command: $(tail -n 2 "$fixture/exec-args" | tr '\n' ' ')"
! grep -q dangerously "$fixture/exec-args" || fail "a bypass flag reached the sbx command line on the host"
# Orca puts its options (--plugin-dir for Claude's agent view) between the shim and the agent's name.
args_after_entry() { sed -n '/orca-sbx-entry$/,$p' "$fixture/exec-args" | tail -n +2 | tr '\n' ' '; }
for variant in '--plugin-dir /x/view codex --flag|codex --plugin-dir /x/view --flag ' \
               '--plugin-dir /x/view /usr/bin/codex --flag|codex --plugin-dir /x/view --flag ' \
               '--plugin-dir /x/view --flag|--plugin-dir /x/view --flag ' \
               'codex --model codex|codex --model codex '; do
  reset
  read -r -a agent_command <<<"${variant%%|*}"
  status=0; launch || status=$?
  [[ $(args_after_entry) == "${variant#*|}" ]] || fail "options of Orca before the agent: expected '${variant#*|}', got '$(args_after_entry)'"
done
agent_command=(codex --flag)
# Only the entry script, which runs inside the microVM, knows the flags.
[[ $(grep -rl -e dangerously-skip-permissions -e dangerously-bypass-approvals "$sandbox_dir" "$sandbox_dir/../src" "$sandbox_dir/../templates" --exclude='*.test.ts' | tr '\n' ' ') == "$sandbox_dir/bin/orca-sbx-entry " ]] ||
  fail "a bypass flag is mentioned outside the entry script"

mkdir -p "$fixture/agents" "$fixture/userhome/.codex"
for agent in claude codex; do
  cat >"$fixture/agents/$agent" <<'STUB'
#!/bin/bash
printf '%s|%s' "${MARK:-}" "${ORCA_SBX_BYPASS-unset}"
printf '[%s]' "$@"
STUB
  chmod +x "$fixture/agents/$agent"
done
entry() { # [ORCA_SBX_*=value ...] [MARK=value ...] agent [arguments]: the first group is the sandbox's environment
  local environment=()
  while [[ ${1:-} == ORCA_SBX_* ]]; do environment+=("$1"); shift; done
  env -i PATH="$fixture/agents:/usr/bin:/bin" HOME="$fixture/userhome" CODEX_HOME="$fixture/userhome/.codex" "${environment[@]}" \
    bash "$sandbox_dir/bin/orca-sbx-entry" "$@" 2>&1
}
expect_entry() { # description expected command-with-environment...
  local description=$1 expected=$2 got; shift 2
  got=$(entry "$@") || fail "$description: the entry script failed: $got"
  [[ $got == "$expected" ]] || fail "$description: expected $expected, got $got"
}
B=--dangerously-bypass-approvals-and-sandbox
C=--dangerously-skip-permissions
T=--dangerously-bypass-hook-trust

# Claude: the flag is added once, in front of Orca's arguments; the marker stays out of the agent.
expect_entry 'claude, default' "|unset[$C][--resume][a b]" claude --resume 'a b'
expect_entry 'claude, on' "|unset[$C]" ORCA_SBX_BYPASS=1 claude
expect_entry 'claude, flag already there' "|unset[--resume][$C]" claude --resume "$C"
expect_entry 'claude, a leading assignment' "x|unset[$C][-p][hi]" MARK=x claude -p hi
expect_entry 'claude, off' "|unset[--resume]" ORCA_SBX_BYPASS=0 claude --resume
# Codex: one bypass flag, and Orca's own approval and sandbox options go, in every spelling.
expect_entry 'codex, default' "|unset[$B][--flag]" codex --flag
expect_entry 'codex, -a x -s x' "|unset[$B][prompt]" codex -a never -s workspace-write prompt
expect_entry 'codex, -ax -sx' "|unset[$B][prompt]" codex -anever -sdanger-full-access prompt
expect_entry 'codex, long forms' "|unset[$B][--model][m][prompt]" codex --ask-for-approval never --sandbox read-only --model m prompt
expect_entry 'codex, long forms with =' "|unset[$B][prompt]" codex --ask-for-approval=on-request --sandbox=read-only prompt
expect_entry 'codex, between other options' "|unset[$B][-m][m][--flag][prompt]" codex -m m -a never --flag -s read-only prompt
expect_entry 'codex, --full-auto and --yolo go' "|unset[$B][prompt]" codex --full-auto --yolo prompt
expect_entry 'codex, flag already there' "|unset[$B][prompt]" codex "$B" prompt
expect_entry 'codex, flag given twice' "|unset[$B]" codex "$B" "$B"
expect_entry 'codex, nothing after -- is an option' "|unset[$B][--][-a][x][-s]" codex -- -a x -s
expect_entry 'codex, a prompt that starts like an option stays' "|unset[$B][-s fix the build]" codex '-s fix the build'
expect_entry 'codex, an option without its value at the end' "|unset[$B]" codex --sandbox
expect_entry 'codex, a leading assignment' "x|unset[$B][prompt]" MARK=x codex -a never prompt
expect_entry 'codex, off keeps every option' "|unset[-a][never][-s][read-only]" ORCA_SBX_BYPASS=0 codex -a never -s read-only
# The hook trust flag is independent of bypass.
expect_entry 'codex, hooks and bypass' "|unset[$B][$T][prompt]" ORCA_SBX_CODEX_HOOKS='{}' codex -a never prompt
expect_entry 'codex, hooks without bypass' "|unset[$T][-a][never]" ORCA_SBX_CODEX_HOOKS='{}' ORCA_SBX_BYPASS=0 codex -a never
[[ $(<"$fixture/userhome/.codex/hooks.json") == '{}' ]] || fail "the hooks were not written"
# Not an agent: untouched.
[[ $(env -i PATH=/usr/bin:/bin bash "$sandbox_dir/bin/orca-sbx-entry" printf '[%s]' -a never) == '[-a][never]' ]] || fail "a command that is not an agent was changed"
echo 'Bypass: on by default, off by variable or file, bad value aborts; flags added once, conflicting options removed, host command untouched'
echo 'Launch: all checks passed'
