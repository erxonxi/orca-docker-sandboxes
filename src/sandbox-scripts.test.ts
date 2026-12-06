import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { assert, test } from 'orca/testing'
import { sandboxNameFor } from './sandboxed-launch.js'

for (const script of ['shims', 'daemon', 'broker', 'launch', 'build', 'worker']) {
  test(`runs the ${script} shell checks`, () => {
    const path = fileURLToPath(new URL(`../tests/${script}.sh`, import.meta.url))
    execFileSync('bash', [path], { timeout: 180_000, stdio: 'pipe' })
  })
}

// orca-sbx-worker looks for the sandbox of a workspace by the name the launch hook gives it, so
// the bash copy of sandboxNameFor must not drift from the TypeScript one.
test('orca-sbx-worker names sandboxes like the launch hook', () => {
  const script = readFileSync(fileURLToPath(new URL('../sandbox/orca-sbx-worker', import.meta.url)), 'utf8')
  const definition = /^sandbox_name_for\(\) \{[^\n]*\n[\s\S]*?\n\}$/m.exec(script)?.[0]
  assert.ok(definition)
  const paths = [
    '/ws/my-project/feature',
    '/ws/my-project/feature/',
    '/ws/My Project/Fix #12 (Urgent)!!',
    '/ws/a-very-long-workspace-folder-name-that-goes-on-and-on/x',
    '/ws/a-very-long-workspace-folder-name-that-goes-on-and-on',
    '/ws/---',
    '/'
  ]
  for (const agent of ['claude', 'codex'] as const) {
    for (const path of paths) {
      const fromBash = execFileSync('bash', ['-c', `${definition}\nsandbox_name_for "$1" "$2"`, 'bash', path, agent], {
        encoding: 'utf8'
      }).trim()
      assert.equal(fromBash, sandboxNameFor(path, agent))
    }
  }
})
