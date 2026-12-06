import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { test } from 'orca/testing'

for (const script of ['shims', 'daemon', 'broker', 'launch', 'build']) {
  test(`runs the ${script} shell checks`, () => {
    const path = fileURLToPath(new URL(`../tests/${script}.sh`, import.meta.url))
    execFileSync('bash', [path], { timeout: 180_000, stdio: 'pipe' })
  })
}
