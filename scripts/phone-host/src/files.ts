// The files a computer may see: the pictures in a conversation, and what is in the folders
// the user works in, to read. Nothing hidden, so neither the engine's settings nor its keys;
// and nothing is written, except what a message is sent with, which lands in a folder of
// this feature's own and is gone after a day.
import { createHash, randomBytes } from 'node:crypto'
import { constants } from 'node:fs'
import { lstat, mkdir, open, readdir, realpath, rm, stat, writeFile } from 'node:fs/promises'
import { basename, dirname, join, relative, resolve, sep } from 'node:path'
import { MeshCallError } from 'meshcall'
import type { EngineClient } from './engine-client.js'
import { record, text, type Fields } from './mirror.js'

const CHUNK_BYTES = 5 * 1024 * 1024
export const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024
const MAX_KEPT_ATTACHMENTS = 64
const KEPT_MS = 24 * 60 * 60_000
const MAX_ENTRIES = 2_000
const PICTURES = '/fish-pocket-pictures'
const SKIPPED = new Set(['node_modules', 'DerivedData', '__pycache__'])

export interface Entry { name: string, path: string, kind: 'dir' | 'file' | 'symlink' | 'other', is_dir: boolean, is_symlink: boolean, size_bytes: number, mtime: string | null }

const refused = (reason: string, message: string) => new MeshCallError('permission_denied', message, { retryable: false, details: { reason } })
const missing = (path: string) => new MeshCallError('not_found', `No such file: ${path}`, { retryable: false, details: { reason: 'not_found' } })

export class Files {
  private readonly saved: string[] = []

  constructor(
    /** The agent's home, and where attachments from a computer are kept until they are sent. */
    private readonly home: string, private readonly inbox: string,
    private readonly engine: () => EngineClient,
    /** Folders the user opened, which may lie outside the home. */
    private readonly folders: () => string[],
  ) {}

  /** Where a conversation without a folder of its own would be; a phone has none of those. */
  get scratch(): string { return this.home }

  /** `path` with every link followed, if a computer may see it. */
  private async visible(path: string): Promise<string> {
    const at = resolve(path)
    let real: string
    try { real = await realpath(at) } catch { throw missing(path) }
    for (const candidate of [at, real]) if (!await this.within(candidate)) throw refused('path_not_allowed', 'This file is not shown to other devices')
    return real
  }

  private async within(path: string): Promise<boolean> {
    for (const root of [this.home, ...this.folders()]) {
      for (const base of new Set([resolve(root), await realpath(root).catch(() => resolve(root))])) {
        const inner = relative(base, path)
        if (inner === '') return true
        if (!inner.startsWith('..') && !inner.startsWith(sep) && !inner.split(sep).some(part => part.startsWith('.'))) return true
      }
    }
    return false
  }

  /** A folder a conversation may be started in from a computer. */
  assertFolder(path: string): void {
    const inner = relative(resolve(this.home), resolve(path))
    if (inner.startsWith('..') || inner.split(sep).some(part => part.startsWith('.'))) throw refused('path_not_allowed', 'This folder cannot be opened from another device')
  }

  private async entry(folder: string, name: string): Promise<Entry | undefined> {
    const path = join(folder, name)
    try {
      const own = await lstat(path), link = own.isSymbolicLink()
      const info = link ? await stat(path).catch(() => own) : own
      return {
        name, path, kind: link ? 'symlink' : info.isDirectory() ? 'dir' : info.isFile() ? 'file' : 'other', is_dir: info.isDirectory(), is_symlink: link,
        size_bytes: info.isFile() ? info.size : 0, mtime: info.mtime.toISOString(),
      }
    } catch { return undefined }
  }

  async list(path: string): Promise<{ path: string, parent: string | null, entries: Entry[], truncated: boolean }> {
    const folder = await this.visible(path === '~' || path === '/' ? this.home : path)
    let names: string[]
    try { names = (await readdir(folder)).filter(name => !name.startsWith('.')) } catch { throw missing(path) }
    const entries = (await Promise.all(names.slice(0, MAX_ENTRIES).map(name => this.entry(folder, name)))).filter(entry => entry !== undefined)
    entries.sort((a, b) => Number(b.is_dir) - Number(a.is_dir) || a.name.localeCompare(b.name))
    const parent = dirname(folder)
    return { path: folder, parent: await this.within(parent) ? parent : null, entries, truncated: names.length > MAX_ENTRIES }
  }

  async search(path: string, query: string, most: number, signal: AbortSignal): Promise<{ root: string, entries: Entry[], truncated: boolean }> {
    const root = await this.visible(path), words = query.toLowerCase(), found: Entry[] = []
    let looked = 0
    const folders = [{ at: root, depth: 0 }]
    while (folders.length > 0 && found.length < most && looked < 20_000 && !signal.aborted) {
      const { at, depth } = folders.shift()!
      for (const item of await readdir(at, { withFileTypes: true }).catch(() => [])) {
        looked++
        if (item.name.startsWith('.') || SKIPPED.has(item.name)) continue
        if (item.name.toLowerCase().includes(words)) {
          const entry = await this.entry(at, item.name)
          if (entry && found.push(entry) >= most) break
        }
        if (item.isDirectory() && depth < 8) folders.push({ at: join(at, item.name), depth: depth + 1 })
      }
    }
    return { root, entries: found, truncated: folders.length > 0 }
  }

