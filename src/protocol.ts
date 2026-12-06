// The panel <-> worker contract, declared once: src/panel.tsx and src/worker.ts both read it.
import type { UsageReport } from './sandbox-usage'

declare module 'orca' {
  interface PluginRequests {
    /** Each bot's sandbox size and what the sandboxes this plugin created use, by bot and in total. */
    'sandboxes.usage': { output: UsageReport }
    /** Sets the size new sandboxes of a bot get; empty fields fall back to sbx's defaults. */
    'bots.resize': { input: { bot: string; cpus: string; memory: string }; output: { ok: true } }
  }
}
