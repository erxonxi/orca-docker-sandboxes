import { assert, mockHost, mountWorker, test } from 'orca/testing'
import type { WorkspaceBot, WorkspaceBots } from './bots'
import type { Sandboxes, SandboxSummary } from './sandboxes'
import { sandboxNameFor } from './sandboxed-launch'
import { createActivate } from './worker'

const SCRIPTS = '/plugins/sbx-workspaces/sandbox'

class InMemorySandboxes implements Sandboxes {
  readonly existing: SandboxSummary[] = []
  /** Sandboxes orca-sbx-remove would refuse to remove, with its reason. */
  readonly refused = new Map<string, string>()
  /** The ids it was asked to remove, by name. */
  readonly removedIds = new Map<string, string>()
  /** Names whose id changes after the worker listed them, as if replaced under the same name. */
  readonly replaced = new Set<string>()
  async remove(name: string, expectedId: string): Promise<void> {
    const reason = this.refused.get(name)
    if (reason) throw new Error(reason)
    if (this.replaced.has(name)) throw new Error(`sandbox ${name} is not the one that was listed: its id changed`)
    this.removedIds.set(name, expectedId)
    this.existing.splice(this.existing.findIndex((sandbox) => sandbox.name === name), 1)
  }
  async list(): Promise<SandboxSummary[]> {
    return [...this.existing]
  }
}

class InMemoryWorkspaceBots implements WorkspaceBots {
  constructor(private readonly workspaces: WorkspaceBot[]) {}
  async list(): Promise<WorkspaceBot[]> {
    return this.workspaces
  }
}

function sandboxMother(overrides: Partial<SandboxSummary>): SandboxSummary {
  return {
    name: 'orcasbx-ws-000000',
    id: 'id-1',
    status: 'running',
    workspaces: ['/ws'],
    cpus: 4,
    memoryMib: 4096,
    diskBytes: 1000,
    residentMemoryBytes: 2000,
    cpuPercent: 10,
    ...overrides
  }
}

const sandboxedWorkspace = { id: 'repo-mine::/ws/my-project/feature-a', kind: 'worktree', name: 'feature-a', project: 'my-project', projectId: 'repo-mine', path: '/ws/my-project/feature-a', branch: 'feature-a', hostId: 'local' }
const otherWorkspace = { id: 'repo-other::/ws/other-project/crab', kind: 'worktree', name: 'crab', project: 'other-project', projectId: 'repo-other', path: '/ws/other-project/crab', branch: 'crab', hostId: 'local' }
const bots = [
  { path: sandboxedWorkspace.path, bot: 'my-bot' },
  { path: '/ws/my-project/feature-b', bot: 'review-bot' },
  { path: otherWorkspace.path, bot: 'my-bot' }
]

async function mount(sandboxes: Sandboxes, storage: Record<string, unknown> = {}) {
  const host = mockHost({
    results: { 'workspace.list': { workspaces: [sandboxedWorkspace, otherWorkspace], truncated: false } },
    settings: { projects: 'my-project' },
    storage: storage as never
  })
  const activate = createActivate({ sandboxes, workspaceBots: new InMemoryWorkspaceBots(bots), scriptsDirectory: SCRIPTS })
  return mountWorker({ default: activate }, { host })
}

function launch(agent: string, workspaceId: string) {
  return { agent, workspaceId, workspaceKind: 'worktree' as const, command: `${agent} --verbose`, env: {} }
}

for (const agent of ['claude', 'codex'] as const) {
  test(`launches ${agent} through its named shim, once, in its own sandbox`, async () => {
    const worker = await mount(new InMemorySandboxes())
    const event = { ...launch(agent, sandboxedWorkspace.id), env: { LANG: 'en_US.UTF-8' } }
    const decision = await worker.hooks.fire('agent.launch.before', event)
    assert.equal(decision.kind, 'continue')
    if (decision.kind !== 'continue') return
    assert.equal(decision.event.command, `'${SCRIPTS}/shims/${agent}' ${agent} --verbose`)
    assert.deepEqual(decision.event.env, {
      LANG: 'en_US.UTF-8',
      SBX_WORKSPACE_SANDBOX: sandboxNameFor(sandboxedWorkspace.path, agent)
    })
    assert.deepEqual(await worker.hooks.fire('agent.launch.before', decision.event), decision)
  })
}

