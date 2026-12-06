// What the Sandboxes panel shows: each bot's size and what its open sandboxes use, plus totals and the sandboxed projects.
import { botOf, type WorkspaceBot } from './bots'
import { sizeOf, type BotSizes } from './bot-sizes'
import type { SandboxSummary } from './sandboxes'

export const NO_BOT = '(no bot)'

export type Usage = { sandboxes: number; running: number; residentMemoryBytes: number; cpuPercent: number; diskBytes: number }
export type BotUsage = Usage & { bot: string; cpus: number | null; memory: string | null }
export type SandboxUsage = SandboxSummary & { bot: string }
export type UsageReport = { bots: BotUsage[]; sandboxes: SandboxUsage[]; total: Usage; projects: string[] }

export function usageReport(sandboxes: SandboxSummary[], workspaces: WorkspaceBot[], sizes: BotSizes, projects: string[]): UsageReport {
  const owned = sandboxes.map((sandbox) => ({ ...sandbox, bot: botOf(workspaces, sandbox.workspaces[0] ?? '') ?? NO_BOT }))
  const bots = knownBots(workspaces, sizes, owned).map((bot) => ({
    bot,
    ...sizeOf(sizes, bot),
    ...usageOf(owned.filter((sandbox) => sandbox.bot === bot))
  }))
  return { bots, sandboxes: owned, total: usageOf(owned), projects }
}

function knownBots(workspaces: WorkspaceBot[], sizes: BotSizes, sandboxes: SandboxUsage[]): string[] {
  const named = workspaces.map((workspace) => workspace.bot).filter((bot): bot is string => bot !== null)
  return [...new Set([...named, ...Object.keys(sizes), ...sandboxes.map((sandbox) => sandbox.bot)])].sort()
}

function usageOf(sandboxes: SandboxSummary[]): Usage {
  return {
    sandboxes: sandboxes.length,
    running: sandboxes.filter((sandbox) => sandbox.status === 'running').length,
    residentMemoryBytes: sum(sandboxes.map((sandbox) => sandbox.residentMemoryBytes)),
    cpuPercent: sum(sandboxes.map((sandbox) => sandbox.cpuPercent)),
    diskBytes: sum(sandboxes.map((sandbox) => sandbox.diskBytes))
  }
}

function sum(values: (number | null)[]): number {
  return values.reduce<number>((total, value) => total + (value ?? 0), 0)
}
