# shellcheck shell=bash
# shellcheck disable=SC2034  # CREATE_TIMEOUT is used by orca-sbx-ensure, which sources this file
# Shared by orca-sbx-run and orca-sbx-ensure (sourced). Needs HERE set by the caller.
# Keep this file parseable by old bash so preflight can say what is wrong.
#
# Lock protocol (one lock file per sandbox, $LOCKS/<sandbox>.lock, always taken in this order):
#   1. the sandbox lock, held by orca-sbx-run from before `orca-sbx-ensure` until the agent has
#      joined the sandbox and opened its ports, and again while it leaves;
#   2. the daemon lock, only inside the sandbox lock and only to start the daemon.
# A launcher never holds two sandbox locks at once and never waits for a sandbox lock while
# holding the daemon lock, so the order cannot invert. Checking the mounts, recreating the
# sandbox and registering the agent happen under one hold of the sandbox lock: a sandbox cannot
# be removed in the gap before an agent that already passed `ensure` registers itself.

LOCKS=${XDG_RUNTIME_DIR:-$HOME/.cache}/orca-sbx
RUNS=$LOCKS/runs
# Proof that orca-sbx created a sandbox: <sandbox name> -> the id sbx gave it. It outlives reboots.
OWNED=${XDG_STATE_HOME:-$HOME/.local/state}/orca-sbx/owned
# Administrative sbx calls (ls, policy, rm, daemon) are bounded; creating a sandbox may pull an
# image and gets longer. The agent itself (`sbx exec`) is never timed.
ADMIN_TIMEOUT=${ORCA_SBX_ADMIN_TIMEOUT:-60}
CREATE_TIMEOUT=${ORCA_SBX_CREATE_TIMEOUT:-900}
LOCK_TIMEOUT=${ORCA_SBX_LOCK_TIMEOUT:-1200}
# How long a launch waits for the lock of ANOTHER sandbox when it tidies up after a launch that
# was killed there; the sandbox's own lock takes LOCK_TIMEOUT.
FOREIGN_LOCK_TIMEOUT=${ORCA_SBX_FOREIGN_LOCK_TIMEOUT:-5}

die() {
  printf 'orca-sbx: %s\n' "$*" >&2
  exit 1
}

warn() { printf 'orca-sbx: warning: %s\n' "$*" >&2; }

# Linux-only for now (flock, /proc, ps), and bash 4.4 for mapfile and empty arrays under set -u.
preflight() {
  [[ $(uname -s) == Linux ]] || die "only Linux is supported (found $(uname -s))"
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) ||
    die "bash 4.4 or newer is required (found $BASH_VERSION)"
  require_commands "$@"
}

require_commands() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but was not found in PATH"
  done
}

# sbx_admin <args>: an administrative sbx call that cannot hang the launch.
# It never reads the terminal: `sbx policy rm` asks for confirmation unless it gets --force, and
# without it a launch in a terminal would wait for an answer nobody sees until the timeout.
sbx_admin() { timeout --kill-after=5 "$ADMIN_TIMEOUT" sbx "$@" </dev/null; }

# Starts the sbx daemon in the background. Any `sbx` command starts the daemon itself when it
# is down, inside the systemd scope of the terminal that ran it, and systemd kills that scope
# (daemon included) when the terminal closes: every agent running in any sandbox then dies with
# "failed to inspect exec". So a launch starts the daemon first, as a service of its own that no
# terminal owns. Without a systemd user manager it falls back to `sbx daemon start --detach`.
start_daemon() {
  local sbx_path
  sbx_path=$(command -v sbx)
  if command -v systemd-run >/dev/null 2>&1; then
    systemctl --user is-active --quiet orca-sbx-sandboxd 2>/dev/null && return 0
    timeout --kill-after=5 "$ADMIN_TIMEOUT" systemd-run --user --quiet --collect --unit=orca-sbx-sandboxd \
      --description='Docker Sandboxes daemon (started by orca-sbx)' "$sbx_path" daemon start </dev/null 2>&1 && return 0
  fi
  sbx_admin daemon start --detach 2>&1
}