test('leaves the agents of other projects on the host', async () => {
  const worker = await mount(new InMemorySandboxes())
  const decision = await worker.hooks.fire('agent.launch.before', launch('claude', otherWorkspace.id))
  assert.deepEqual(decision, { kind: 'continue', event: launch('claude', otherWorkspace.id) })
})

test('leaves agents it does not sandbox on the host', async () => {
  const worker = await mount(new InMemorySandboxes())
  const decision = await worker.hooks.fire('agent.launch.before', launch('opencode', sandboxedWorkspace.id))
  assert.deepEqual(decision, { kind: 'continue', event: launch('opencode', sandboxedWorkspace.id) })
})

test('removes every sandbox of a workspace with it and leaves the rest', async () => {
  const sandboxes = new InMemorySandboxes()
  sandboxes.existing.push(
    sandboxMother({ name: sandboxNameFor(sandboxedWorkspace.path, 'claude'), workspaces: [sandboxedWorkspace.path] }),
    sandboxMother({ name: sandboxNameFor(sandboxedWorkspace.path, 'codex'), workspaces: [sandboxedWorkspace.path] }),
    sandboxMother({ name: 'someone-elses-sandbox', workspaces: [sandboxedWorkspace.path] }),
    sandboxMother({ name: sandboxNameFor('/ws/my-project/feature-b', 'claude'), workspaces: ['/ws/my-project/feature-b'] })
  )
  const worker = await mount(sandboxes)

  await worker.emit('workspace.removed', { workspaceId: sandboxedWorkspace.id, kind: 'worktree', path: sandboxedWorkspace.path })

  assert.deepEqual((await sandboxes.list()).map((sandbox) => sandbox.name), ['someone-elses-sandbox', sandboxNameFor('/ws/my-project/feature-b', 'claude')])
})

test('keeps a sandbox that cannot be removed, says why and still removes the others', async () => {
  const sandboxes = new InMemorySandboxes()
  const claude = sandboxNameFor(sandboxedWorkspace.path, 'claude')
  const codex = sandboxNameFor(sandboxedWorkspace.path, 'codex')
  sandboxes.existing.push(
    sandboxMother({ name: claude, workspaces: [sandboxedWorkspace.path] }),
    sandboxMother({ name: codex, workspaces: [sandboxedWorkspace.path] })
  )
  sandboxes.refused.set(claude, 'orca-sbx: sandbox has agents running; not removing it')
  const worker = await mount(sandboxes)

  await worker.emit('workspace.removed', { workspaceId: sandboxedWorkspace.id, kind: 'worktree', path: sandboxedWorkspace.path })

  assert.deepEqual((await sandboxes.list()).map((sandbox) => sandbox.name), [claude])
  assert.ok(worker.logs.some((line) => line.includes(`${claude} of ${sandboxedWorkspace.path} was not removed`) && line.includes('agents running')))
})

test('asks for the removal of the generation it listed, by id', async () => {
  const sandboxes = new InMemorySandboxes()
  const claude = sandboxNameFor(sandboxedWorkspace.path, 'claude')
  sandboxes.existing.push(sandboxMother({ name: claude, id: 'id-7', workspaces: [sandboxedWorkspace.path] }))
  const worker = await mount(sandboxes)

  await worker.emit('workspace.removed', { workspaceId: sandboxedWorkspace.id, kind: 'worktree', path: sandboxedWorkspace.path })

  assert.equal(sandboxes.removedIds.get(claude), 'id-7')
})

test('keeps a sandbox replaced under the same name after it was listed', async () => {
  const sandboxes = new InMemorySandboxes()
  const claude = sandboxNameFor(sandboxedWorkspace.path, 'claude')
  sandboxes.existing.push(sandboxMother({ name: claude, workspaces: [sandboxedWorkspace.path] }))
  sandboxes.replaced.add(claude)
  const worker = await mount(sandboxes)

  await worker.emit('workspace.removed', { workspaceId: sandboxedWorkspace.id, kind: 'worktree', path: sandboxedWorkspace.path })

  assert.deepEqual((await sandboxes.list()).map((sandbox) => sandbox.name), [claude])
  assert.ok(worker.logs.some((line) => line.includes('was not removed') && line.includes('its id changed')))
})

