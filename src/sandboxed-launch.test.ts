import { assert, test } from 'orca/testing'
import { isSandboxedProject, parseProjects, sandboxedCommand, sandboxNameFor } from './sandboxed-launch'

test('names a sandbox after its workspace folder and agent, apart from a same-named folder elsewhere', () => {
  const name = sandboxNameFor('/srv/alice/orca/workspaces/my-project/Feature Branch', 'claude')
  assert.match(name, /^orcasbx-feature-branch-claude-[0-9a-f]{10}$/)
  assert.notEqual(sandboxNameFor('/srv/alice/other/Feature Branch', 'claude'), name)
  assert.notEqual(sandboxNameFor('/srv/alice/orca/workspaces/my-project/Feature Branch', 'codex'), name)
  assert.equal(sandboxNameFor('/srv/alice/orca/workspaces/my-project/Feature Branch', 'claude'), name)
})

test('quotes the plugin path and leaves shell arguments intact for the shim', () => {
  const original = `'/host path/claude' --resume 'a b'`
  assert.equal(sandboxedCommand(original, "/Alice's plugins/shims/claude"),
    `'/Alice'\\''s plugins/shims/claude' ${original}`)
})

test('passes leading assignments to the sandbox entry', () => {
  assert.equal(sandboxedCommand('FOO=1 claude', '/shims/claude'), "'/shims/claude' FOO=1 claude")
})

test('adds no bypass flag to the command: only the entry script inside the sandbox does', () => {
  for (const original of ['claude --resume', 'codex -a on-request -s read-only', 'codex --full-auto']) {
    const command = sandboxedCommand(original, '/shims/agent')
    assert.equal(command, `'/shims/agent' ${original}`)
    assert.ok(!command.includes('dangerously'))
  }
})

test('selects projects by name or id from the comma-separated setting', () => {
  const projects = parseProjects(' orca-sbx , 76e0 ,')
  assert.ok(isSandboxedProject(projects, { name: 'orca-sbx', id: 'zzz' }))
  assert.ok(isSandboxedProject(projects, { name: 'renamed', id: '76e0' }))
  assert.ok(!isSandboxedProject(projects, { name: 'other-project', id: 'f0' }))
})
