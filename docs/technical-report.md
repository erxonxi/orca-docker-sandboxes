# Technical report: Orca agents inside Docker Sandboxes

Status at **6 December 2026**: Orca 1.4.291, `sbx` v0.55.0, Codex 0.174, Linux. The plugin (`sbx-workspaces`, v0.1.0) is verified end to end for `claude` and `codex` in terminals. Sections marked **historical** describe earlier designs and results that were later superseded; they are kept for the reasoning, not as current behaviour.

## 1. Current design

- **Hook `agent.launch.before`.** For `claude` or `codex`, in a local workspace of a project listed in the `projects` setting, the command becomes `'<plugin>/sandbox/shims/<agent>' <original command>` and the environment gains `SBX_WORKSPACE_SANDBOX` (and `SBX_WORKSPACE_CPUS`/`SBX_WORKSPACE_MEMORY` from the bot's size). Chat sessions never reach the hook.
- **Shims.** The shim sources `orca-sbx-run` in its own process, so `/proc/<pid>/comm` stays `codex`/`claude` until `sbx exec` ends. Orca's `worker-start --terminal` recognises agents by that process name; this is what makes the two-step flow work. The shim's interpreter is `/bin/bash`: through `env` the kernel would name the process `bash`.
- **Sandbox per workspace and agent.** `orcasbx-<folder>-<agent>-<10 hex of SHA-256 of the path>`, created on first launch by `orca-sbx-ensure` under a lock, with the `sbx` kit of that agent (a kit carries only its own agent). Mounts: the workspace and the repository's common `.git` (writable), the plugin's `sandbox/` and Orca's hook folders (read-only). A sandbox whose `/opt/orca-sbx` mount points somewhere other than the current plugin folder is recreated, unless agents are running in it.
- **Event `workspace.removed`.** Removes the `orcasbx-*` sandboxes whose first mounted folder is the removed workspace, comparing canonical paths (the folder is already gone, so symlinks are resolved through its nearest existing parent). There is no `workspace.create.after`: sandboxes are created on demand, so a Codex-only workspace no longer leaves an unused Claude sandbox.
- **Panel "Sandboxes".** Per bot: size, sandboxes, RAM, CPU and disk; per sandbox: status, RAM, disk. The bot of a workspace comes from `orca worktree ps --json` (the plugin API does not expose it). RAM and CPU are those of the microVM process on the host (`docker-docklet -id <container>` in `ps`; CPU is the average since the process started, not instantaneous). Sizes live in plugin storage and apply to new sandboxes only; they reach `sbx create --cpus --memory` through environment variables, because Orca drops the whole hook result if `env` carries `ORCA_*` keys. A panel is the only option: the manifest allows no tab in the Bots view.
- **Network.** The sandbox is a microVM: its `127.0.0.1` is itself. Two host ports are opened to that sandbox only (`sbx policy allow network --sandbox S localhost:PORT`): Orca's hook port, forwarded inside by `socat`, and the broker's. Stale `localhost:*` rules of the sandbox are removed when no agent is alive, and both ports are closed when the last agent exits.

### Phase A: hardening of the broker and the launch

- **Allowlist broker.** `orca-broker.py` used to run any `orca …` with the agent's privileges on the host. It now serves only `orchestration send|ask|check|reply|inbox|task-list|task-update|dispatch-show|brief`, `worktree current|show|list|ps` and `status`. It refuses flags before the subcommand, `--environment` and `--pairing-code` (abbreviated or with `=`), file flags (`--body-file`, `--note-file`, `--file`, `--report-path`) pointing outside the sandbox's writable mounts, and a `cwd` outside them (resolved with `realpath`); it compares the token as bytes and validates `Content-Length`. `tests/broker.sh` covers each refusal with a fake `orca`.
- **Secrets off the command line.** `ORCA_*`, the broker token and the Codex hooks go to `sbx exec --env-file`, a mode-600 `mktemp` file removed on exit (also on HUP, INT and TERM). Before, `-e NAME=value` showed them in `ps`.
- **Robust start.** `orca-sbx-run` aborts with a clear message when `sbx`, `python3` or `flock` is missing, the broker reports no port or dies, or `sbx policy allow` fails. A preflight also checks Linux and bash ≥ 4.4. A corrupt Codex `hooks.json` prints a warning and the agent starts without hooks.
- **Tests.** `tests/launch.sh` drives the launcher with a fake `sbx`; `tests/daemon.sh` covers the daemon start race (three workers, one start); `tests/shims.sh` checks `comm`, kit, arguments and exit status.

### Phase D: fixes from the independent security review (tranche 1)

Findings of the review and what changed (each has a test in `tests/broker.sh` or `tests/launch.sh`):

1. **Link race in file paths.** The broker validated a path with `realpath` and `orca` opened the same name later, so the sandbox could swap a link in between. Now the broker opens the file itself, component by component with `O_NOFOLLOW` below the mount root, copies it to a private file and passes that copy; the `cwd` is opened the same way and passed as a descriptor (`/proc/self/fd/N`). The test makes the fake `orca` swap the link while it runs and checks that it still reads the inner copy.
2. **Positive flag list.** Each subcommand lists its flags and whether they take a value; unknown flags, `--on`, `--on-client`, `--chat`, `--item`, `--file`, `--terminal`, abbreviations and `--file --environment=x` (a value starting with `--`) are refused, as are recipients `bot:<name>`.
3. **Child environment.** The `orca` child gets an explicit list of variables; `ORCA_ENVIRONMENT`, `ORCA_PAIRING_CODE` and the rest are dropped. If Orca adds another identity variable the CLI needs, add it to `CHILD_ENV_NAMES`.
4. **SIGKILL.** `PR_SET_PDEATHSIG` kills the broker with its launcher. Each launch writes `owner` (pid and start time), `sandbox` and `port` into a private run folder next to the env file; the next launch removes folders of dead launches and the rule of their port (unless a live launch of that sandbox got the same port). Limit: until that next launch the env file (mode 600, tmpfs) and the port rule remain.
5. **Policy errors.** `sbx policy ls/rm` failures abort the start (no verified clean policy, no agent); on exit they are reported and left for the next launch.
6. **Locks.** One lock per sandbox, taken by `orca-sbx-run` before `orca-sbx-ensure` and kept until the agent is registered and its ports are open; `ensure` takes it itself only when run alone. The old second lock (`*.agents.lock`) is gone. Order: sandbox lock, then the daemon lock; never two sandbox locks at once.
7. **Ownership.** `sbx` has no labels, so `ensure` records the sandbox id it gets from `sbx ls --json` after `sbx create`, and `rm --force` needs that id to match. No record: the launch stops with the command to run by hand.
8. **Timeouts.** `sbx_admin` wraps `timeout` around the administrative calls; `sbx create` and lock waits have longer limits; `sbx exec` has none.

Not verified: the real Orca parser's handling of abbreviated or nested options (the allowlist does not depend on it), behaviour with a real `sbx` (only fakes were used), and whether `--environment local` could be forced instead of dropping the selectors.

### Phase F: second security review (open points closed)

The second review (`e2b7591`, `d45bb91`) confirmed ten open points. What changed:

1. **Recipients.** `--to` is a positive list: absent, `run:<id>` or `dispatch:<id>` (`re.fullmatch`, case-sensitive). The Orca CLI also turns tab references, `agent-session:<id>` and `structured-agent-session-<id>` into `orca_session_id:<id>`, which addresses a bot's chat, so none of those pass. `orchestration send --type` is limited to `status`, `worker_done`, `escalation` and `question`. Not checked against a real Orca runtime; `--from` is not restricted.
2. **Sandbox environment.** The launcher passes a fixed list of `ORCA_*` (identity and Orca's hook variables); `ORCA_ENVIRONMENT`, `ORCA_PAIRING_CODE`, `ORCA_REMOTE_PAIRING` and anything unknown stay on the host. A new variable Orca's hooks need must be added to the `case` in `orca-sbx-run`.
3. **Hooks port after SIGKILL.** `recover_run` also runs `forget_localhost_rules` when no live agent is left in the sandbox.
4. **`--report-path`.** Located (not opened) inside the mounts and passed on resolved. The coordinator reads that file later, so a link swapped after the check is not covered; a sandbox that can do that can already write the report itself.
5. **Deleting a sandbox with its workspace.** The worker runs `orca-sbx-remove <name> <id>`: sandbox lock, a valid ownership record, no pending marker, the listed, recorded and current ids equal, no live agents; otherwise it keeps the sandbox and logs why.
6. **Broker files.** Repeated `--body-file`/`--note-file` are refused, one request copies at most 8 MiB in all, and `cwd_fd` is opened inside the `try`.
7. **Orphaned broker.** The launcher passes `ORCA_SBX_BROKER_PARENT=$$`; the broker exits if its parent is not that pid after `prctl`.
8. **Recovery scope.** Only leftovers of the sandbox being started stop a launch; those of other sandboxes warn, and their lock is waited for `ORCA_SBX_FOREIGN_LOCK_TIMEOUT` (5 s).
9. **Tests.** `tests/broker.sh` imports the broker with `python3 -I -B` and checks no `__pycache__` is left.
10. **Timeout.** `timeoutSeconds` is a number from 1 to 3600 (absent or `null`: 3600); anything else is refused.

Still open at this phase: whether a real `sbx ls --json` carries an `id` (resolved in Live verification below), the device-node question in `copy_file` (it opens before `S_ISREG`), and the writable common `.git` (README).

### Phase B: workers of bots (verified)

`orca orchestration worker-start --worktree new-child` run by a bot always starts a chat session in 1.4.291, whatever the global surface setting, and chat does not pass the hook. The flow that works without touching any Orca setting:

1. `orca worktree create --repo name:<project> --name <name> --agent codex --surface terminal --setup skip --json`: the hook wraps the launch; `result.launch.outcome.handle` is the terminal.
2. `orca terminal wait --terminal <handle> --for tui-idle`.
3. `orca orchestration worker-start --terminal <handle> --spec "<task>"`: accepted because the process is still named `codex`.

Result with the real plugin loaded: the sandbox is created on demand with no spare Claude sandbox, `uname -n` inside equals the sandbox name, the coordinator received `worker_done`, the panel attributed the sandbox to the right bot, and removing the workspace removed the sandbox. The flow is manual and fragile until `stablyai/orca#26879` lets `worker-start` choose the surface.

### Phase G: first live run (6 December), two failures

A workspace created in a sandboxed project showed `error: failed to inspect exec` ten seconds after Codex started; the terminal fell back to the host shell, and removing the workspace left its sandbox and its run folder behind.

- **Cause of `failed to inspect exec`.** `sandboxd` logged `received signal 15, shutting down gracefully` while the exec was attached. The daemon had been started by a plain `sbx` call inside an Orca terminal, so it lived in that terminal's systemd scope (`orca_pty_*.scope`), and closing the terminal made systemd stop the scope. Every sandbox's agents died with it. Fix: `ensure_daemon` runs before the first `sbx` call of every launch and removal, checks with `sbx daemon status` (which does not start the daemon, unlike `sbx ls`) and starts it as the user service `orca-sbx-sandboxd`. The launcher also says so when `sbx exec` exits with 125.
- **Cause of the sandbox and run folder left behind.** `sbx policy rm` asks for confirmation and fails without `--force` when it has no terminal; with one, the call waited for an answer until the 60 s timeout, twice, while the launcher's cleanup held the sandbox lock. The removal ran during that time, waited 30 s for the lock and gave up (`is busy`); the terminal was then killed in the middle of the cleanup, so the run folder stayed, and recovery failed the same way. Fix: `--force`, and administrative `sbx` calls read `/dev/null`. The fake `sbx` of the tests now refuses `policy rm` without `--force`.
- Side observation: a daemon started from a terminal inherits that terminal's whole environment, `ORCA_*` pairing variables included. The service started by orca-sbx gets the environment of the systemd user manager instead (checked: no `ORCA_*` variable).
- Tools that answer terminal queries (`\e]11;?`) are needed to test `sbx create` through a pty; under `script(1)` it waits.

### Live verification (6 December 2026)

The following was observed with plugin v0.1.0 at `b0d3139`, Orca 1.4.291, `sbx` 0.55.0 and Linux:

- The two-step flow (`worktree create --surface terminal`, `terminal wait --for tui-idle`, then `worker-start --terminal`) worked end to end with Codex. The hostname had the form `orcasbx-<area>-codex-<hash>`, the user was `agent`, and only one sandbox was created. Orca saw the agent state and `worker_done`; removing the workspace removed the sandbox, with no remaining `localhost:*` rules or orphaned run directories.
- Through the broker, `orca worktree current --json` succeeded. `orca plugin list` and `orca terminal list` each returned `broker refused: '...' is not allowed from a sandbox (403)`.
- `sbx ls --json` included `id` (a UUID) and `mounts` (a list of `host:sandbox[:ro]` strings). The panel and usage attributed the sandbox to its owning bot.
- The Codex image contained Python 3.14, Git 2.47 and `gh` 2.106, but not `node`, `npm` or `pnpm`. In a TypeScript/Python project, 7 of 61 Python tests failed because they invoked `npm`. Use an image or template with the project's toolchains, or install them; the plugin does not provide them.
- An SSH GitHub remote failed with the connection closed on port 22; the sandbox policy provides HTTPS through its proxy. `gh auth status` failed with an invalid `GH_TOKEN` (401) because no `github` service secret was configured; the configured services were `anthropic` and `openai`. Push and pull request creation require an HTTPS remote, a user-configured `github` secret via `sbx secret set`, and permitted network access to `github.com` and `api.github.com`. Neither operation was performed.
- The sandbox environment contained the Orca variables needed for hooks, broker and identity, as well as `sbx` variables for proxy, certificates, `GH_TOKEN` and provider keys. `ORCA_PAIRING_CODE`, `ORCA_ENVIRONMENT` and `ORCA_REMOTE_PAIRING` were absent. Only variable names were inspected.
- Since `b0d3139`, the launcher starts the shared daemon as the user service `orca-sbx-sandboxd` using `systemd-run --user`, or falls back to `sbx daemon start --detach` without systemd, so it survives the launching terminal. It warns if `sbx exec` exits 125. The service remains running and can be stopped with `systemctl --user stop orca-sbx-sandboxd`.

### Phase H: templates and GitHub over HTTPS (6 December 2026)

- **What `sbx` 0.55.0 offers.** `sbx create -t/--template <image>` replaces the agent's image, `--pull always|missing|never` controls pulling, `sbx template save <sandbox> <tag> [--output tar]` snapshots a stopped sandbox into sbx's own image store (separate from Docker's) and `sbx template load <tar>` loads an image from `docker save`. `sbx ls --json` has no template field (`name`, `id`, `agent`, `status`, `mounts`, `workspaces`, timestamps only), so orca-sbx records the template itself. `--kit` adds mixins and is not used.
- **The kit image is not the public one.** The image `sbx` runs for Codex is Debian 13 (Docker Hardened Images) with Python 3.14, Git 2.47 and `gh` 2.106, no Node; `docker/sandbox-templates:codex` is Ubuntu 26.04 with Node, so extending it would not extend what the sandbox actually runs. `templates/node/build` therefore saves the real image with `sbx template save` and builds on that. The saved image has user 1000 (`agent`), entrypoint `codex`, `BASH_ENV=/etc/sandbox-persistent.sh` and `NPM_CONFIG_PREFIX=/usr/local/share/npm-global`.
- **Node image.** Node's official binary needs `libatomic1` (not in the base); Node 25+ no longer bundles corepack, so the recipe installs it with npm and `corepack prepare pnpm@10.34.9+sha512.…`; the Node image is pinned by digest and corepack and pnpm by exact version and sha512 (see the review follow-up below). Built and checked in Docker (`orcasbx-node:codex`, `orcasbx-node:claude`): `node` v26.14.0 (LTS "Lithium"), npm 11.21.3, pnpm 10.34.9, `codex` 0.174.0 / `claude` 2.1.337, Python 3.14.10, Git 2.47.3, `gh` 2.106.1, `socat`, user `agent`.
- **Template in `ensure`.** Sources: `ORCA_SBX_TEMPLATE_<AGENT>`, `ORCA_SBX_TEMPLATE`, `$XDG_CONFIG_HOME/orca-sbx/template-<agent>`, `…/template`. The reference must match `^[A-Za-z0-9][A-Za-z0-9._/:@-]*$` and be at most 255 characters, and is passed as `--template <ref> --pull missing`. The template used is part of the ownership record `owned/<sandbox>`; when it differs from the configured one the sandbox is recreated with the guarantees of the stale-mount case (valid record with the current id, lock held, no live agents, replacement marker written first). Checked against the real `sbx`: a sandbox created with `orcasbx-node:codex` had Node 26, npm, pnpm and the agent; changing the configuration to another template recreated it. The manifest is unchanged.
- **GitHub.** The `sbx` agent instructions say the proxy injects the `github` secret into HTTPS Git operations to GitHub; `gh auth login` and credential helpers are not needed and `gh auth status` reads "not logged in" inside. A global secret affects sandboxes created afterwards; `--sandbox <name>` takes effect at once. `sbx policy ls --wide` already allows `github.com:443`, `**.github.com:443`, `**.githubusercontent.com:443`, `registry.npmjs.org:443` and `nodejs.org:443`. The sandbox brings `GIT_CONFIG_COUNT=1` with `GIT_CONFIG_KEY_0`/`VALUE_0`. `orca-sbx-entry` appends `url.https://github.com/.insteadOf` for `git@github.com:` and `ssh://git@github.com/` after those, in the process environment only; checked inside a real sandbox, `git ls-remote --get-url origin` of an SSH remote printed the HTTPS URL. Disable with `ORCA_SBX_GITHUB_HTTPS=0` or `~/.config/orca-sbx/github-https`.
- **Not verified:** a real `git push` or pull request (no `github` secret exists yet; `sbx secret set` was not run); whether the proxy accepts the rewritten URLs for private repositories; Claude sandboxes created from `orcasbx-node:claude` (only the Docker image was checked); re-loading a changed image under an unchanged tag.

### Review of phase H and its follow-up (6 December 2026)

A static review of phase H found six problems. The first round of fixes (commits up to `cea92ab`) closed the unconditional deletion by fixed name, the adoption by mount and the loss of data after a failed record only for the cases it tested; the second review (next section) found the gaps that remained. What each round did:

- **Template build removed a sandbox by fixed name.** `templates/node/build` ran `sbx rm --force orcasbx-base-<agent>` whenever the base image was already there, so another sandbox with that name lost its filesystem. The throwaway sandbox now has a name unique to the run, is removed only if its creation succeeded in this run (also on failure and on SIGINT/SIGTERM), and is created whenever the base image has to be saved, including when only the Docker image is missing. `sbx template ls` has a timeout and an error stops the build.
- **A mount did not prove ownership.** `orca-sbx-ensure` wrote an ownership record for any sandbox that mounted the plugin folder at `/opt/orca-sbx`, and a configured template then deleted it. A sandbox without a record is now used as it is, never recorded, deleted or recreated.
- **An unrecorded template looked like the default image.** A failed or interrupted record after `sbx create` meant the next launch read "no record" as "default image" and, with that template configured, recreated the sandbox. Before `sbx create` only the pending marker `<name>.creating` is written (with the template that will be used); the definitive record (id and template) is written after `sbx create`, once the id is known, and the marker is removed when it is on disk. A record that cannot be written fails the launch, and a launch that finds the marker does not delete or recreate anything.
- **Pins.** Node image by digest; corepack and pnpm by exact version with a sha512 check. Checked by hand with real Docker when they were chosen: a wrong hash or a version without its hash fails the build, and the built image has Node 26.14.0, npm 11.21.3, corepack 0.37.0 and pnpm 10.34.9. No automated test builds the image. The base image (a local tag saved from the sbx agent image of the moment) and `libatomic1` (apt indexes of the day) are not pinned.

### Second review (6 December 2026)

An independent review of `cea92ab` returned "do not merge" with ten findings. Each is closed with a test; the tests that prove them are in `tests/launch.sh`, `tests/build.sh` and `src/worker.test.ts`.

1. **Legacy ownership records.** A bare-id file written by an earlier version (including by adoption of a sandbox only because it mounted the plugin folder) authorised deletion. The record now has a format (`orca-sbx-record 1`, three lines); anything else, including a bare id, is not proof and the sandbox is use-only. `sandbox/orca-sbx-adopt` is the explicit, checked migration.
2. **Odd template records.** An empty, truncated, unreadable or odd-type record (a directory, a link, a dangling `.creating` link) used to be read as "default image" or as nothing, and `mv -f` into a directory could misplace a record. The record is one validated file written to `<name>.new`, moved with `mv -T` and read back; anything that does not validate conserves the sandbox. The advice to "just remove the marker" is replaced by a check-and-complete command.
3. **`orca-sbx-remove` ignored the pending marker.** It now refuses with a pending marker, like `ensure`; when the sandbox is gone it cleans the metadata.
4. **Check and delete on different identities.** The worker lists the sandbox id and passes it to `orca-sbx-remove`, which compares it with the record and with the current id and reads the id again immediately before `sbx rm`; `ensure` does the same before recreating; the template build records the id returned right after `sbx create`. **Residual limit:** `sbx rm` takes a name only, so a sandbox replaced under the same name between the last read and the call cannot be excluded. Tests replace the id between reads and show that the earlier checks catch it; the instant itself is not testable.
5. **Recreation deleted before it could write.** The replacement marker is now written, and the old sandbox re-verified, before `sbx rm`; if the marker cannot be written nothing is deleted. If `sbx rm` fails the marker is removed again.
6. **Template build.** It could leave the throwaway sandbox and still report success, and a signal between `sbx create` and `created=1` skipped the cleanup. A signal during `sbx create` now waits for the id; an unconfirmed id is never removed by name; a failed or skipped cleanup exits non-zero and names the sandbox and its id.
7. **Timeouts.** `timeout` had no `--kill-after`; a child that ignores TERM survived. Every call now uses `--kill-after=5`, and a test with a child that ignores TERM fails without it (checked by removing the option).
8. **Docker errors read as "absent".** `docker image inspect` failures were all treated as "no image". The build now uses `docker image ls --quiet`: an error aborts before creating anything; an empty answer means absent.
9. **Weak tests.** Each build run now has its own call log (a second run no longer sees the first one's calls), patterns normalise the global `--no-input` flag, and the unwritable-record tests use a directory at `<name>.new`, which fails for any UID, instead of `chmod 500`.
10. **Documentation.** Reworded to what the code does: the marker, not the final record, is written before `sbx create`; legacy and incomplete records are not distinguishable and are use-only; the removal of a workspace keeps sandboxes with no valid record; the cleanup guarantees list SIGKILL and failed removals as exceptions; the pins cover the Node image, corepack and pnpm only (not the base image or apt); the Docker fake does not read the Dockerfile, so a static test checks the pins and the build was verified by hand.

**Checked by hand, not by a test:** the hash and digest values against npm and the registry (when chosen), and the built image's versions. **Not verified:** a real `sbx create/rm/template save` run against the new record format (only fakes), the behaviour of `mv -T` on filesystems other than the local one, and a power cut between the record write and the marker removal (the marker then remains and the sandbox is conserved).

### Not verified

- Installation from a Git remote (`orca plugin install erxonxi/orca-docker-sandboxes`) and where Orca puts each version.
- A full project cycle inside a sandbox, including an actual Git push or pull request.
- A clean capture of the Sandboxes panel: `orca plugin shot` requires the window to be loaded, and it was not recaptured.
- CI on a real GitHub Actions runner (the workflow pins shellcheck 0.11.0, because the runner's own 0.9.0 reports info-level findings; the 0.9.0 failure was reproduced locally, the pinned run was not).
- That the plugin works without `agent:read` at runtime: the manifest validates and `check` and `test` pass, but the plugin was not reloaded in Orca without it.
- Behaviour when the hook throws; an interrupted `sbx create`; a microVM that dies with the agent inside; `localhost:*` rules across a daemon or machine restart.
- macOS, WSL, Windows, other distributions and other `sbx`, Orca or Codex versions.
- Exploiting the former broker (that finding comes from reading the code and from the existence of the dangerous subcommands).

## 2. Historical (4 December): first prototype

Sandboxes were created together with the workspace (`workspace.create.after`) and the CLI setting was required for workers; both were later replaced by on-demand creation and the two-step flow. Results below used Orca 1.4.287.

| Item | Result then |
|---|---|
| `orca` and state hooks from inside the sandbox | Worked (host broker plus `socat`) |
| `git` (commit, push to a local remote) from the sandbox | Worked; the in-sandbox user has uid 1000, so file ownership is unchanged |
| Claude logged in inside a sandbox | Worked after a one-time `sbx secret set anthropic` (OAuth) |
| Hook with the agent in a terminal / in chat | Rewrites the command / does not fire (chat agents run on the host) |
| Sandbox created with and removed with the workspace | Worked |
| `worker-start --terminal` on a wrapped terminal | **Failed** with `agent_unconfigured` (the process was named `orca-sbx-run`); fixed by the named shims |
| Size per bot and usage panel | Worked |
| Codex in its own sandbox (ChatGPT session via `sbx secret set openai --oauth`, state via Orca hooks, commit, `orca`) | Worked; the Orca entries of the host's `hooks.json` are copied into the sandbox and Codex runs with `--dangerously-bypass-hook-trust` |
| Claude and Codex at the same time, one sandbox each | Worked |

Costs measured then on a 31 GB Linux machine:

| Measure | Value |
|---|---|
| First `sbx create` (image download) | 29.6 s |
| Later `sbx create` | ~5.8 s |
| Whole launch including the sandbox | ~10.1 s |
| `exec` in a running sandbox / a stopped one | ~0.25 s / ~3.1 s |
| Shared image | 1.62 GB, once |
| Own disk per sandbox | 40–100 MB container + ~6 MB volume |
| Resident RAM of a running microVM | ~1.2–1.3 GB (default maximum: half the host's RAM) |

`sbx` stops an idle sandbox after a few minutes; the next `exec` restarts it. `sbx` has no cloud usage or billing command (`sbx --cloud ls --json` returned `[]`).

Other observations from that phase: the worker's `PATH` lacks the Orca CLI shim (hence the lookup order in the README); a sandbox is one per workspace *and agent* because the `claude` and `codex` kits each carry only their own agent; the plugin API does not expose the bot of a workspace; and the sandbox has no Node or Orca binary, only a small Python `orca` client.

## Bypass mode inside the sandbox (6 December 2026)

`orca-sbx-entry` (inside the microVM only) adds `--dangerously-skip-permissions` to Claude and `--dangerously-bypass-approvals-and-sandbox` to Codex, removing Orca's `-a/--ask-for-approval`, `-s/--sandbox` (all spellings), `--full-auto` and `--yolo` first. The launcher validates `ORCA_SBX_BYPASS` (variable, then `~/.config/orca-sbx/bypass`; default on) and passes it in the env file. Checked in a throwaway `orcasbx-*` sandbox (since removed): the Claude kit already writes `skipDangerousModePermissionPrompt` and `bypassPermissionsModeAccepted` and `permissions.defaultMode = bypassPermissions` into the sandbox user's `settings.json`, and `claude --dangerously-skip-permissions` in a pseudo-terminal showed "bypass permissions on" without the acceptance dialog, so the plugin pre-configures nothing. Not checked: Codex's own behaviour with the flag in a real sandbox (covered by the shell suite against a stub agent only).

## One command for bots: `orca-sbx-worker` (6 December 2026)

**Why.** `orca orchestration worker-start --worktree new-child --agent …` creates a chat session, which skips the `agent.launch.before` hook, so the worker runs on the host (stablyai/orca#26879). The path that works is: `orca worktree create --agent … --surface terminal` (the hook rewrites the launch), `orca terminal wait --for tui-idle`, then `orca orchestration worker-start --terminal <handle>`. `sandbox/orca-sbx-worker` runs those steps and, before dispatching, proves the agent is in the sandbox: `sbx ls --json` says `running` for the sandbox the hook names (`sandbox_name_for` is a bash copy of `sandboxNameFor`, kept in step by a test) and a **new** live agent marker appeared in `$LOCKS/<sandbox>.agents/` since before the launch. A listing alone is not proof (a stopped or idle sandbox, an older agent); a marker alone is not either (dead pids are dropped).

**Behaviour.** Exit codes 0 / 1 / 2 (usage) / 3 (sandbox not confirmed) / 4 (start-up menu: the screen goes to stderr and nothing is accepted for the user). `--allow-unsandboxed` goes on and prints `sandbox: outside`. Only what this run created is cleaned up: the workspace it created (`worktree rm --worktree id:<id> --force`, by id, only after `worktree create` answered) or the terminal it opened in `--existing-worktree` mode; a failed creation removes nothing because nothing is known to be ours. Every `orca` call is bounded (`timeout --kill-after`), runs in the background and is awaited with `wait`, because bash defers traps while a foreground command runs (a `kill` of the script otherwise waited for the call to end); the wait for the prompt is made of short waits with a screen read in between, so an agent that failed to start is reported at once. Invoking: `orca-sbx-worker install` links it into `~/.local/bin` (or `--dir`) only over its own link; it is never done on its own.

**Findings from the live run** (a read-only task in a throwaway workspace of a real project, one Codex worker and one Claude worker; no pushes, no PRs):

- Codex: `worktree create` → terminal → sandbox running and a new marker → `worker-start --terminal` → the worker ran `id -un` = `agent`, `git ls-remote origin HEAD` worked, and the workspace and terminal showed in `orca worktree ps`. Removing the workspace removed the sandbox and its record through the plugin (`workspace.removed`).
- `worker-start --terminal` is refused for a dispatched worker and needs `ORCA_TERMINAL_HANDLE` of a coordinator/bot terminal; from a plain shell it fails with `no_active_sender_terminal`. Bots are coordinators, so this is the intended caller.
- **`sbx create` hung for the Claude kit** when its stdin was the terminal and it ran in its own process group (`timeout` creates one): the process stopped with SIGTTIN (state `Tl`). `orca-sbx-ensure` now runs `sbx create </dev/null` (test in `tests/launch.sh`). It never showed before because Orca's own launch keeps the foreground group.
- **Orca puts its own options right after the shim** (`<shim> --plugin-dir <folder> claude …` for Claude's agent view), and the shim's `env` then tried to run `--plugin-dir`: the agent never started and the terminal said so with exit status 125. `orca-sbx-run` now moves such leading options behind the agent's name (test in `tests/launch.sh`). This is a bug of the released plugin for Claude with the agent view, found only by this run.
- The sandbox image has no `hostname` binary.

**Not checked.** The live run loaded the plugin from an older checkout, so the Claude run was started through the fixed shim by hand in the workspace's terminal (the fix was exercised, the loaded hook was not the fixed one). Claude was not dispatched through `worker-start` (Codex was). Whether a start-up menu of a real agent (login, trust folder) matches `STARTUP_MENU` was checked against stubs only.