# Whether the daemon runs. Unlike `sbx ls`, `sbx daemon status` does not start it.
daemon_running() { sbx_admin daemon status 2>/dev/null | grep -Eq 'Status:.*running'; }

# Makes sure the sbx daemon runs and answers; call it before the first other `sbx` command of a
# launch. Agent launches share one daemon per user.
ensure_daemon() (
  flock -w "$LOCK_TIMEOUT" 8 || exit 1
  daemon_running && sbx_admin ls -q >/dev/null 2>&1 && exit 0

  # The daemon must not inherit either lock from this worker.
  if ! daemon_running; then start_output=$(start_daemon 8>&- 9>&-) || true; fi
  for ((attempt=0; attempt<100; attempt++)); do
    sbx_admin ls -q >/dev/null 2>&1 && exit 0
    sleep 0.2
  done
  printf 'orca-sbx: daemon did not answer sbx ls after startup%s\n' "${start_output:+: $start_output}" >&2
  exit 1
) 8>"$LOCKS/daemon.lock"

# Agents of one sandbox leave a marker named after their pid, so the last one out can close
# the sandbox's localhost ports and a new one can tell leftovers from live neighbours.
agents_dir() { printf '%s/%s.agents' "$LOCKS" "$1"; }

# Prints the number of live agents of sandbox $1, dropping markers of dead ones.
live_agents() {
  local marker count=0
  for marker in "$(agents_dir "$1")"/*; do
    [[ -e $marker ]] || continue
    if kill -0 "${marker##*/}" 2>/dev/null; then count=$((count + 1)); else rm -f -- "$marker"; fi
  done
  printf '%s\n' "$count"
}

# --- ownership record -----------------------------------------------------------------------
# <OWNED>/<name> proves that orca-sbx created the sandbox. It is written once, after `sbx create`,
# in an explicit format; anything else at that path (a bare id from an earlier version, an empty,
# truncated or unreadable file, a directory, a link) is not proof, and the sandbox is only used:
#
#   orca-sbx-record 1
#   id <the id sbx gave the sandbox>
#   template <image reference>      or      default-image
#
# <OWNED>/<name>.creating is written before `sbx create`: while it exists (as anything at all,
# even a dangling link) the sandbox's state is unknown and nothing deletes or recreates it.
RECORD_HEADER='orca-sbx-record 1'

# pending_creation <name>: whether a creation of the sandbox did not finish.
pending_creation() { [[ -e $OWNED/$1.creating || -L $OWNED/$1.creating ]]; }

