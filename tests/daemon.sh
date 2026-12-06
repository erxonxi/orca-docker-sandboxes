#!/usr/bin/env bash
set -euo pipefail

ensure=$(cd "$(dirname "$0")/../sandbox" && pwd)/orca-sbx-ensure
fixture=$(mktemp -d "${TMPDIR:-/tmp}/daemon.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
SANDBOX_DIR=$(dirname "$ensure")
export FIXTURE="$fixture" SANDBOX_DIR XDG_RUNTIME_DIR="$fixture/runtime" XDG_STATE_HOME="$fixture/state" PATH="$fixture/bin:/usr/bin"
mkdir -p "$fixture/bin" "$fixture/sandboxes"

cat >"$fixture/bin/sbx" <<'STUB'
#!/bin/bash
set -eu
case "$*" in
  'daemon status')
    # `sbx daemon status` never starts the daemon; `sbx ls` would (inside the caller's terminal).
    if [[ ! -e $FIXTURE/start ]]; then
      echo '  Status:  ○ stopped'
    else
      echo '  Status:  ● running'
    fi
    ;;
  'ls -q')
    # Before the daemon runs, any sbx command starts it in the terminal: the launch must never get here.
    [[ -e $FIXTURE/start ]] || { echo "sbx ls ran while the daemon was down" >>"$FIXTURE/autostart"; exit 1; }
    [[ ! -e $FIXTURE/fail ]] || exit 1
    # The detached start returns before the first ls can succeed.
    mkdir "$FIXTURE/starting" 2>/dev/null && exit 1
    find "$FIXTURE/sandboxes" -mindepth 1 -printf '%f\n'
    ;;
  'ls --json')
    # The sandbox exists and mounts this plugin folder, so nothing is recreated.
    printf '[{"name":"orcasbx-test-codex","id":"id-1","mounts":["%s:/opt/orca-sbx:ro"]},{"name":"orcasbx-test-claude","id":"id-2","mounts":["%s:/opt/orca-sbx:ro"]}]\n' "$SANDBOX_DIR" "$SANDBOX_DIR"
    ;;
  'daemon start' | 'daemon start --detach')
    [[ ! -e /proc/$$/fd/8 && ! -e /proc/$$/fd/9 ]] || exit 1
    echo "start $*" >>"$FIXTURE/start"
    echo "daemon startup output"
    echo "daemon startup diagnostic" >&2
    [[ ! -e $FIXTURE/fail ]]
    ;;
  'create --no-progress --name '*)
    mkdir "$FIXTURE/sandboxes/$4"
    echo "$4" >>"$FIXTURE/created"
    ;;
  *) exit 1 ;;
esac
STUB
# A systemd user manager: the service that runs the daemon is started through systemd-run, and
# nothing may run the real one.
cat >"$fixture/bin/systemd-run" <<'STUB'
#!/bin/bash
echo "systemd-run $*" >>"$FIXTURE/systemd-run-calls"
[[ ! -e $FIXTURE/no-systemd ]] || { echo "Failed to connect to bus" >&2; exit 1; }
while [[ $# -gt 0 && $1 != */sbx ]]; do shift; done
"$@"
STUB
cat >"$fixture/bin/systemctl" <<'STUB'
#!/bin/bash
exit 3
STUB
cat >"$fixture/bin/sleep" <<'STUB'
#!/bin/bash
[[ -e $FIXTURE/fail ]] || exec /usr/bin/sleep "$@"
STUB
chmod +x "$fixture"/bin/{sbx,sleep,systemd-run,systemctl}

run() {
  KIT=$1 "$ensure" "orcasbx-test-$1" "$1"
}

pids=()
for kit in codex claude codex; do
  run "$kit" >>"$fixture/out" 2>>"$fixture/err" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || { cat "$fixture/err" >&2; exit 1; }; done
run codex >>"$fixture/out" 2>>"$fixture/err"
[[ ! -e $fixture/autostart ]] || { cat "$fixture/autostart" >&2; exit 1; }
[[ $(cat "$fixture/start") == 'start daemon start' && ! -s $fixture/out ]]
# The daemon runs as its own systemd service, never inside the terminal that started it.
[[ $(wc -l <"$fixture/systemd-run-calls") == 1 ]]
grep -Fq -- '--user' "$fixture/systemd-run-calls"
grep -Fq -- '--unit=orca-sbx-sandboxd' "$fixture/systemd-run-calls"
if grep -Fq 'daemon startup' "$fixture/err"; then exit 1; fi
printf '%s\n' orcasbx-test-claude orcasbx-test-codex | diff - <(sort "$fixture/created")
echo 'Three workers and a retry: one daemon start, two sandboxes, empty stdout'

# Without a systemd user manager the daemon is detached instead.
rm -rf "$fixture/start" "$fixture/starting" "$fixture/systemd-run-calls"
touch "$fixture/no-systemd"
run codex >>"$fixture/out" 2>>"$fixture/err"
[[ $(cat "$fixture/start") == 'start daemon start --detach' && ! -s $fixture/out ]]
rm -f "$fixture/no-systemd"
echo 'No systemd user manager: the daemon is started detached'

touch "$fixture/fail"
if run claude >"$fixture/out" 2>"$fixture/err"; then exit 1; fi
[[ ! -s $fixture/out && $(wc -l <"$fixture/created") == 2 ]]
grep -Fq 'daemon did not answer sbx ls' "$fixture/err"
echo 'Unreachable daemon: error on stderr, no further creation'
