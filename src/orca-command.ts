// Where the worker finds the `orca` CLI. Orca's worker PATH lacks the CLI shim a terminal has.
import { existsSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const SHIM_DIRECTORY = 'linux-orca-cli-shim'

export type OrcaCommandSources = {
  env: Record<string, string | undefined>
  home: string
  exists: (path: string) => boolean
}

/** ORCA_CLI_COMMAND first, then the shim in Orca's data folder, then the usual folder, then whatever `orca` is on PATH. */
export function orcaCommand(
  sources: OrcaCommandSources = { env: process.env, home: homedir(), exists: existsSync }
): string {
  if (sources.env.ORCA_CLI_COMMAND) return sources.env.ORCA_CLI_COMMAND
  const dataFolders = [sources.env.ORCA_USER_DATA_PATH, join(sources.home, '.config', 'orca')]
  const shims = dataFolders.filter((folder): folder is string => !!folder).map((folder) => join(folder, SHIM_DIRECTORY, 'orca'))
  return shims.find((shim) => sources.exists(shim)) ?? 'orca'
}
