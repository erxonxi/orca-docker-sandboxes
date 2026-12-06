// Puts the agents of the chosen projects inside one Docker Sandbox per workspace.
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import type { OrcaWorkerApi } from 'orca/worker'
import { isSameFolder } from './canonical-path'
import { orcaCommand } from './orca-command'
import { botOf, OrcaCliWorkspaceBots, type WorkspaceBots } from './bots'
import { botSize, readBotSizes, saveBotSize, sizeEnvironment, sizeOf } from './bot-sizes'
import { usageReport } from './sandbox-usage'
import { SbxCliSandboxes, type Sandboxes } from './sandboxes'
import {
  isOwnSandboxName,
  isSandboxedAgent,
  isSandboxedCommand,
  isSandboxedProject,
  parseProjects,
  sandboxedCommand,
  sandboxNameFor
} from './sandboxed-launch'

type Workspace = { id: string; path: string; project?: string | null; projectId?: string | null; hostId: string | null }

export type Collaborators = { sandboxes: Sandboxes; workspaceBots: WorkspaceBots; scriptsDirectory: string }

export function createActivate({ sandboxes, workspaceBots, scriptsDirectory }: Collaborators) {
  return function activate(orca: OrcaWorkerApi): void {
    async function sizeEnvironmentFor(path: string): Promise<Record<string, string>> {
      const bot = await workspaceBots.list().then(
        (workspaces) => botOf(workspaces, path),
        (error: Error) => {
          orca.log(`cannot tell the bot of ${path}: ${error.message}`)
          return null
        }
      )
      return sizeEnvironment(sizeOf(await readBotSizes(orca.storage), bot))
    }

    orca.hooks.on('agent.launch.before', async (event, next) => {
      if (!isSandboxedAgent(event.agent)) return next(event)
      const shim = join(scriptsDirectory, 'shims', event.agent)
      if (isSandboxedCommand(event.command, shim)) return next(event)
      const workspace = await sandboxedWorkspace(orca, event.workspaceId)
      if (!workspace) return next(event)
      const sandbox = sandboxNameFor(workspace.path, event.agent)
      orca.log(`running ${event.agent} of ${workspace.path} in sandbox ${sandbox}`)
      return next({
        ...event,
        command: sandboxedCommand(event.command, shim),
        env: { ...event.env, ...(await sizeEnvironmentFor(workspace.path)), SBX_WORKSPACE_SANDBOX: sandbox }
      })
    })

    orca.events.on('workspace.removed', async (event) => {
      const own = (await sandboxes.list()).filter((sandbox) => isOwnSandboxName(sandbox.name) && sandbox.workspaces[0])
      const ofWorkspace = []
      for (const sandbox of own) {
        if (await isSameFolder(sandbox.workspaces[0], event.path)) ofWorkspace.push(sandbox)
      }
      for (const sandbox of ofWorkspace) {
        if (!sandbox.id) {
          orca.log(`sandbox ${sandbox.name} of ${event.path} was not removed: sbx did not report its id`)
          continue
        }
        orca.log(`removing sandbox ${sandbox.name} (${sandbox.id}) of ${event.path}`)
        // A refusal (no record of orca-sbx creating it, another id, agents still running) leaves the sandbox alone.
        await sandboxes.remove(sandbox.name, sandbox.id).catch((error: Error) => {
          orca.log(`sandbox ${sandbox.name} of ${event.path} was not removed: ${error.message}`)
        })
      }
    })

    orca.panels.handle('sandboxes.usage', async () => {
      const [all, workspaces, sizes, projects] = await Promise.all([
        sandboxes.list(),
        workspaceBots.list(),
        readBotSizes(orca.storage),
        configuredProjects(orca)
      ])
      return usageReport(all.filter((sandbox) => isOwnSandboxName(sandbox.name)), workspaces, sizes, projects)
    })

    configuredProjects(orca).then((projects) => {
      if (projects.length === 0) orca.log(NO_PROJECTS_MESSAGE)
    }, () => undefined)

    orca.panels.handle('bots.resize', async (request) => {
      await saveBotSize(orca.storage, request.bot, botSize(request))
      return { ok: true as const }
    })
  }
}

async function sandboxedWorkspace(orca: OrcaWorkerApi, workspaceId: string | null): Promise<Workspace | undefined> {
  if (!workspaceId) return undefined
  const { workspaces } = await orca.host.call('workspace.list')
  const workspace = workspaces.find((row) => row.id === workspaceId || workspaceId.endsWith(`::${row.path}`))
  if (!workspace || !isLocal(workspace)) return undefined
  const projects = await configuredProjects(orca)
  if (!isSandboxedProject(projects, { id: workspace.projectId, name: workspace.project })) return undefined
  return workspace
}

export const NO_PROJECTS_MESSAGE = 'no projects are sandboxed: set "Sandboxed projects" in the plugin settings to project names or ids'

async function configuredProjects(orca: OrcaWorkerApi): Promise<string[]> {
  return parseProjects(String((await orca.settings.get('projects')) ?? ''))
}

/** Workers run on the desktop: SSH, WSL and remote runtime workspaces keep their launch. */
function isLocal(workspace: Workspace): boolean {
  const onThisHost = workspace.hostId === null || workspace.hostId === 'local'
  return onThisHost && !/^(\\\\wsl(\.localhost|\$)\\|\/\/wsl\.localhost\/)/i.test(workspace.path)
}

function scriptsDirectoryOfThisPlugin(): string {
  return join(dirname(fileURLToPath(import.meta.url)), '..', 'sandbox')
}

export default function activate(orca: OrcaWorkerApi): void {
  const scriptsDirectory = scriptsDirectoryOfThisPlugin()
  createActivate({
    sandboxes: new SbxCliSandboxes(scriptsDirectory),
    workspaceBots: new OrcaCliWorkspaceBots(orcaCommand()),
    scriptsDirectory
  })(orca)
}
