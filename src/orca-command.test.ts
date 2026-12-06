import { assert, test } from 'orca/testing'
import { orcaCommand } from './orca-command'

const present = (...paths: string[]) => (path: string) => paths.includes(path)

test('prefers ORCA_CLI_COMMAND', () => {
  const env = { ORCA_CLI_COMMAND: '/opt/orca/orca', ORCA_USER_DATA_PATH: '/data' }
  assert.equal(orcaCommand({ env, home: '/srv/alice', exists: present('/data/linux-orca-cli-shim/orca') }), '/opt/orca/orca')
})

test('then the shim in the data folder Orca names', () => {
  const exists = present('/data/linux-orca-cli-shim/orca', '/srv/alice/.config/orca/linux-orca-cli-shim/orca')
  assert.equal(orcaCommand({ env: { ORCA_USER_DATA_PATH: '/data' }, home: '/srv/alice', exists }), '/data/linux-orca-cli-shim/orca')
})

test('then the shim in the usual folder, then orca on PATH', () => {
  const usual = '/srv/alice/.config/orca/linux-orca-cli-shim/orca'
  assert.equal(orcaCommand({ env: {}, home: '/srv/alice', exists: present(usual) }), usual)
  assert.equal(orcaCommand({ env: {}, home: '/srv/alice', exists: present() }), 'orca')
})
