// Which Orca bot owns each workspace. The plugin host API does not say (workspace.list and the
// hook events carry no bot), so the worker asks the orca CLI, whose `worktree ps` names it.
import { execFile } from 'node:child_process'

export type WorkspaceBot = { path: string; bot: string | null }

export interface WorkspaceBots {
  list(): Promise<WorkspaceBot[]>
}

const ORCA_TIMEOUT_IN_MS = 5000

export class OrcaCliWorkspaceBots implements WorkspaceBots {
  constructor(private readonly orcaCommand: string) {}

  list(): Promise<WorkspaceBot[]> {
    return new Promise((resolve, reject) => {
      execFile(
        this.orcaCommand,
        ['worktree', 'ps', '--json'],
        { timeout: ORCA_TIMEOUT_IN_MS, maxBuffer: 64 * 1024 * 1024 },
        (error, stdout) => {
          if (error) {
            reject(new Error(`orca worktree ps failed: ${error.message}`))
            return
          }
          resolve(workspaceBotsIn(stdout))
        }
      )
    })
  }
}

function workspaceBotsIn(output: string): WorkspaceBot[] {
  const parsed = JSON.parse(output) as { result?: { worktrees?: unknown[] }; worktrees?: unknown[] }
  const rows = (parsed.result?.worktrees ?? parsed.worktrees ?? []) as { path: string; bot?: string | null }[]
  return rows.map((row) => ({ path: row.path, bot: row.bot ?? null }))
}

export function botOf(workspaces: WorkspaceBot[], path: string): string | null {
  return workspaces.find((workspace) => workspace.path === path)?.bot ?? null
}
