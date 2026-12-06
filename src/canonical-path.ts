// A folder as the filesystem really names it: symlinks resolved, even when the folder is gone.
import { realpath } from 'node:fs/promises'
import { basename, dirname, join } from 'node:path'

/** Resolves the deepest folder that still exists and appends the rest, so a removed workspace compares equal to the path sbx recorded. */
export async function canonicalPath(path: string): Promise<string> {
  try {
    return await realpath(path)
  } catch {
    const parent = dirname(path)
    return parent === path ? path : join(await canonicalPath(parent), basename(path))
  }
}

export async function isSameFolder(left: string, right: string): Promise<boolean> {
  if (left === right) return true
  return (await canonicalPath(left)) === (await canonicalPath(right))
}