test('does not remove a sandbox whose id sbx did not report', async () => {
  const sandboxes = new InMemorySandboxes()
  const claude = sandboxNameFor(sandboxedWorkspace.path, 'claude')
  sandboxes.existing.push(sandboxMother({ name: claude, id: null, workspaces: [sandboxedWorkspace.path] }))
  const worker = await mount(sandboxes)

  await worker.emit('workspace.removed', { workspaceId: sandboxedWorkspace.id, kind: 'worktree', path: sandboxedWorkspace.path })

  assert.deepEqual((await sandboxes.list()).map((sandbox) => sandbox.name), [claude])
  assert.ok(worker.logs.some((line) => line.includes('did not report its id')))
})

test('sizes the sandbox of a workspace with the size of its bot', async () => {
  const sandboxes = new InMemorySandboxes()
  const worker = await mount(sandboxes)
  await worker.request('bots.resize', { bot: 'my-bot', cpus: '2', memory: '4G' })

  const decision = await worker.hooks.fire('agent.launch.before', launch('claude', sandboxedWorkspace.id))

  assert.deepEqual(decision.kind === 'continue' && decision.event.env, { SBX_WORKSPACE_CPUS: '2', SBX_WORKSPACE_MEMORY: '4g', SBX_WORKSPACE_SANDBOX: sandboxNameFor(sandboxedWorkspace.path, 'claude') })
})

test('refuses a size sbx would not take', async () => {
  const worker = await mount(new InMemorySandboxes())
  await assert.rejects(worker.request('bots.resize', { bot: 'my-bot', cpus: 'two', memory: '' }), /cpus "two"/)
})

test('reports the use of the open sandboxes by bot and in total', async () => {
  const sandboxes = new InMemorySandboxes()
  sandboxes.existing.push(
    sandboxMother({ name: 'orcasbx-feature-a-claude-aaaaaaaaaa', workspaces: [sandboxedWorkspace.path], residentMemoryBytes: 300, diskBytes: 30 }),
    sandboxMother({ name: 'orcasbx-feature-b-claude-bbbbbbbbbb', workspaces: ['/ws/my-project/feature-b'], status: 'stopped', residentMemoryBytes: null, cpuPercent: null, diskBytes: 20 }),
    sandboxMother({ name: 'someone-elses', workspaces: ['/elsewhere'] })
  )
  const worker = await mount(sandboxes, { botSizes: { 'review-bot': { cpus: 8, memory: '16g' } } })

  const report = await worker.request('sandboxes.usage')

  assert.deepEqual(report.total, { sandboxes: 2, running: 1, residentMemoryBytes: 300, cpuPercent: 10, diskBytes: 50 })
  assert.deepEqual(
    report.bots.map(({ bot, sandboxes: open, cpus, memory }) => ({ bot, open, cpus, memory })),
    [
      { bot: 'my-bot', open: 1, cpus: null, memory: null },
      { bot: 'review-bot', open: 1, cpus: 8, memory: '16g' }
    ]
  )
  assert.deepEqual(report.sandboxes.map((sandbox) => sandbox.bot), ['my-bot', 'review-bot'])
})

test('reports the sandboxed projects so the panel can say when there are none', async () => {
  const worker = await mount(new InMemorySandboxes())
  assert.deepEqual((await worker.request('sandboxes.usage')).projects, ['my-project'])
})

test('sandboxes nothing while the projects setting is empty', async () => {
  const host = mockHost({
    results: { 'workspace.list': { workspaces: [sandboxedWorkspace], truncated: false } },
    settings: { projects: '' }
  })
  const activate = createActivate({ sandboxes: new InMemorySandboxes(), workspaceBots: new InMemoryWorkspaceBots(bots), scriptsDirectory: SCRIPTS })
  const worker = await mountWorker({ default: activate }, { host })

  const decision = await worker.hooks.fire('agent.launch.before', launch('claude', sandboxedWorkspace.id))

  assert.deepEqual(decision, { kind: 'continue', event: launch('claude', sandboxedWorkspace.id) })
  assert.deepEqual((await worker.request('sandboxes.usage')).projects, [])
})