  async stat(path: string, withHash: boolean) {
    const picture = this.picture(path)
    if (picture) {
      const bytes = await this.pictureBytes(picture)
      return { path, name: basename(path), kind: 'file' as const, is_dir: false, is_file: true, size_bytes: bytes.length, mtime: new Date(0).toISOString(), sha256: withHash ? createHash('sha256').update(bytes).digest('hex') : null }
    }
    const real = await this.visible(path), info = await stat(real)
    let sha256: string | null = null
    if (withHash && info.isFile() && info.size <= 64 * 1024 * 1024) {
      const hash = createHash('sha256'), file = await open(real, constants.O_RDONLY)
      try { for await (const chunk of file.createReadStream({ autoClose: false })) hash.update(chunk as Buffer) } finally { await file.close() }
      sha256 = hash.digest('hex')
    }
    return {
      path: real, name: basename(real), kind: info.isDirectory() ? 'dir' as const : info.isFile() ? 'file' as const : 'other' as const,
      is_dir: info.isDirectory(), is_file: info.isFile(), size_bytes: info.size, mtime: info.mtime.toISOString(), sha256,
    }
  }

  async read(path: string, most: number, offset: number) {
    const limit = Math.min(most, CHUNK_BYTES)
    const picture = this.picture(path)
    let bytes: Buffer, size: number, mtime = new Date(0).toISOString(), at = path
    if (picture) {
      const all = await this.pictureBytes(picture)
      size = all.length
      bytes = all.subarray(offset, offset + limit)
    } else {
      at = await this.visible(path)
      const file = await open(at, constants.O_RDONLY | constants.O_NONBLOCK)
      try {
        const info = await file.stat()
        if (!info.isFile()) throw new MeshCallError('failed_precondition', 'Not a file', { retryable: false, details: { reason: 'not_a_file' } })
        size = info.size
        mtime = info.mtime.toISOString()
        bytes = Buffer.alloc(Math.max(0, Math.min(limit, size - offset)))
        const { bytesRead } = await file.read(bytes, 0, bytes.length, offset)
        bytes = bytes.subarray(0, bytesRead)
      } finally { await file.close() }
    }
    const end = offset + bytes.length >= size
    let encoding: 'utf8' | 'base64' = 'base64', content = ''
    if (!picture && !bytes.includes(0)) {
      try { content = new TextDecoder('utf-8', { fatal: true }).decode(bytes); encoding = 'utf8' } catch { /* not text, or cut inside a character */ }
    }
    if (encoding === 'base64') content = bytes.toString('base64')
    return { path: at, encoding, content, size_bytes: size, offset_bytes: offset, bytes_read: bytes.length, truncated: !end, eof: end, mtime }
  }

  // ── Pictures in a conversation ──────────────────────────────────────────

  private readonly pictures = new Map<string, { sessionId: string, attachment: Fields }>()

  attachmentPath(attachment: Fields, sessionId: string): string | undefined {
    const id = text(attachment.attachmentId), type = text(attachment.mediaType)
    if (!id || !type) return undefined
    const path = `${PICTURES}/${createHash('sha256').update(`${sessionId}\0${id}`).digest('hex').slice(0, 32)}.${type.split('/')[1]?.replace(/[^a-z0-9]/g, '') || 'img'}`
    if (!this.pictures.has(path) && this.pictures.size > 5_000) this.pictures.delete(this.pictures.keys().next().value!)
    this.pictures.set(path, { sessionId, attachment })
    return path
  }

  private picture(path: string) {
    if (!path.startsWith(`${PICTURES}/`)) return undefined
    const held = this.pictures.get(path)
    if (!held) throw missing(path)
    return held
  }

  private async pictureBytes(picture: { sessionId: string, attachment: Fields }): Promise<Buffer> {
    const { data } = record(await this.engine().call('session/attachment', { request: { sessionId: picture.sessionId, attachment: picture.attachment } }))
    if (typeof data !== 'string') throw missing('picture')
    return Buffer.from(data, 'base64')
  }

  // ── What a message from a computer is sent with ─────────────────────────

  async save(name: string, base64: string): Promise<{ path: string, uri: string, size_bytes: number, sha256: string }> {
    if (base64.length > MAX_ATTACHMENT_BYTES * 4 / 3 + 8) throw new MeshCallError('resource_exhausted', 'The file is larger than 10 MB', { retryable: false, details: { reason: 'payload_too_large' } })
    const bytes = Buffer.from(base64, 'base64')
    if (bytes.length > MAX_ATTACHMENT_BYTES) throw new MeshCallError('resource_exhausted', 'The file is larger than 10 MB', { retryable: false, details: { reason: 'payload_too_large' } })
    const clean = basename(name.replaceAll('\\', '/')).replace(/[\p{Cc}\p{Cf}]/gu, '').replace(/^\.+/, '').slice(-120) || 'file'
    const folder = join(this.inbox, randomBytes(8).toString('hex'))
    await this.sweep()
    await mkdir(folder, { recursive: true, mode: 0o700 })
    const path = join(folder, clean)
    await writeFile(path, bytes, { mode: 0o600, flag: 'wx' })
    this.saved.push(folder)
    while (this.saved.length > MAX_KEPT_ATTACHMENTS) await rm(this.saved.shift()!, { recursive: true, force: true })
    return { path, uri: `file://${path.split(sep).map(encodeURIComponent).join('/')}`, size_bytes: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') }
  }

  /** Whether `path` is a file `save` put there: the only files a message from a computer may be sent with. */
  isSaved(path: string): boolean { return this.saved.some(folder => dirname(resolve(path)) === folder) }

  private async sweep(): Promise<void> {
    const now = Date.now()
    for (const name of await readdir(this.inbox).catch(() => [])) {
      const folder = join(this.inbox, name)
      const info = await stat(folder).catch(() => undefined)
      if (info && now - info.mtimeMs > KEPT_MS) await rm(folder, { recursive: true, force: true }).catch(() => undefined)
    }
  }
}
