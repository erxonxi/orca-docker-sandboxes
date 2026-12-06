// The worker's only door to Docker Sandboxes. Tests replace it; Orca gets SbxCliSandboxes.
import { execFile } from 'node:child_process'
import { join } from 'node:path'

export type SandboxSummary = {
  name: string
  /** The id sbx gave this generation of the sandbox; null if sbx did not report one. */
  id: string | null
  status: string
  workspaces: string[]
  cpus: number | null
  memoryMib: number | null
  /** The sandbox's own writable disk; the shared image is not counted. */
  diskBytes: number | null
  /** Memory and CPU its microVM uses on the host now; null while it is stopped. */
  residentMemoryBytes: number | null
  cpuPercent: number | null
}

export interface Sandboxes {
  /**
   * Removes the sandbox if orca-sbx recorded creating it, it still has the id the caller saw and no
   * agent runs in it; rejects, with the reason, if not. `sbx rm` takes a name only, so the id is
   * checked by the script immediately before, not atomically with, the removal.
   */
  remove(name: string, expectedId: string): Promise<void>
  list(): Promise<SandboxSummary[]>
}

const QUERY_TIMEOUT_IN_MS = 15 * 1000
// The script waits up to 30 s for the sandbox's lock, then `sbx rm` gets up to 60 s.
const REMOVE_TIMEOUT_IN_MS = 150 * 1000
const BYTES_PER_KIB = 1024

type SbxRow = { name: string; id?: string; status: string; workspaces?: string[]; cpus?: number; memory_mib?: number }
type SbxContainer = { id: string; name: string; size?: number }
type HostProcess = { residentMemoryBytes: number; cpuPercent: number }

export class SbxCliSandboxes implements Sandboxes {
  /** `scriptsDirectory` holds orca-sbx-remove, which takes the sandbox's lock and checks who created it. */
  constructor(private readonly scriptsDirectory: string) {}

  async remove(name: string, expectedId: string): Promise<void> {
    await run(join(this.scriptsDirectory, 'orca-sbx-remove'), [name, expectedId], REMOVE_TIMEOUT_IN_MS)
  }

  async list(): Promise<SandboxSummary[]> {
    const [rows, containers, processes] = await Promise.all([this.rows(), this.containers(), this.microVmProcesses()])
    return rows.map((row) => {
      const container = containers.find((candidate) => candidate.name === row.name)
      const process = container ? processes.get(container.id) : undefined
      return {
        name: row.name,
        id: row.id ?? null,
        status: row.status,
        workspaces: row.workspaces ?? [],
        cpus: row.cpus ?? null,
        memoryMib: row.memory_mib ?? null,
        diskBytes: container?.size ?? null,
        residentMemoryBytes: process?.residentMemoryBytes ?? null,
        cpuPercent: process?.cpuPercent ?? null
      }
    })
  }

  private async rows(): Promise<SbxRow[]> {
    return JSON.parse((await run('sbx', ['ls', '--json'])) || '[]') as SbxRow[]
  }

  private async containers(): Promise<SbxContainer[]> {
    const usage = JSON.parse((await run('sbx', ['df', '-v', '--json'])) || '{}') as { containers?: SbxContainer[] }
    return usage.containers ?? []
  }

  /** Each running sandbox is a docker-docklet process on the host, started with `-id <container id>`. */
  private async microVmProcesses(): Promise<Map<string, HostProcess>> {
    const output = await run('ps', ['-eo', 'rss=,pcpu=,args='])
    const processes = new Map<string, HostProcess>()
    for (const line of output.split('\n')) {
      const match = /^\s*(\d+)\s+([\d.]+)\s+\S*docker-docklet\s.*-id\s+([0-9a-f]+)/.exec(line)
      if (match) processes.set(match[3], { residentMemoryBytes: Number(match[1]) * BYTES_PER_KIB, cpuPercent: Number(match[2]) })
    }
    return processes
  }
}

function run(file: string, args: string[], timeout = QUERY_TIMEOUT_IN_MS): Promise<string> {
  return new Promise((resolve, reject) => {
    execFile(
      file,
      args,
      { timeout, maxBuffer: 16 * 1024 * 1024 },
      (error, stdout, stderr) => {
        if (error) {
          reject(new Error(`${file} ${args.join(' ')} failed: ${stderr || error.message}`))
          return
        }
        resolve(stdout)
      }
    )
  })
}