# read_record <name>: sets REC_ID and REC_TEMPLATE (empty: the default image) and succeeds only
# for a complete, valid record in format 1 that is a plain file.
read_record() {
  local file=$OWNED/$1 header='' id_line='' template_line='' extra=''
  REC_ID=''
  REC_TEMPLATE=''
  [[ -f $file && ! -L $file && -r $file ]] || return 1
  { IFS= read -r header && IFS= read -r id_line && IFS= read -r template_line && ! IFS= read -r extra && [[ -z $extra ]]; } <"$file" 2>/dev/null || return 1
  [[ $header == "$RECORD_HEADER" && $id_line =~ ^id\ ([A-Za-z0-9._-]+)$ ]] || return 1
  REC_ID=${BASH_REMATCH[1]}
  if [[ $template_line == default-image ]]; then
    REC_TEMPLATE=''
  elif [[ $template_line == 'template '* && ${#template_line} -le 265 && ${template_line#template } =~ $TEMPLATE_PATTERN ]]; then
    REC_TEMPLATE=${template_line#template }
  else
    REC_ID=''
    return 1
  fi
}

# write_record <name> <id> <template, empty for the default image>: publishes the record in one
# step and reads it back; fails if anything is in the way (even a directory at the final path).
write_record() {
  local name=$1 id=$2 template=${3:-} tmp=$OWNED/$1.new line=default-image
  [[ -z $template ]] || line="template $template"
  mkdir -p "$OWNED" || return 1
  printf '%s\nid %s\n%s\n' "$RECORD_HEADER" "$id" "$line" >"$tmp" || return 1
  mv -T -f -- "$tmp" "$OWNED/$name" || return 1
  read_record "$name" && [[ $REC_ID == "$id" && $REC_TEMPLATE == "$template" ]]
}

# forget_records <name>: removes what orca-sbx kept about a sandbox that is gone.
forget_records() { rm -f -- "$OWNED/$1" "$OWNED/$1.template" "$OWNED/$1.creating" "$OWNED/$1.new"; }

# live_id <name>: prints the id sbx gives the sandbox now; fails if it is not listed.
live_id() { sbx_admin ls --json | python3 "$HERE/orca-sbx-state.py" sandbox-id "$1"; }

# Whether orca-sbx created sandbox $1: its record (format 1) names the id the sandbox has now.
# The name prefix and the mounts prove nothing; anyone can pick them. Sets REC_TEMPLATE.
owned_by_orca_sbx() {
  local id
  id=$(live_id "$1") || return 1
  [[ -n $id ]] && read_record "$1" && [[ $REC_ID == "$id" ]]
}

# --- sandbox template ----------------------------------------------------------------------
# The image a sandbox is created from (`sbx create --template`). Where it comes from, first match:
#   $ORCA_SBX_TEMPLATE_<AGENT> (CLAUDE, CODEX), $ORCA_SBX_TEMPLATE,
#   <config>/template-<agent>, <config>/template   with <config> = ${XDG_CONFIG_HOME:-~/.config}/orca-sbx
# Nothing configured means sbx's own image for the agent. A template image must hold the agent
# (it replaces the agent's image), so the one for `claude` differs from the one for `codex`.
TEMPLATE_PATTERN='^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'

# configured_template <agent>: prints the validated template, or nothing; dies on an invalid one.
configured_template() {
  local agent=$1 dir=${XDG_CONFIG_HOME:-$HOME/.config}/orca-sbx value='' source='' name file upper
  upper=$(printf '%s' "$agent" | tr '[:lower:]' '[:upper:]')
  for name in "ORCA_SBX_TEMPLATE_$upper" ORCA_SBX_TEMPLATE; do
    [[ $name =~ ^[A-Z0-9_]+$ ]] || continue
    if [[ -n ${!name:-} ]]; then value=${!name}; source=$name; break; fi
  done
  if [[ -z $source ]]; then
    for file in "$dir/template-$agent" "$dir/template"; do
      if [[ -f $file ]]; then
        IFS= read -r value <"$file" || true
        if [[ -n $value ]]; then source=$file; break; fi
      fi
    done
  fi
  [[ -n $source ]] || return 0
  # A leading '-' would be read by sbx as a flag; whitespace and control characters (a newline
  # included) never belong in an image reference. Anything else the pattern leaves out is refused.
  if [[ ${#value} -gt 255 || ! $value =~ $TEMPLATE_PATTERN ]]; then
    die "the template in $source is not a valid image reference (letters, digits and . _ / : @ -, not starting with '-', at most 255 characters)"
  fi
  printf '%s\n' "$value"
}

# --- GitHub over HTTPS ------------------------------------------------------------------------
# The sandbox network has no SSH to GitHub, and its proxy authenticates HTTPS requests only, so
# orca-sbx-entry rewrites GitHub's SSH remotes to HTTPS. Opt out with ORCA_SBX_GITHUB_HTTPS=0 or
# a file <config>/github-https whose first line is 0 (<config> as for the template).
github_https_setting() {
  local file=${XDG_CONFIG_HOME:-$HOME/.config}/orca-sbx/github-https value=''
  if [[ -n ${ORCA_SBX_GITHUB_HTTPS:-} ]]; then
    value=$ORCA_SBX_GITHUB_HTTPS
  elif [[ -f $file ]]; then
    IFS= read -r value <"$file" || true
  fi
  case "$value" in
    '' | 1) echo 1 ;;
    0) echo 0 ;;
    *) die "ORCA_SBX_GITHUB_HTTPS (or $file) must be 0 or 1, not '$value'" ;;
  esac
}

# --- Bypass mode inside the sandbox -----------------------------------------------------------
# The sandbox is the security boundary, so orca-sbx-entry (inside the microVM only, never on the
# host) starts the agent with its permission prompts off. On by default; opt out with
# ORCA_SBX_BYPASS=0 or a file <config>/bypass whose first line is 0 (<config> as for the template).
bypass_setting() {
  local file=${XDG_CONFIG_HOME:-$HOME/.config}/orca-sbx/bypass value=''
  if [[ -n ${ORCA_SBX_BYPASS:-} ]]; then
    value=$ORCA_SBX_BYPASS
  elif [[ -f $file ]]; then
    IFS= read -r value <"$file" || true
  fi
  case "$value" in
    '' | 1) echo 1 ;;
    0) echo 0 ;;
    *) die "ORCA_SBX_BYPASS (or $file) must be 0 or 1, not '$value'" ;;
  esac
}

# --- processes -----------------------------------------------------------------------------
# A pid alone can be reused; the pair (pid, start time) cannot.
process_start() {
  local stat
  [[ -r /proc/$1/stat ]] || return 1
  stat=$(<"/proc/$1/stat") || return 1
  stat=${stat##*) }
  # shellcheck disable=SC2086  # split on purpose
  set -- $stat
  printf '%s\n' "${20}"
}

process_alive() { # pid start-time
  [[ $(process_start "$1" 2>/dev/null) == "$2" ]]
}

# --- network rules -------------------------------------------------------------------------
# Prints the `localhost:<port>` rules scoped to sandbox $1. Fails when they cannot be read:
# a rule that cannot be listed cannot be trusted to be absent.
localhost_rules() {
  local json
  json=$(sbx_admin policy ls "$1" --json 2>/dev/null) || {
    printf 'orca-sbx: could not list the network rules of sandbox %s (sbx policy ls failed or timed out)\n' "$1" >&2
    return 1
  }
  python3 "$HERE/orca-sbx-state.py" localhost-rules <<<"$json" 2>/dev/null || {
    printf 'orca-sbx: could not read the network rules of sandbox %s (unexpected sbx policy ls output)\n' "$1" >&2
    return 1
  }
}

# forget_host_port <sandbox> <port>: removes the rule when it exists; fails when it cannot be
# read or removed.
forget_host_port() {
  local rules
  rules=$(localhost_rules "$1") || return 1
  grep -Fxq -- "localhost:$2" <<<"$rules" || return 0
  sbx_admin policy rm network --force --sandbox "$1" --resource "localhost:$2" >/dev/null 2>&1 || {
    printf 'orca-sbx: could not remove the rule for localhost:%s of sandbox %s\n' "$2" "$1" >&2
    return 1
  }
}

# forget_localhost_rules <sandbox>: removes every localhost rule scoped to that sandbox (rules
# left by agents that were killed and the hook port of the agents that just finished). Tries all
# of them and fails if any could not be read or removed.
forget_localhost_rules() {
  local rules resource status=0
  rules=$(localhost_rules "$1") || return 1
  while IFS= read -r resource; do
    [[ -n $resource ]] || continue
    sbx_admin policy rm network --force --sandbox "$1" --resource "$resource" >/dev/null 2>&1 || {
      printf 'orca-sbx: could not remove the rule for %s of sandbox %s\n' "$resource" "$1" >&2
      status=1
    }
  done <<<"$rules"
  return $status
}

# --- launches that died without cleaning up ------------------------------------------------
# Each launch keeps everything sensitive in its own private folder $RUNS/run.*: the file with
# the environment handed to sbx, the broker's port and its copies of files. `owner` names the
# launcher (pid and start time), `sandbox` and `port` say which network rule is its. SIGKILL
# gives the launcher no chance to clean up; the next launch (of any sandbox) does it here.

# Whether another live launch of sandbox $1 holds the rule for port $2.
port_held_by_live_run() {
  local dir pid start
  for dir in "$RUNS"/run.*; do
    [[ -f $dir/owner && -f $dir/sandbox && -f $dir/port ]] || continue
    [[ $(<"$dir/sandbox") == "$1" && $(<"$dir/port") == "$2" ]] || continue
    read -r pid start <"$dir/owner" || continue
    process_alive "$pid" "$start" && return 0
  done
  return 1
}

# Cleans up the run folder $1 of a dead launch: removes the rule of its broker port from its
# sandbox and, if that leaves the sandbox without agents, the rest of its localhost rules (the
# hooks port of the agents that were killed with it). Waits at most $2 seconds for the lock of
# that sandbox. Fails, leaving the folder, if anything could not be done.
recover_run() { # dir lock-timeout
  local dir=$1 lock_timeout=$2 sandbox='' port='' listed
  [[ -f $dir/sandbox ]] && sandbox=$(<"$dir/sandbox")
  [[ -f $dir/port ]] && port=$(<"$dir/port")
  if [[ $sandbox =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ && $port =~ ^[0-9]+$ ]]; then
    (
      exec 9>"$LOCKS/$sandbox.lock"
      flock -w "$lock_timeout" 9 || exit 1
      # A new launch of that sandbox may have been given the same port in the meantime.
      listed=$(sbx_admin ls -q 2>/dev/null) || exit 1
      if ! port_held_by_live_run "$sandbox" "$port" && grep -Fxq -- "$sandbox" <<<"$listed"; then
        forget_host_port "$sandbox" "$port" || exit 1
        # The last agent of a sandbox may be the one that was killed: nobody else will close
        # the hooks port it opened.
        if [[ $(live_agents "$sandbox") == 0 ]]; then
          forget_localhost_rules "$sandbox" || exit 1
        fi
      fi
    ) || return 1
  fi
  rm -rf -- "$dir"
}

# recover_orphans <sandbox about to start>
# A folder left by a launch of the same sandbox must be cleaned before this one starts (its
# rules would otherwise stay open next to the new agent): failing to do so stops the launch.
# A folder of another sandbox does not concern this launch: if it cannot be cleaned (its sandbox
# is broken, or its lock is busy for longer than ORCA_SBX_FOREIGN_LOCK_TIMEOUT) the launch
# warns and goes on, and a later launch of that sandbox finishes the job.
recover_orphans() {
  local current=${1:?sandbox} dir pid start sandbox
  mkdir -p "$RUNS"
  chmod 700 "$RUNS"
  for dir in "$RUNS"/run.*; do
    [[ -d $dir ]] || continue
    if [[ -r $dir/owner ]] && read -r pid start <"$dir/owner"; then
      process_alive "$pid" "$start" && continue
    elif [[ -z $(find "$dir" -maxdepth 0 -mmin +2) ]]; then
      continue  # a launch that is still setting up
    fi
    ensure_daemon
    sandbox=''
    [[ -f $dir/sandbox ]] && sandbox=$(<"$dir/sandbox")
    printf 'orca-sbx: cleaning up a launch that was killed: %s\n' "${dir##*/}" >&2
    if [[ -z $sandbox || $sandbox == "$current" ]]; then
      recover_run "$dir" "$LOCK_TIMEOUT" ||
        die "could not clean up the network rule left by a killed launch (${dir##*/}); not starting the agent"
    else
      recover_run "$dir" "$FOREIGN_LOCK_TIMEOUT" ||
        warn "could not clean up the launch ${dir##*/} of sandbox $sandbox that was killed; it does not stop this launch, and the next launch of that sandbox will try again"
    fi
  done
}
