import { assert, mockHost, mount, test } from 'orca/testing'
import { demoUsage } from './demo-usage'
import * as panel from './panel'

type DrawnRow = { key: string; cells: Record<string, unknown> }

test('shows each bot with its size and the open sandboxes', async () => {
  const host = mockHost({ requests: { 'sandboxes.usage': demoUsage } })
  const view = await mount(panel, { host })

  const bots = view.find({ label: 'Bots' })?.props.rows as DrawnRow[]
  const sandboxes = view.find({ label: 'Open sandboxes' })?.props.rows as DrawnRow[]

  assert.deepEqual(
    bots.map((row) => [row.key, row.cells.size, row.cells.sandboxes]),
    [['docs-bot', 'default', 0], ['my-bot', '2 CPU · 4g', 2], ['review-bot', '4 CPU · 8g', 1]]
  )
  assert.deepEqual(sandboxes.map((row) => row.key), demoUsage.sandboxes.map((sandbox) => sandbox.name))
  assert.deepEqual(view.errors, [])
  await view.unmount()
})
