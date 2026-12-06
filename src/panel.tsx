import {
  atom,
  Badge,
  Button,
  Callout,
  Heading,
  IconButton,
  Input,
  KeyValue,
  plugin,
  read,
  Row,
  Select,
  set,
  Stack,
  Table,
  Text,
  type PanelContext,
  type PluginRequestOutput
} from 'orca'
import './protocol'

type Report = PluginRequestOutput<'sandboxes.usage'>
type Draft = { bot: string; cpus: string; memory: string }

const report = atom<Report | null>(null)
const loadError = atom<string | null>(null)
const draft = atom<Draft>({ bot: '', cpus: '', memory: '' })
const resizeError = atom<string | null>(null)

const BOT_COLUMNS = [
  { key: 'bot', label: 'Bot', minWidth: 'sm' },
  { key: 'size', label: 'Size', width: 'sm' },
  { key: 'sandboxes', label: '#', align: 'end', width: 'xs' },
  { key: 'memory', label: 'RAM', align: 'end', width: 'xs', hideBelow: 'sm' },
  { key: 'cpu', label: 'CPU', align: 'end', width: 'xs', hideBelow: 'sm' },
  { key: 'disk', label: 'Disk', align: 'end', width: 'xs', hideBelow: 'md' }
] as const

const SANDBOX_COLUMNS = [
  { key: 'name', label: 'Sandbox' },
  { key: 'bot', label: 'Bot', width: 'sm' },
  { key: 'status', label: 'Status', width: 'sm' },
  { key: 'memory', label: 'RAM', align: 'end', width: 'sm', hideBelow: 'sm' },
  { key: 'disk', label: 'Disk', align: 'end', width: 'sm', hideBelow: 'md' }
] as const

function load(): void {
  plugin.request('sandboxes.usage').then(
    (answer) => {
      set(report, answer)
      set(loadError, null)
    },
    (error: Error) => set(loadError, error.message)
  )
}

function resize(): void {
  plugin.request('bots.resize', read(draft)).then(
    () => {
      set(resizeError, null)
      load()
    },
    (error: Error) => set(resizeError, error.message)
  )
}

function editBot(bot: string): void {
  const row = read(report)?.bots.find((candidate) => candidate.bot === bot)
  set(draft, { bot, cpus: row?.cpus === null || !row ? '' : String(row.cpus), memory: row?.memory ?? '' })
}

export function setup(_ctx: PanelContext): void {
  load()
}

export default function Panel() {
  const current = read(report)
  const error = read(loadError)
  return (
    <Stack gap="md">
      <Row justify="between">
        <Heading>Sandboxes</Heading>
        <Row gap="sm">
          <Badge tone="accent">{current === null ? '-' : String(current.total.sandboxes)}</Badge>
          <IconButton icon="refresh" label="Refresh" onPress={load} />
        </Row>
      </Row>
      {error && <Callout tone="danger" title="Could not read the sandboxes">{error}</Callout>}
      {current && current.projects.length === 0 && (
        <Callout tone="warning" title="No projects are sandboxed">
          Agents run on the host until you list projects in the plugin settings (Sandboxed projects): comma-separated project names or ids.
        </Callout>
      )}
      {current && <Totals total={current.total} />}
      <Table
        label="Bots"
        columns={BOT_COLUMNS}
        rows={(current?.bots ?? []).map((bot) => ({
          key: bot.bot,
          cells: {
            bot: bot.bot,
            size: sizeLabel(bot.cpus, bot.memory),
            sandboxes: bot.sandboxes,
            memory: bytes(bot.residentMemoryBytes),
            cpu: `${Math.round(bot.cpuPercent)} %`,
            disk: bytes(bot.diskBytes)
          }
        }))}
        loading={current === null && error === null}
        emptyText="No bots yet"
        selectionMode="single"
        onSelectionChange={({ keys }) => keys[0] && editBot(keys[0])}
      />
      <ResizeForm bots={(current?.bots ?? []).map((bot) => bot.bot)} />
      <Table
        label="Open sandboxes"
        columns={SANDBOX_COLUMNS}
        rows={(current?.sandboxes ?? []).map((sandbox) => ({
          key: sandbox.name,
          cells: {
            name: sandbox.name,
            bot: sandbox.bot,
            status: sandbox.status,
            memory: bytes(sandbox.residentMemoryBytes),
            disk: bytes(sandbox.diskBytes)
          }
        }))}
        emptyText="No open sandboxes"
      />
    </Stack>
  )
}

function Totals({ total }: { total: Report['total'] }) {
  return (
    <KeyValue
      label="Total"
      items={[
        { label: 'Sandboxes', value: `${total.sandboxes} (${total.running} running)` },
        { label: 'RAM in use', value: bytes(total.residentMemoryBytes) },
        { label: 'CPU', value: `${Math.round(total.cpuPercent)} %` },
        { label: 'Own disk', value: bytes(total.diskBytes) }
      ]}
    />
  )
}

function ResizeForm({ bots }: { bots: string[] }) {
  const current = read(draft)
  const error = read(resizeError)
  return (
    <Stack gap="sm">
      <Text muted size="xs">The size applies to sandboxes created from now on; empty fields use sbx's defaults.</Text>
      <Select
        label="Bot"
        labelHidden
        placeholder="Pick a bot"
        value={current.bot}
        options={bots.map((bot) => ({ value: bot, label: bot }))}
        onChange={editBot}
      />
      <Row gap="sm">
        <Input label="CPUs" labelHidden placeholder="CPUs" value={current.cpus} onChange={(cpus) => set(draft, { ...current, cpus })} />
        <Input label="Memory" labelHidden placeholder="4g" value={current.memory} onChange={(memory) => set(draft, { ...current, memory })} />
        <Button disabled={current.bot === ''} onPress={resize}>Save</Button>
      </Row>
      {error && <Text tone="danger" size="xs">{error}</Text>}
    </Stack>
  )
}

function sizeLabel(cpus: number | null, memory: string | null): string {
  if (cpus === null && memory === null) return 'default'
  return `${cpus ?? '-'} CPU · ${memory ?? '-'}`
}

const UNITS = ['B', 'KB', 'MB', 'GB', 'TB']

function bytes(value: number | null): string {
  if (value === null) return '-'
  let amount = value
  let unit = 0
  while (amount >= 1024 && unit < UNITS.length - 1) {
    amount /= 1024
    unit += 1
  }
  return `${amount.toFixed(unit === 0 ? 0 : 1)} ${UNITS[unit]}`
}
