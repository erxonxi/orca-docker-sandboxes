// Pure rules: which launches go into a sandbox, how the sandbox is named, how the command changes.
import { createHash } from 'node:crypto'

export const SANDBOXED_AGENTS = ['claude', 'codex'] as const
export type SandboxedAgent = (typeof SANDBOXED_AGENTS)[number]

const SANDBOX_NAME_PREFIX = 'orcasbx'
const MAX_WORKSPACE_PART_LENGTH = 30
const HASH_LENGTH = 10

export function isSandboxedAgent(agent: string): agent is SandboxedAgent {
  return (SANDBOXED_AGENTS as readonly string[]).includes(agent)
}

export function parseProjects(setting: string): string[] {
  return setting
    .split(',')
    .map((project) => project.trim())
    .filter((project) => project.length > 0)
}

export function isSandboxedProject(
  projects: readonly string[],
  project: { id?: string | null; name?: string | null }
): boolean {
  return projects.some((selected) => selected === project.id || selected === project.name)
}

/**
 * One sandbox per workspace folder and agent, because each sbx kit carries only its own agent.
 * The hash keeps two folders with the same name apart.
 */
export function sandboxNameFor(workspacePath: string, agent: SandboxedAgent): string {
  const folder = workspacePath.replace(/\/+$/, '').split('/').pop() ?? 'workspace'
  const readable = folder
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, MAX_WORKSPACE_PART_LENGTH)
    .replace(/-+$/, '')
  return `${SANDBOX_NAME_PREFIX}-${readable || 'workspace'}-${agent}-${pathHash(workspacePath)}`
}

export function isOwnSandboxName(name: string): boolean {
  return name.startsWith(`${SANDBOX_NAME_PREFIX}-`)
}

/** The shell parses the original command's arguments once, as arguments to the named shim. */
export function sandboxedCommand(command: string, shim: string): string {
  return `${shellQuote(shim)} ${command.trimStart()}`
}

export function isSandboxedCommand(command: string, shim: string): boolean {
  const prefix = shellQuote(shim)
  const trimmed = command.trimStart()
  return trimmed.startsWith(prefix) && /^($|\s)/.test(trimmed.slice(prefix.length))
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`
}

function pathHash(workspacePath: string): string {
  return createHash('sha256').update(workspacePath).digest('hex').slice(0, HASH_LENGTH)
}
