import type { UsageReport } from './sandbox-usage'

const MIB = 1024 * 1024

/** Made-up usage for the panel's checks and screenshots: three bots, three sandboxes. */
export const demoUsage: UsageReport = {
  bots: [
    { bot: 'docs-bot', cpus: null, memory: null, sandboxes: 0, running: 0, residentMemoryBytes: 0, cpuPercent: 0, diskBytes: 0 },
    { bot: 'my-bot', cpus: 2, memory: '4g', sandboxes: 2, running: 2, residentMemoryBytes: 2600 * MIB, cpuPercent: 35, diskBytes: 180 * MIB },
    { bot: 'review-bot', cpus: 4, memory: '8g', sandboxes: 1, running: 0, residentMemoryBytes: 0, cpuPercent: 0, diskBytes: 95 * MIB }
  ],
  sandboxes: [
    { name: 'orcasbx-feature-a-claude-3f9a1c0b7d', bot: 'my-bot', status: 'running', workspaces: ['/ws/my-project/feature-a'], cpus: 2, memoryMib: 4096, diskBytes: 90 * MIB, residentMemoryBytes: 1300 * MIB, cpuPercent: 20 },
    { name: 'orcasbx-feature-b-codex-81c0de42a9', bot: 'my-bot', status: 'running', workspaces: ['/ws/my-project/feature-b'], cpus: 2, memoryMib: 4096, diskBytes: 90 * MIB, residentMemoryBytes: 1300 * MIB, cpuPercent: 15 },
    { name: 'orcasbx-qa-claude-7b22e4d0f1', bot: 'review-bot', status: 'stopped', workspaces: ['/ws/my-project/qa'], cpus: 4, memoryMib: 8192, diskBytes: 95 * MIB, residentMemoryBytes: null, cpuPercent: null }
  ],
  total: { sandboxes: 3, running: 2, residentMemoryBytes: 2600 * MIB, cpuPercent: 35, diskBytes: 275 * MIB },
  projects: ['my-project']
}
