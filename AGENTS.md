# AGENTS.md

orca-sbx is an Orca plugin (plugin id `sbx-workspaces`, repository `https://github.com/erxonxi/orca-docker-sandboxes`): the repository root is the plugin. It runs `claude` and `codex` terminal agents inside Docker Sandboxes (`sbx`). Linux-only in v0.1.0.

## Verification

Run all of it before saying a change works; each command must exit 0.

```sh
orca plugin validate . && orca plugin check . && orca plugin test .   # test also runs the six shell suites
bash tests/shims.sh && bash tests/daemon.sh && bash tests/broker.sh && bash tests/launch.sh && bash tests/build.sh && bash tests/worker.sh
uvx --from shellcheck-py shellcheck -x -P SCRIPTDIR sandbox/orca-sbx-run sandbox/orca-sbx-ensure sandbox/orca-sbx-remove sandbox/orca-sbx-adopt sandbox/orca-sbx-worker sandbox/orca-sbx-common.sh sandbox/bin/orca-sbx-entry sandbox/shims/* tests/*.sh templates/node/build
python3 -m py_compile sandbox/*.py sandbox/bin/orca
```

`orca plugin types .` writes the ignored `.orca/types/`. CI (`.github/workflows/ci.yml`) runs shellcheck (pinned to shellcheck-py 0.11.0.1: the runner's own 0.9.0 reports info-level findings), the six shell suites and `py_compile`. It does not run `orca plugin validate/check/test`: the Orca CLI ships with the desktop app and cannot be installed on a runner, so run those locally.

## Layout

- `orca-plugin.json`: manifest. `src/worker.ts` is the worker (hook `agent.launch.before`, event `workspace.removed`, panel requests); `src/panel.tsx` is the panel; `src/protocol.ts` declares their contract.
- `src/sandboxed-launch.ts`: pure rules (which launches, sandbox names, command rewriting). `src/sandboxes.ts` (it deletes through `orca-sbx-remove`, never `sbx rm` directly) and `src/bots.ts` are the only doors to `sbx` and to the `orca` CLI; tests replace them.
- `sandbox/`: host scripts (`orca-sbx-run`, `orca-sbx-ensure`, `orca-sbx-remove`, `orca-sbx-adopt`, `orca-sbx-worker` (the one command bots call to start a worker inside a sandbox: it only starts and checks, it never creates or removes a sandbox; it removes only the workspace or terminal its own run created), `orca-broker.py`, helpers) and in-sandbox scripts (`bin/`, mounted read-only at `/opt/orca-sbx`). `sandbox/shims/<agent>` keep the process name `claude`/`codex` so Orca recognises the agent; their `#!/bin/bash` is deliberate (through `env` the process would be named `bash`).
- `templates/node/`: Dockerfile and `build` script for the Node + pnpm template (README, "Node and pnpm in the sandbox"). `orca-sbx-ensure` reads the configured template (`configured_template` in `orca-sbx-common.sh`) and the template is part of the ownership record `owned/<name>` (format 1, in `orca-sbx-common.sh`: `write_record`, `read_record`). Before `sbx create` only the pending marker `owned/<name>.creating` (with the template) is written; the record is written after `sbx create`, once the id is known, and the marker is removed last; `orca-sbx-entry` adds the GitHub SSH to HTTPS rewrite.
- `tests/*.sh`: shell suites against fake `sbx`/`orca`; each creates its fixture with `mktemp -d` and removes it.
- `docs/technical-report.md`: findings and history; update it when behaviour changes.

## Rules

- Everything public is English: code, UI text, tests, docs, commit messages.
- Keep personal data out: no real names, paths, project or bot names, emails. Use `my-bot`, `alice`, `/ws/my-project`.
- The broker is an allowlist. Adding a subcommand to `ALLOWED` in `sandbox/orca-broker.py` needs a refusal test next to it in `tests/broker.sh`; never allow `worker-start`, dispatching, `terminal`, `plugin`, `--environment` or `--pairing-code`.
- Never delete (or recreate) a sandbox without a prior, recorded proof that this plugin or this run created it: a name prefix or a matching mount is not proof. Unsure: stop with a clear message and delete nothing. A sandbox without a valid record in format 1 (including a bare id from an earlier version) is use-only; `orca-sbx-adopt` is the explicit way to record one, and a pending `.creating` marker blocks every deletion. `templates/node/build` removes only its own throwaway sandbox (unique name, free before the creation, id read right after it and checked again before removing).
- Secrets never go on a command line or in the repo: pass them with `sbx exec --env-file` (mode 600, removed on exit).
- Changing the manifest changes the approval fingerprint: report the new one (`orca plugin inspect .`) in the PR.
- Timeouts on every `sbx`/`orca` call; scripts must work with bash 4.4 under `set -euo pipefail`.

## Limits for agents

- Do not read, print or copy credentials (`~/.claude`, `~/.codex`, `sbx secret` values; `sbx secret ls` only).
- Do not load or approve the plugin in Orca (`orca plugin dev load/enable --approve`) or change Orca settings, `~/.ssh/config` or the global `sbx` network policy: that is the owner's decision.
- Create sandboxes only for tests, name them `orcasbx-*`, and remove only your own. Never touch other sandboxes or worktrees. No `pkill -f`; no deletions by pattern.
- Temporary files go in a `mktemp -d` directory, never inside the repository.
- Do not commit, push or merge unless asked.
