import { defineCheck } from 'orca/testing'
import { demoUsage } from './demo-usage'

export default defineCheck({
  empty: { requests: { 'sandboxes.usage': { bots: [], sandboxes: [], total: { sandboxes: 0, running: 0, residentMemoryBytes: 0, cpuPercent: 0, diskBytes: 0 }, projects: [] } } },
  demo: { requests: { 'sandboxes.usage': demoUsage } }
})
