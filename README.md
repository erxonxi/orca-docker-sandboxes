# orca-sbx

An [Orca](https://github.com/stablyai/orca) plugin that runs the `claude` and `codex` agents of the projects you choose inside their own [Docker Sandbox](https://docs.docker.com/ai/sandboxes/) (`sbx`): one microVM per workspace and agent, created on first use and removed with the workspace. A side panel, **Sandboxes**, shows what each bot's sandboxes use and lets you size them.

> **v0.1.0 is Linux-only.** It relies on `flock`, `/proc`, `ps` and bash 4.4. It was developed against Orca 1.4.291 and `sbx` v0.55.0 (Codex 0.174); other versions are untested. The plugin is a young project: read [Security trade-offs](#security-trade-offs) before pointing it at code you do not trust.

## Requirements

- Linux with bash ≥ 4.4, `flock`, `python3` and `git` on the host. A preflight check stops the launch with a clear message when one is missing.
- [`sbx`](https://docs.docker.com/ai/sandboxes/) installed and signed in, with a global secret for each agent you use (for example `sbx secret set anthropic --oauth` and `sbx secret set openai --oauth`). Credentials stay with the `sbx` proxy; the plugin never reads them.
- Orca ≥ 1.4.287. The plugin needs the `orca` CLI on the host: it uses `ORCA_CLI_COMMAND`, then the shim in `$ORCA_USER_DATA_PATH/linux-orca-cli-shim/orca`, then `~/.config/orca/linux-orca-cli-shim/orca`, then `orca` on `PATH`.
- `socat` in the sandbox image (it was present in the `sbx` v0.55.0 Claude and Codex images when tested). Without it the agent still runs, but Orca cannot see its state, and the launch prints a warning.

### Node and pnpm in the sandbox

The `sbx` images for Claude and Codex have Python, Git, `gh` and `socat`, but no `node`, `npm` or `pnpm`, so a Node project cannot run its tests there. `templates/node/` extends them with Node.js (the LTS line of its `NODE_IMAGE` argument, 26 at the time of writing), npm and pnpm (through corepack) and keeps the agent, `python3`, `git`, `gh`, `socat` and the `agent` user.

Build it once per agent (needs `docker` and `sbx` signed in):

```sh
templates/node/build codex     # and/or: templates/node/build claude
```

When Docker lacks `orcasbx-base:<agent>`, the script saves the image `sbx` runs for the agent into it: it creates a throwaway sandbox named `orcasbx-base-<agent>-<pid>-<random>`, runs `sbx template save` on it and removes it again, and it checks first that the name is free and, right after `sbx create`, reads the id `sbx` lists for it; it saves and removes the sandbox only while `sbx` still lists that same id (`sbx rm` takes a name only, so the id is read again immediately before it; the instant between that read and the call remains). It never saves or removes a sandbox it did not create, whatever its name. If the id cannot be confirmed, or the sandbox was replaced, it leaves it alone and says how to look at it (`sbx ls`). It removes the sandbox when the build fails and on SIGINT/SIGTERM (also during `sbx create`, which then finishes first); `SIGKILL` cannot be handled and leaves it behind, and so does a failed removal: in both cases the script exits with a failure and names the sandbox, never with success. Every `sbx` and `docker` call has a timeout and is killed 5 s after it (`timeout --kill-after`); the listings stop after a minute (`ORCA_SBX_BUILD_LIST_TIMEOUT`). A failing `sbx template ls`, or a Docker that cannot answer `docker image ls`, stops the build before anything is created; only an empty answer means that the image is absent. It then builds `templates/node/Dockerfile` on it as `orcasbx-node:<agent>` and loads the result into `sbx` (`sbx template load`). Each image holds one agent, so there is one template per agent. To do it by hand: `docker build --build-arg BASE=<saved image> templates/node`, then `docker save` it and `sbx template load` the tar. Give a rebuilt image a new tag, because orca-sbx notices a changed template by its reference only.

**Pins.** The Dockerfile pins three things: the Node image by digest (`NODE_IMAGE`, `node:26-trixie-slim@sha256:…`), corepack by exact version and the sha512 of its npm tarball (`COREPACK_VERSION`, `COREPACK_SHA512`, checked before installing), and pnpm by exact version plus the sha512 of its tarball (`PNPM_VERSION`, `PNPM_SHA512`, which corepack verifies). A moved tag or a re-published package therefore changes nothing for those three until you change the Dockerfile. Not pinned: the base image (`BASE`, a local tag saved from whatever image `sbx` runs for the agent at that moment, so it changes with `sbx`) and `libatomic1`, which `apt-get` takes from the package indexes of the day of the build. `tests/build.sh` only checks that the Dockerfile has the digest, the versions and the 128-digit hashes; it does not run Docker or check the hashes against npm (that was done by hand when they were chosen).

**Updating the pins** (a reviewable change of the Dockerfile; the new image needs a new tag as above):

1. Node: `docker pull node:26-trixie-slim`, then `docker image inspect node:26-trixie-slim --format '{{index .RepoDigests 0}}'`; put the `sha256:…` in `NODE_IMAGE`. Check `docker run --rm node:26-trixie-slim node --version`.
2. corepack and pnpm: `npm view corepack version` and `npm view pnpm@10 version`; for the chosen version `npm view corepack@<version> dist.integrity` (and the same for `pnpm@<version>`) prints `sha512-<base64>`. Turn the base64 into hex (`printf %s '<base64>' | base64 -d | od -An -v -tx1 | tr -d ' \n'`) and put it in `COREPACK_SHA512` / `PNPM_SHA512`.
3. Build, and run `node --version`, `npm --version`, `corepack --version` and `pnpm --version` in the image. A version with a stale hash fails the build.

Then tell orca-sbx which template to use. The first match wins:

| Source | Scope |
|---|---|
| `ORCA_SBX_TEMPLATE_CODEX`, `ORCA_SBX_TEMPLATE_CLAUDE` (environment) | one agent |
| `ORCA_SBX_TEMPLATE` (environment) | both agents |
| `${XDG_CONFIG_HOME:-~/.config}/orca-sbx/template-codex`, `…/template-claude` | one agent |
| `${XDG_CONFIG_HOME:-~/.config}/orca-sbx/template` | both agents |

```sh
mkdir -p ~/.config/orca-sbx
echo orcasbx-node:codex  >~/.config/orca-sbx/template-codex
echo orcasbx-node:claude >~/.config/orca-sbx/template-claude
```

A file needs no change to Orca's environment. A file holds the reference alone on its first line. Nothing configured means `sbx`'s default image, as before. The plugin manifest does not change, so this needs no new approval.

- **Validation.** A template is an image reference: letters, digits and `. _ / : @ -`, starting with a letter or digit, at most 255 characters. Anything else (a leading `-`, spaces, line breaks, quotes, `;`, `$`…) stops the launch with a message naming where it came from; nothing is passed to `sbx`. The reference goes to `sbx create` as `--template <reference> --pull missing`, so an image you loaded is used as it is and a registry image is pulled when absent.
- **Changing it.** `sbx ls --json` does not say which image a sandbox came from, so orca-sbx records it in the ownership record (see "Lifecycle, locks and cleanup" below). When the configured template differs from the recorded one, the sandbox is recreated under the same rules as a moved plugin folder: only if the record is valid, the sandbox still has the recorded id, under its lock, and only with no agent running in it (otherwise the launch stops and says so). Before it deletes anything it writes the pending marker for the new sandbox; if that cannot be written, nothing is deleted. A sandbox with no valid record (made by an earlier version, or with a damaged file) is never recreated for a template change: it is used as it is, with a warning, until you decide (`orca-sbx-adopt` or `sbx rm`). A launch that died between creating and recording leaves a `<name>.creating` marker, and then nothing is recreated either. Recreating deletes the sandbox's own filesystem (packages installed by the agent, caches); the workspace is a mount and stays.
- **Not covered.** The image must contain the agent; a template that lacks it fails when `sbx` starts it. Editing an image without changing its tag does not recreate anything.

### GitHub from the sandbox

For `git push` and `gh pr create` from a sandbox:

1. **Configure the `github` secret on the host** (the sandbox never sees the token; see the command and scopes below). `sbx` injects the credentials at its proxy for HTTPS requests to GitHub, so no `gh auth login` or credential helper is needed inside, and `gh auth status` showing "not logged in" there is expected. A global secret reaches only sandboxes created afterwards; for an existing one use `--sandbox <name>`.
2. **Use HTTPS.** Port 22 is closed in the sandbox, so SSH remotes fail. orca-sbx therefore starts the agent with git configuration in its environment (`GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`) that rewrites `git@github.com:` and `ssh://git@github.com/` to `https://github.com/` (`url.https://github.com/.insteadOf`). Entries the sandbox already sets (it brings `GIT_CONFIG_COUNT=1`) keep their numbers; these follow. A host remote like `git@github.com:alice/my-project.git` keeps working unchanged: `git remote -v` still shows it, and `git ls-remote --get-url origin` shows the HTTPS URL git really uses.
3. **Network.** The default `sbx` policy already allows `github.com:443`, `**.github.com:443` (so `api.github.com` and `codeload.github.com`) and `**.githubusercontent.com:443`. Package downloads (`registry.npmjs.org`, `nodejs.org`) are allowed as well; check with `sbx policy ls --wide`.

Trade-offs of the rewrite: it applies to every `git` process of the agent and to submodules, for GitHub only (GitLab and other hosts are untouched), and it lives in the process environment only, so neither the host's `~/.gitconfig` nor a repository's `.git/config` is edited. A repository whose only usable access is an SSH key (a deploy key, for example) cannot work through it: turn it off with `ORCA_SBX_GITHUB_HTTPS=0` or a file `~/.config/orca-sbx/github-https` containing `0`. The launcher passes the setting to the sandbox; a value other than `0` or `1` stops the launch.

Create the secret on the host, once (not in the sandbox, not by an agent):

```sh
sbx secret set github
```

It asks for the token (it is not echoed and stays out of the shell history). Alternatives from `sbx secret set --help`: `gh auth token | sbx secret set github` (reads stdin) or `sbx secret set github --sandbox <name>` for one sandbox. Use a token with the least access: a fine-grained personal access token limited to the repositories the agent works on, with **Contents: read and write** (push) and **Pull requests: read and write** (open pull requests; Metadata is read-only and implied). The classic equivalent is the `repo` scope, which is much wider. The token `gh auth token` prints usually carries `repo`, `read:org` and `gist`: more than needed. Anything the sandboxed agent can reach with that token, it can use: do not store a token with more rights than you want an agent to have.

## Install

```sh
orca plugin install erxonxi/orca-docker-sandboxes
```

The plugin runs as a `trusted-worker`: a Node.js process on your machine, with your user's access, that launches `sbx`, `ps` and `orca`. Orca therefore refuses to install it without approval. The command prints a fingerprint bound to the plugin version, its files and its permissions; check the permissions (`workspace:read`, `settings:own`, `storage:own`, the `agent.launch.before` hook, the `workspace.removed` event and the Sandboxes panel) and re-run with `--approve <fingerprint>`. A different fingerprint after an update means the code changed: review it again.

### Choose the projects

The **Sandboxed projects** setting is empty by default, so nothing is sandboxed until you fill it in. Enter comma-separated project names or ids exactly as Orca shows them (a comma in a name cannot be expressed). The panel warns while the list is empty.

## What is isolated, and where it fails open

The hook only rewrites a launch when every condition below holds. Anything else runs on the host, silently, exactly as without the plugin.

| Case | Isolated? |
|---|---|
| `claude` or `codex` started in a **terminal** of a **local** workspace of a listed project | Yes |
| Agents in **chat** (structured sessions) | No: Orca does not fire the launch hook for them |
| Any other agent (`opencode`, `gemini`, …) | No |
| SSH, WSL and remote-runtime workspaces | No |
| Projects not in the setting | No |
| Sessions resumed or restored by Orca | No: restores bypass the hook |
| `orca orchestration worker-start --worktree new-child` run by a bot | No: in Orca 1.4.291 it always starts a chat session. Use `orca-sbx-worker` ([Using it from bots](#using-it-from-bots)) |

When the hook itself fails (for example `workspace.list` errors), the launch continues on the host.

## Using it from bots

A bot that starts workers must use one command, `orca-sbx-worker`, instead of `orca orchestration worker-start --worktree new-child --agent …`.

**Why `new-child` is not enough.** `worker-start --worktree new-child` always starts the worker as a chat session in Orca 1.4.291, and Orca does not fire the launch hook for chat sessions ([`stablyai/orca#26879`](https://github.com/stablyai/orca/issues/26879)): the worker runs on the host, outside the sandbox, without any sign of it. The flow that does reach the hook has two steps: create the workspace with the agent in a **terminal**, wait until it is idle, and hand it the task with `worker-start --terminal` (Orca's rule for bots: the task is never typed into the terminal, and a workspace created with `--agent` is never driven by keystrokes afterwards). `orca-sbx-worker` is that flow in one call, plus the check that the agent really is inside its sandbox before it gets the task.

```sh
orca-sbx-worker --repo name:my-project --agent codex --name fix-login --spec-file /ws/specs/fix-login.md --item 12
```

| Option | |
|---|---|
| `--repo <selector>` | Project of the new workspace: `name:<project>`, `id:<id>` or `path:<path>`. |
| `--name <name>` | Name of the new workspace (letters, digits, `.`, `_`, `-`; at most 64). |
| `--agent claude\|codex` | The only agents that run in a sandbox. |
| `--spec-file <path>` | The task: a regular file of at most 1 MiB (never `-`). |
| `--item <n>`, `--for <message id>` | Passed to `worker-start` to link the worker to your item or question. |
| `--base-branch <ref>`, `--model <id>` | Passed to `worktree create`. |
| `--existing-worktree <selector>` | Start the agent in a workspace that exists (`orca agent launch`) instead of creating one; replaces `--repo`, `--name` and `--base-branch`. |
| `--allow-unsandboxed` | Go on when the project is not sandboxed (see below). Without it the command fails. |

Both the workspace and its terminal are ordinary Orca ones: they show in the sidebar and in `orca worktree ps`, and the workspace is a child of the caller's, like any other. On success stdout has exactly these lines, in this order (everything else goes to stderr):

```
worktree-id: <repo-id>::<path>
worktree-path: <path>
terminal: <handle>
dispatch-id: <id>
sandbox: inside
sandbox-name: orcasbx-<workspace>-<agent>-<hash>
```

**It checks, it does not assume.** After the agent is idle and before it gets the task, the command asks `sbx` whether the sandbox of that workspace is running and whether an agent of this run has joined it (the marker `orca-sbx-run` leaves). If not, it exits with status 3 and removes the workspace it just created: the task was never handed over. The message says what to do: add the project to **Sandboxed projects** in the plugin's settings. `--allow-unsandboxed` is the explicit way to run on the host anyway, and the output then says `sandbox: outside`.

| Exit | Meaning |
|---|---|
| 0 | Started. |
| 1 | Anything else (orca or `sbx` failed, timeout, the agent started as a chat). |
| 2 | Bad arguments, refused before `orca` is called. |
| 3 | The sandbox could not be confirmed and `--allow-unsandboxed` was not given. |
| 4 | The agent stopped at a start-up menu. It prints the screen and **accepts nothing for you**: answer it once by hand (start the agent in that project yourself), then run the command again. The Bypass Permissions notice of Claude does not appear: the kit starts it inside the sandbox with the prompts off. |

Every `orca` and `sbx` call has a timeout (`ORCA_SBX_WORKER_CALL_TIMEOUT`, 60 s; waiting for the prompt `ORCA_SBX_WORKER_IDLE_TIMEOUT`, 1200 s, because the first launch of a workspace creates its sandbox; confirming `ORCA_SBX_WORKER_CONFIRM_TIMEOUT`, 30 s). When something fails half way, it removes only what this run created, by the id `orca` returned (never by pattern), and the plugin removes the sandbox of a removed workspace as always. It never creates or removes a sandbox itself.

### How bots call it

The plugin lives in a folder that changes with its version, so the command is installed as a link in a folder on `PATH`. Nothing is installed on its own; run this once (and again after updating the plugin, which moves the target):

```sh
<plugin folder>/sandbox/orca-sbx-worker install            # links ~/.local/bin/orca-sbx-worker
<plugin folder>/sandbox/orca-sbx-worker install --dir ~/bin
```

`install` only creates or replaces a link of this same command; it refuses to touch anything else. Until you run it, call the command by its path in the plugin folder: for an installed plugin `find ~/.config/orca/plugins -name orca-sbx-worker` prints it; for a development plugin it is the folder you loaded. Bots that cannot rely on `PATH` can use that path.

### Text for the prompts of other bots

Paste this in the instructions of any bot that starts workers:

```text
Starting workers: in a project that is in "Sandboxed projects", start every worker with
`orca-sbx-worker --repo name:<project> --agent <claude|codex> --name <name> --spec-file <file> [--item <n>]`
and never with `orca orchestration worker-start --worktree new-child`, which would run it outside
the sandbox. Check that its output says `sandbox: inside`. If it fails with exit 3, the project is not
sandboxed: ask the owner to add it; do not add --allow-unsandboxed on your own. If it fails with exit 4,
the agent is waiting at a start-up menu: tell the owner, do not answer it for them.
Do not use it for read-only reviews of a project that is not sandboxed, or for work outside projects
(there is no sandbox to enter): start those workers as you would without it.
```

## Use

Create a workspace of a listed project with `claude` or `codex` in a terminal. The first launch creates the sandbox (about 6 s after the image is cached) and runs the agent in it with the same arguments. Removing the workspace removes its `orcasbx-*` sandboxes. The **Sandboxes** panel lists each bot's open sandboxes with RAM, CPU and disk, and lets you set CPUs and memory (`4g`, `512m`) for the sandboxes a bot gets from then on. `sbx` cannot resize an existing sandbox.

### What the agent can reach

- The workspace folder, writable, at the same absolute path; for a git worktree also the repository's common `.git`, writable.
- The plugin's `sandbox/` folder and Orca's agent-hook folders, read-only.
- The network your `sbx` policy allows, plus two host ports opened to that sandbox only for the duration of the agent: Orca's hook port and a per-launch `orca` broker.

### Bypass mode inside the sandbox

Inside the sandbox the agent starts with its permission prompts off, so nobody has to approve commands in the microVM and nobody has to switch bypass on at the host:

- **Claude** gets `--dangerously-skip-permissions` unless it already has it. A new Claude sandbox needs nothing else: `sbx`'s Claude kit already sets `skipDangerousModePermissionPrompt` in the sandbox user's own settings, and a new sandbox starts with "bypass permissions on" and no "Bypass Permissions mode: Yes, I accept" dialog (checked with Claude Code 2.1.337 in a throwaway sandbox). The plugin writes no Claude settings, in the sandbox or on the host.
- **Codex** gets `--dangerously-bypass-approvals-and-sandbox` (once), after removing the options that conflict with it: `-a`/`--ask-for-approval` and `-s`/`--sandbox` in every spelling (`-a x`, `-ax`, `--ask-for-approval x`, `--ask-for-approval=x`, the same for `--sandbox`), `--full-auto` and `--yolo`. Nothing after a bare `--` is touched, and an argument with whitespace (a prompt such as `-s fix it`) is never read as an option. `-c approval_policy=…` style overrides are not removed. `--dangerously-bypass-hook-trust` is added separately, as before, when Orca's hooks are handed over.
- **Only inside the sandbox.** The flags are added by `sandbox/bin/orca-sbx-entry`, which runs inside the microVM after `sbx exec`. The command the plugin hands to the host shell (`shims/<agent> <original command>`) and the one `sbx exec` receives carry Orca's arguments unchanged, and agents that are not sandboxed (other projects, other agents, chat sessions) are not affected.
- **Switch off** with `ORCA_SBX_BYPASS=0` or a file `~/.config/orca-sbx/bypass` whose first line is `0` (the variable wins; `$XDG_CONFIG_HOME` is honoured). Any other value than `0` or `1` stops the launch. Off means the agent runs exactly as Orca started it, prompts included. There is no setting in the plugin's settings page on purpose: adding one changes `orca-plugin.json` and so the approval fingerprint.

What this trades away, plainly: the agent no longer asks before running a command, editing a file or reaching the network. **The microVM is the only security boundary left**, so what it can reach is what an agent can damage or leak:

- **Writable and shared with the host.** The workspace folder (same path) and, for a git worktree, the repository's common `.git`. A bypassed agent can delete or rewrite anything there, including `.git/hooks` and `.git/config`, which run on the host the next time someone uses git in the main checkout. Commit or back up what matters before a long unattended run.
- **Read-only.** The plugin's `sandbox/` folder and Orca's agent-hook folders.
- **Not mounted.** The rest of your home, `~/.ssh`, `~/.claude`, `~/.codex`. Credentials stay in `sbx`'s proxy (`sbx secret`), which injects them into allowed requests (what `sbx` guarantees there is its own matter; treat anything the agent can use as something it can misuse).
- **Network.** Whatever your `sbx` policy allows (see "Outbound network"), plus the two host ports for the hooks and the `orca` broker. With bypass on, the agent may use any allowed host without asking, and may push with the `github` token if you set one: give that token the least rights (see "GitHub from the sandbox"). A stricter `sbx` policy is the way to narrow this; this plugin does not change it.
- **The broker is unaffected.** It stays an allowlist; bypass lets an agent call `orca` without a prompt, not call more of it.

Prefer `ORCA_SBX_BYPASS=0` for repositories you do not trust or sandboxes with a wide network policy.

### Outbound network

`sbx` denies everything not allowed by its policy, and this plugin does not touch that policy. For real work the sandbox usually needs, at least:

- Git hosting: `github.com:443`, `*.github.com` (which covers `api.github.com`), `*.githubusercontent.com`. Git over SSH on port 22 is not covered; see [GitHub from the sandbox](#github-from-the-sandbox).
- Package registries for your stack: `registry.npmjs.org`, `registry.yarnpkg.com`, `pypi.org`, `files.pythonhosted.org`, `crates.io`, `static.crates.io`, `proxy.golang.org`, and so on.
- The model providers, which `sbx` allows for its own agents.

Manage them with `sbx policy allow network <domain>`; the choice of policy is yours.

### The `orca` command inside the sandbox

`orca` in the sandbox is a thin client that sends the call to a broker on the host, which runs the real CLI as that agent. The broker is deliberately narrow:

- Allowed: `orca orchestration send|ask|check|reply|inbox|task-list|task-update|dispatch-show|brief`, `orca worktree current|show|list|ps` and `orca status`.
- Refused: everything else, including `worker-start`, dispatching, `terminal`, `plugin`, `browser`, `computer`, `repo`. A sandboxed agent cannot start or dispatch other workers; the coordinator does that.
- Each subcommand has its own list of accepted flags; any other flag is refused (so are abbreviations, a bare `--`, stray positional arguments, and a value that starts with `--` unless written `--flag=value`). This leaves out `--on`, `--on-client`, `--environment`, `--pairing-code`, `--chat`, `--item`, `--file` and `--terminal`. `--to` is a positive list: leave it out (the call goes to the agent's coordinator) or give `run:<id>` or `dispatch:<id>`; everything else is refused (`bot:…` in any case, chat sessions such as `orca_session_id:…`, `agent-session:…` or `structured-agent-session-…`, terminal handles, `@…` groups, values with newlines or surrounding spaces). `orchestration send --type` is limited to `status`, `worker_done`, `escalation` and `question`. `--report-path` must lie inside the sandbox's writable mounts (checked by location only: the broker does not open it, and it is passed on as the resolved absolute path). `--body-file` and `--note-file` may each be given once.
- `--body-file` and `--note-file` must name a regular file inside the sandbox's writable mounts. The broker opens it without following symbolic links, copies it to a private file and gives `orca` that copy, so swapping a link while the call runs changes nothing. The working directory is handed to `orca` as an open descriptor for the same reason. A file only works if it exists at the same path in the workspace.
- Each call runs at most `timeoutSeconds` (1 to 3600, default 3600; `null` means the default) and the files it names are copied up to 8 MiB in all.
- `orca` runs with a minimal environment: the agent's identity (`ORCA_AGENT_SESSION_ID`, `ORCA_TERMINAL_HANDLE`, ...) and the basics, never `ORCA_ENVIRONMENT`, `ORCA_PAIRING_CODE` or anything else that selects another Orca server. An agent launched against a remote Orca server therefore reaches the local one through the broker, not the remote one. The launcher applies the same rule to the sandbox itself: it passes only a fixed list of `ORCA_*` variables (the agent's identity and what Orca's hooks use) and never `ORCA_ENVIRONMENT`, `ORCA_PAIRING_CODE` or `ORCA_REMOTE_PAIRING`, so the sandbox holds no credential for another Orca server.
- `stdin` is forwarded only when the call contains a literal `-` argument (for example `--spec-file -`). Without it the broker gives the command an empty stdin, so a command that waits for piped input will not get it.

### Lifecycle, locks and cleanup

- Each launch keeps its secrets (the `--env-file`, the broker's port and its file copies) in a private folder under `$XDG_RUNTIME_DIR/orca-sbx/runs/`. The broker dies with its launcher, even on `SIGKILL` (`PR_SET_PDEATHSIG`). Nothing can run after `SIGKILL`, so a killed launch leaves its mode-600 env file and its broker-port rule until the next launch of **any** sandbox, which removes both; if the killed launch was the last agent of its sandbox, that recovery also removes the sandbox's hooks-port rule (the folder lives on tmpfs, so a reboot also clears the files; the network rules are removed by the next launch, not by a reboot). A leftover folder of the sandbox being started must be cleaned or the launch stops; one of another sandbox only prints a warning (and its lock is waited for at most `ORCA_SBX_FOREIGN_LOCK_TIMEOUT`, 5 s), so a broken sandbox cannot block the others. The agent process that `sbx exec` started may keep running inside the microVM, but it can no longer reach the broker.
- `sbx policy ls/rm` failures are never ignored: if the rules of the sandbox cannot be listed, parsed or removed, the launch stops instead of starting with stale rules. Failures while leaving are printed and finished by the next launch.
- One lock per sandbox covers the mount check, the recreation and the agent's registration, so a sandbox cannot be recreated in the gap before an agent that already passed the check registers itself.
- `orca-sbx` deletes a sandbox only with proof that it created it. When it creates one it first writes `${XDG_STATE_HOME:-~/.local/state}/orca-sbx/owned/<name>.creating` (with the template it will use; anything at that path, a dangling link included, counts as pending), then runs `sbx create`, reads the id `sbx` gave it and checks that it mounts this plugin folder, writes the record `<name>` (format 1: three lines, `orca-sbx-record 1`, `id <id>` and `template <ref>` or `default-image`, written as `<name>.new` and moved into place, then read back) and removes the marker. A write that fails, before or after `sbx create`, fails the launch. The record is the only proof. A sandbox with no valid record is **use-only**: it is never deleted, recreated, recorded or removed with its workspace, whatever its name (`orcasbx-…`) or mounts and whatever is at the record path (a bare id written by an earlier version, an empty, truncated or unknown-format file, a directory, a link). That includes sandboxes adopted by earlier versions: a stale plugin mount stops the launch and tells you to run `sbx rm <name>` yourself (this deletes its data), and one that mounts the current plugin folder is used as it is, with a warning when a template is configured. To keep such a sandbox and give it a record, or to finish a creation that was interrupted, run `sandbox/orca-sbx-adopt <name> <default|image-reference>`: it checks that the sandbox exists, mounts this plugin folder and has an id, and records the id and the template you state (it cannot know the template, so state the one it was created with). A pending marker blocks deletion, recreation and removal with the workspace (`orca-sbx-remove` refuses too) until the sandbox is adopted or removed by hand; if the sandbox is gone, removing the workspace cleans the metadata. Deleting a workspace in Orca removes its sandboxes through `sandbox/orca-sbx-remove <name> <id>`: the sandbox's lock, a valid record, no pending marker, the id the worker listed equal to the recorded one and to the current one, and no running agent; a sandbox that fails any of them is kept and the plugin log says why. Every deletion reads the id again immediately before `sbx rm`; since `sbx rm` takes a name only, a sandbox replaced under the same name in the instant between that read and the call cannot be excluded. The build script for templates obeys the same rule for its throwaway sandbox (see "Node and pnpm in the sandbox").
- The `sbx` daemon is shared by every sandbox of the user. Any `sbx` command starts it when it is down, inside the systemd scope of the terminal that ran it, and systemd kills that scope when the terminal closes, taking the daemon and every running agent with it (`failed to inspect exec`). A launch therefore starts the daemon first, as the user service `orca-sbx-sandboxd` (`systemd-run --user`; without systemd it falls back to `sbx daemon start --detach`). Stop it with `systemctl --user stop orca-sbx-sandboxd`. A daemon that something else already started keeps running where it is.
- `sbx policy rm` asks for confirmation unless given `--force`, and administrative calls never read the terminal, so a launch cannot wait for an answer nobody sees. If `sbx` exits with status 125 (it could not run the agent), the launcher says on the terminal that the agent is not running.
- Administrative `sbx` calls (`ls`, `policy`, `rm`, `daemon start`) time out after 60 s (`ORCA_SBX_ADMIN_TIMEOUT`), `sbx create` after 15 minutes (`ORCA_SBX_CREATE_TIMEOUT`); the agent itself (`sbx exec`) never does.

## Security trade-offs

- **The broker is the main door out.** Anything on the allowlist runs on the host with that agent's Orca identity (it can message the coordinator and read task and worktree state). The allowlist is the only guard; the per-launch token only keeps other local processes out.
- **The common `.git` is writable.** A worktree commit needs it, but an agent can also write `.git/hooks/*` or `.git/config`, and that code runs on the host the next time someone uses git in the main checkout. Do not point the plugin at repositories you do not trust.
- **Fail-open.** See the table above; a user who believes everything is isolated may be wrong. Check the panel to see which sandboxes exist.
- **Trusted worker.** The plugin's Node process is not itself sandboxed. Environment values and the broker token travel to the sandbox through a mode-600 `--env-file`, never the command line.
- **Bypass mode is on by default.** The agent inside the sandbox runs without permission prompts (see "Bypass mode inside the sandbox"); the sandbox's mounts and network policy are the only limits.
- **Dependencies.** `--dangerously-skip-permissions` (Claude), `--dangerously-bypass-approvals-and-sandbox`, `--dangerously-bypass-hook-trust` (Codex), the `docker-docklet` process name `sbx` uses for its microVMs and the JSON of `sbx ls/df/policy` are internal details of the tested versions.

## Develop

```sh
orca plugin validate .
orca plugin check .
orca plugin test .          # includes the six shell suites below
bash tests/shims.sh && bash tests/daemon.sh && bash tests/broker.sh && bash tests/launch.sh && bash tests/build.sh && bash tests/worker.sh
```

See [AGENTS.md](AGENTS.md) for the layout and rules and [docs/technical-report.md](docs/technical-report.md) for the findings behind the design. Source and issues: <https://github.com/erxonxi/orca-docker-sandboxes>. MIT licensed (see [LICENSE](LICENSE)).
