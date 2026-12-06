#!/usr/bin/env bash
# Exercises templates/node/build against a fake `sbx` and `docker`: nothing real is created.
# The fake sbx keeps a list of live sandboxes (name and id), so the build is checked against what
# sbx would report, not against what the build believes.
set -euo pipefail

build=$(cd "$(dirname "$0")/../templates/node" && pwd)/build
fixture=$(mktemp -d "${TMPDIR:-/tmp}/build.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/tmp"

cat >"$fixture/bin/sbx" <<'STUB'
#!/bin/bash
set -eu
echo "$*" >>"$FIXTURE/sbx-calls"
args=("$@"); [[ ${args[0]} != --no-input ]] || args=("${args[@]:1}")
live=$FIXTURE/live
flag() { [[ -e $FIXTURE/$1 ]]; }
case "${args[0]} ${args[1]:-}" in
  'template ls')
    flag ls-fails && { echo "sbx: daemon not reachable" >&2; exit 1; }
    if flag ls-hangs; then exec /usr/bin/sleep 30; fi
    if flag ls-hangs-ignoring-term; then trap '' TERM; /usr/bin/sleep 30 >/dev/null 2>&1; fi
    printf 'REPOSITORY TAG IMAGE ID FLAVOR CREATED\n'
    if flag template-in-sbx; then echo "docker.io/library/orcasbx-base   codex   abc   codex   1d"; fi
    ;;
  'ls --json')
    # A listing that fails once a sandbox exists, as if sbx lost track of it.
    if flag ls-fails-when-created && [[ -s $live ]]; then echo "sbx: ls failed" >&2; exit 1; fi
    printf '['; sep=''
    while read -r name id; do [[ -n ${name:-} ]] || continue; printf '%s{"name":"%s","id":"%s","mounts":[]}' "$sep" "$name" "$id"; sep=','; done <"$live"
    printf ']\n' ;;
  'create '*)
    flag create-fails && exit 1
    name=''; prev=''; for a in "${args[@]}"; do [[ $prev != --name ]] || name=$a; prev=$a; done
    echo "$name id-$RANDOM" >>"$live"
    flag create-slow && /usr/bin/sleep 2
    : ;;
  'stop '*) if flag swap-id-on-stop; then sed -i 's/ .*/ id-of-someone-else/' "$live"; fi ;;
  'template save')
    flag save-fails && exit 1
    flag save-slow && /usr/bin/sleep 2
    : >"${args[@]: -1}" ;;
  'template load') ;;
  'rm '*)
    flag rm-fails && { echo "sbx: cannot remove" >&2; exit 1; }
    name=${args[-1]}; grep -v "^$name " "$live" >"$live.new" || true; mv "$live.new" "$live" ;;
  *) echo "unexpected sbx $*" >&2; exit 1 ;;
esac
STUB
cat >"$fixture/bin/docker" <<'STUB'
#!/bin/bash
set -eu
echo "$*" >>"$FIXTURE/docker-calls"
case "$1 ${2:-}" in
  'image ls')
    [[ ! -e $FIXTURE/docker-fails ]] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
    [[ ! -e $FIXTURE/base-image-in-docker ]] || echo abc123 ;;
  'save '*) [[ $2 == --output ]] && : >"$3" ;;
  'load '*|'build '*) ;;
  *) echo "unexpected docker $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$fixture/bin/sbx" "$fixture/bin/docker"

# Every scenario starts from nothing: no calls, no sandboxes, no flags of an earlier one.
reset() { find "$fixture" -mindepth 1 -maxdepth 1 ! -name bin -exec rm -rf -- {} +; mkdir -p "$fixture/tmp"; : >"$fixture/live"; }

fail() { echo "FAIL: $1" >&2; sed 's/^/  stderr: /' "$fixture/err" >&2 2>/dev/null || true; sed 's/^/  sbx: /' "$fixture/sbx-calls" >&2 2>/dev/null || true; exit 1; }
# One run: its calls are its own (the log is emptied first) and the environment is closed.
run_build() {
  rm -f "$fixture/sbx-calls" "$fixture/docker-calls"
  env -i FIXTURE="$fixture" TMPDIR="$fixture/tmp" PATH="$fixture/bin:/usr/bin:/bin" "$@" \
    bash "$build" codex >"$fixture/out" 2>"$fixture/err"
}
# The calls with the global flag taken off, so every pattern sees the same line.
sbx_calls() { sed 's/^--no-input //' "$fixture/sbx-calls" 2>/dev/null || true; }
created_names() { sbx_calls | sed -n 's/^create --no-progress --name \([^ ]*\) .*/\1/p'; }
removed_names() { sbx_calls | sed -n 's/^rm --force \([^ ]*\)$/\1/p'; }
no_leftovers() { [[ -z $(ls -A "$fixture/tmp") ]] || fail "temporary files left behind: $(ls -A "$fixture/tmp")"; }
still_live() { grep -q "^$1 " "$fixture/live"; }
start_in_background() { # sets pid
  rm -f "$fixture/sbx-calls" "$fixture/docker-calls"
  (env -i FIXTURE="$fixture" TMPDIR="$fixture/tmp" PATH="$fixture/bin:/usr/bin:/bin" bash "$build" codex >"$fixture/out" 2>"$fixture/err") &
  pid=$!
}
wait_for_call() { for _ in $(seq 100); do sbx_calls | grep -Eq "$1" && return 0; sleep 0.1; done; fail "the call $1 never happened"; }

