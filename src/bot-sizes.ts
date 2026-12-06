// The sandbox size each bot gets (`sbx create --cpus --memory`), kept in the plugin's storage.
// A size applies when a sandbox is created; existing sandboxes keep theirs.
import type { StorageApi } from 'orca/worker'

export type BotSize = { cpus: number | null; memory: string | null }
export type BotSizes = Record<string, BotSize>

const STORAGE_KEY = 'botSizes'
const MEMORY_PATTERN = /^\d+(\.\d+)?[kmgt]?$/i
const UNSIZED: BotSize = { cpus: null, memory: null }

export class InvalidBotSizeError extends Error {
  constructor(reason: string) {
    super(`invalid sandbox size: ${reason}`)
    this.name = 'InvalidBotSizeError'
  }
}

export function botSize(request: { cpus: string; memory: string }): BotSize {
  const cpus = request.cpus.trim()
  const memory = request.memory.trim()
  if (cpus !== '' && !/^[1-9]\d*$/.test(cpus)) throw new InvalidBotSizeError(`cpus "${cpus}" is not a positive integer`)
  if (memory !== '' && !MEMORY_PATTERN.test(memory)) throw new InvalidBotSizeError(`memory "${memory}" is not like 4g or 512m`)
  return { cpus: cpus === '' ? null : Number(cpus), memory: memory === '' ? null : memory.toLowerCase() }
}

export async function readBotSizes(storage: StorageApi): Promise<BotSizes> {
  return ((await storage.get(STORAGE_KEY)) ?? {}) as BotSizes
}

export async function saveBotSize(storage: StorageApi, bot: string, size: BotSize): Promise<void> {
  const sizes = await readBotSizes(storage)
  const isUnsized = size.cpus === null && size.memory === null
  const { [bot]: _previous, ...others } = sizes
  await storage.set(STORAGE_KEY, isUnsized ? others : { ...others, [bot]: size })
}

export function sizeOf(sizes: BotSizes, bot: string | null): BotSize {
  return (bot && sizes[bot]) || UNSIZED
}

/** What orca-sbx-ensure reads to size a new sandbox. */
export function sizeEnvironment(size: BotSize): Record<string, string> {
  return {
    ...(size.cpus === null ? {} : { SBX_WORKSPACE_CPUS: String(size.cpus) }),
    ...(size.memory === null ? {} : { SBX_WORKSPACE_MEMORY: size.memory })
  }
}
