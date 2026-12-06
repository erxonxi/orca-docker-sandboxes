import { mkdir, mkdtemp, realpath, rm, symlink } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { assert, test } from 'orca/testing'
import { canonicalPath, isSameFolder } from './canonical-path'

async function withFolders(check: (root: string) => Promise<void>): Promise<void> {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'orca-sbx-paths-')))
  try {
    await mkdir(join(root, 'real'))
    await symlink(join(root, 'real'), join(root, 'link'))
    await check(root)
  } finally {
    await rm(root, { recursive: true, force: true })
  }
}

test('resolves a symlink to the folder it points at', async () => {
  await withFolders(async (root) => {
    assert.equal(await canonicalPath(join(root, 'link')), join(root, 'real'))
    assert.ok(await isSameFolder(join(root, 'link'), join(root, 'real')))
  })
})

test('resolves a folder that no longer exists through its nearest existing parent', async () => {
  await withFolders(async (root) => {
    assert.equal(await canonicalPath(join(root, 'link', 'gone', 'deeper')), join(root, 'real', 'gone', 'deeper'))
    assert.ok(await isSameFolder(join(root, 'link', 'gone'), join(root, 'real', 'gone')))
    assert.ok(!(await isSameFolder(join(root, 'link', 'gone'), join(root, 'real', 'other'))))
  })
})