# Nothing in Docker: a throwaway sandbox with its own unique name is created, saved and removed.
reset
run_build || fail "the build failed"
name=$(created_names)
[[ $name == orcasbx-base-codex-* && $name != orcasbx-base-codex ]] || fail "the throwaway sandbox has no unique name: '$name'"
[[ $(removed_names) == "$name" ]] || fail "what was removed is not what was created: '$(removed_names)'"
sbx_calls | grep -Fq -- "template save $name orcasbx-base:codex --output " || fail "the throwaway sandbox was not the one saved"
grep -Fq 'build --tag orcasbx-node:codex --build-arg BASE=orcasbx-base:codex' "$fixture/docker-calls" || fail "the image was not built"
sbx_calls | grep -Fq 'template load ' || fail "the image was not loaded into sbx"
[[ ! -s $fixture/live ]] || fail "the throwaway sandbox is still there"
no_leftovers
first=$name
run_build || fail "the second build failed"
[[ $(created_names) != "$first" && $(created_names | wc -l) == 1 ]] || fail "two runs used the same sandbox name or shared their calls"
echo 'Build: a unique throwaway sandbox is created, saved and removed'

# The template already in sbx does not skip the creation of our own sandbox: with the Docker image
# gone it is recovered, and a sandbox someone else named like the old fixed name is never touched.
reset; : >"$fixture/template-in-sbx"; echo "orcasbx-base-codex id-foreign" >"$fixture/live"
run_build || fail "recovering the base image failed"
name=$(created_names)
[[ -n $name && $name != orcasbx-base-codex ]] || fail "no own sandbox was created to recover the image"
grep -Fq 'recovering it' "$fixture/err" || fail "no notice about the recovery"
sbx_calls | grep -Fq -- "template save $name " || fail "the base image was not saved from our sandbox"
! sbx_calls | grep -Eq -- '(save|rm|stop)( --force)? orcasbx-base-codex( |$)' || fail "the fixed name was used"
[[ $(removed_names) == "$name" ]] || fail "removed something that is not ours: $(removed_names)"
still_live orcasbx-base-codex || fail "the foreign sandbox is gone"
echo 'Build: base template in sbx but not in Docker: recovered through an own sandbox, a foreign one untouched'

# Image already in Docker: no sandbox is created, saved or removed.
reset; : >"$fixture/base-image-in-docker"; : >"$fixture/template-in-sbx"
run_build || fail "the build with the base image failed"
! sbx_calls | grep -Eq '^(create|rm|stop|template save) ' || fail "a sandbox was touched although the image exists: $(sbx_calls)"
echo 'Build: base image present: no sandbox touched'

# Docker that cannot answer is not "image absent": nothing is created.
reset; : >"$fixture/docker-fails"
! run_build || fail "a failing docker did not stop the build"
! sbx_calls | grep -Eq '^(create|rm) ' || fail "the build went on after docker failed: $(sbx_calls)"
grep -Fq 'could not ask Docker' "$fixture/err" || fail "no clear message for the failing docker"
no_leftovers
echo 'Build: a failing docker stops the build before creating anything'

# Creation fails: nothing proves we created it, so nothing is removed, and the exit is a failure
# that says what to look at.
reset; : >"$fixture/create-fails"
! run_build || fail "a failed creation did not fail the build"
[[ -z $(removed_names) ]] || fail "removed a sandbox whose creation did not succeed: $(removed_names)"
grep -Fq 'sbx rm orcasbx-base-codex-' "$fixture/err" || fail "no hint to clean up by hand"
no_leftovers
# The id cannot be read after the creation: the sandbox may be ours, but nothing proves it.
reset; : >"$fixture/ls-fails-when-created"
! run_build || fail "an unreadable id did not fail the build"
[[ -z $(removed_names) && -s $fixture/live ]] || fail "removed a sandbox whose id could not be confirmed"
grep -Fq 'sbx ls' "$fixture/err" || fail "no hint to inspect the sandbox"
no_leftovers
echo 'Build: failed creation or unconfirmed id: nothing removed, failure reported'

