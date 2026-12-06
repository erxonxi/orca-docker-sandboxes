#!/usr/bin/env bash
set -euo pipefail

sandbox_dir=$(cd "$(dirname "$0")/../sandbox" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/shims.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/kit"

# Stand in for the broker and sbx. Run the real sandbox entry with only the kit on PATH.
cat >"$fixture/bin/python3" <<'STUB'
#!/bin/bash
[[ $1 == */orca-broker.py ]] || exec /usr/bin/python3 "$@"
echo 12345
exec /usr/bin/sleep 30
STUB
cat >"$fixture/bin/sbx" <<'STUB'
#!/bin/bash
set -eu
case "$1" in
  ls)
    # Not listed yet, so `create` runs; the roots the broker serves come from the JSON listing.
    # Listed with the plugin mount it was created with once `create` has run.
    if [[ $2 == --json ]]; then
      if [[ -e $FIXTURE/create ]]; then echo "[{\"name\":\"$SBX_WORKSPACE_SANDBOX\",\"id\":\"id-1\",\"mounts\":[\"$FIXTURE\",\"$SANDBOX_DIR:/opt/orca-sbx:ro\"]}]"; else echo '[]'; fi
    fi
    ;;
  create) printf '%s\n' "$@" >"$FIXTURE/create" ;;
  policy) [[ $2 != ls ]] || echo '{"rules":[]}' ;;
  exec)
    cat "/proc/$PPID/comm" >"$FIXTURE/comm"
    while [[ $1 != /opt/orca-sbx/bin/orca-sbx-entry ]]; do shift; done
    shift
    PATH="$FIXTURE/kit:/usr/bin" exec "$SANDBOX_DIR/bin/orca-sbx-entry" "$@"
    ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$fixture"/bin/{sbx,python3}

for agent in codex claude; do
  cat >"$fixture/kit/$agent" <<'STUB'
#!/bin/bash
printf '%s\0' "${0##*/}" "$SETTING" "$@" >"$FIXTURE/received"
exit 19
STUB
  chmod +x "$fixture/kit/$agent"
  status=0
  # shellcheck disable=SC2016  # the literal $(...) must reach the agent unexpanded
  env -i HOME="$HOME" CODEX_HOME="$fixture" TMPDIR="$fixture" XDG_RUNTIME_DIR="$fixture" XDG_STATE_HOME="$fixture/state" \
    FIXTURE="$fixture" SANDBOX_DIR="$sandbox_dir" PATH="$fixture/bin:/usr/bin" \
    SBX_WORKSPACE_SANDBOX="orcasbx-test-$agent" "$sandbox_dir/shims/$agent" \
    'SETTING=a b' "/host path/bin/$agent" --prompt "" $'two lines\n*' '$(literal)' || status=$?
  [[ $status == 19 && $(cat "$fixture/comm") == "$agent" ]]
  grep -Fxq "orcasbx-test-$agent" "$fixture/create"
  grep -Fxq "$agent" "$fixture/create"
  # The entry script, inside the sandbox, adds the agent's bypass flag in front of the arguments.
  flag=--dangerously-skip-permissions
  [[ $agent != codex ]] || flag=--dangerously-bypass-approvals-and-sandbox
  # shellcheck disable=SC2016
  printf '%s\0' "$agent" 'a b' "$flag" --prompt "" $'two lines\n*' '$(literal)' | cmp - "$fixture/received"
  echo "$agent: comm=$agent, right kit and arguments, exit status $status"
done