# The sandbox is replaced under the same name while the build runs: it is not ours any more.
reset; : >"$fixture/swap-id-on-stop"
! run_build || fail "a replaced sandbox did not stop the build"
[[ -z $(removed_names) ]] || fail "removed a sandbox that is no longer the one we created"
! sbx_calls | grep -Eq '^template save ' || fail "saved a sandbox that is no longer the one we created"
still_live "$(created_names)" || fail "the replacing sandbox is gone"
grep -Fq 'no longer the one this run created' "$fixture/err" || fail "no explanation"
no_leftovers
echo 'Build: a sandbox whose id changed is left alone'

# A failure after the creation removes our sandbox all the same.
reset; : >"$fixture/save-fails"
! run_build || fail "a failed save did not fail the build"
[[ $(removed_names) == "$(created_names)" && ! -s $fixture/live ]] || fail "the sandbox of a failed run was left behind"
no_leftovers
# And when that removal fails the build does not report success: it says what is left.
reset; : >"$fixture/rm-fails"
! run_build || fail "a failed cleanup was reported as success"
grep -Fq 'could not remove the throwaway sandbox' "$fixture/err" || fail "no message for the sandbox left behind"
grep -Fq "sbx rm $(created_names)" "$fixture/err" || fail "the message does not say how to remove it"
still_live "$(created_names)" || fail "the fake did not keep the sandbox"
no_leftovers
echo 'Build: a failed cleanup fails the build and names the sandbox left behind'

# A signal while it works removes the sandbox.
reset; : >"$fixture/save-slow"
start_in_background
wait_for_call '^template save'
kill -TERM "$pid"; status=0; wait "$pid" || status=$?
[[ $status == 143 ]] || fail "the build did not end on SIGTERM (status $status)"
[[ -n $(created_names) && $(removed_names) == "$(created_names)" ]] || fail "the sandbox was left behind after SIGTERM"
no_leftovers
# A signal while sbx create runs waits for the id, so the sandbox it made is removed too.
reset; : >"$fixture/create-slow"
start_in_background
wait_for_call '^create '
kill -TERM "$pid"; status=0; wait "$pid" || status=$?
[[ $status == 143 ]] || fail "the build did not end on SIGTERM during the creation (status $status)"
[[ -n $(created_names) && $(removed_names) == "$(created_names)" && ! -s $fixture/live ]] || fail "the sandbox created during the signal was left behind"
no_leftovers
echo 'Build: sandbox removed after a failure and after a signal, also during the creation'

# The listing of templates: an error is not "no template", and a hang is cut, even if the child
# ignores TERM (that needs the kill after the grace period).
reset; : >"$fixture/ls-fails"
! run_build || fail "a failing listing did not stop the build"
! sbx_calls | grep -Eq '^(create|rm) ' || fail "the build went on after a failed listing: $(sbx_calls)"
grep -Fq 'could not list the sbx templates' "$fixture/err" || fail "no clear message for the failed listing"
reset; : >"$fixture/ls-hangs"
start=$SECONDS
! run_build ORCA_SBX_BUILD_LIST_TIMEOUT=1 || fail "a hanging listing did not stop the build"
(( SECONDS - start < 10 )) || fail "the listing had no timeout"
! sbx_calls | grep -Eq '^(create|rm) ' || fail "the build went on after a hanging listing"
reset; : >"$fixture/ls-hangs-ignoring-term"
start=$SECONDS
! run_build ORCA_SBX_BUILD_LIST_TIMEOUT=1 || fail "a listing that ignores TERM did not stop the build"
(( SECONDS - start < 15 )) || fail "a listing that ignores TERM was not killed"
no_leftovers
echo 'Build: a failing or hanging listing, one that ignores TERM included, stops the build'

# The fake docker never reads the Dockerfile, so what it pins is checked here, statically: the Node
# image by digest, the sha512 of corepack and pnpm as 128 hex digits, an exact version for both,
# and the build argument the script passes (BASE) declared. The base image itself is a local tag.
dockerfile=$(dirname "$build")/Dockerfile
grep -Eq '^ARG NODE_IMAGE=[^ ]+@sha256:[0-9a-f]{64}$' "$dockerfile" || fail "the Node image is not pinned by digest"
grep -Eq '^ARG COREPACK_SHA512=[0-9a-f]{128}$' "$dockerfile" || fail "corepack has no sha512"
grep -Eq '^ARG PNPM_SHA512=[0-9a-f]{128}$' "$dockerfile" || fail "pnpm has no sha512"
grep -Eq '^ARG (COREPACK|PNPM)_VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$dockerfile" || fail "a version is not exact"
grep -Eq '^ARG BASE=' "$dockerfile" || fail "the Dockerfile does not declare the BASE argument the build passes"
echo 'Build: the Dockerfile pins what the documentation says it pins'

echo 'Build: all checks passed'
