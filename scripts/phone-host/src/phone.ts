// The phone as a computer sees it. Nothing is asked of the engine until a computer that was
// let in calls; when the last one leaves, everything held for it is let go again.
import { AapError, type AapHandler, type ContentPart, type Session } from './aap.js'
import { InteractionHub } from '@bridge/host/interactions.js'
import { DshAapHandler } from '@bridge/aap/handler.js'
import { DshSessionTrack } from '@bridge/aap/session-track.js'
import { basename } from 'node:path'
import { MeshCallError } from 'meshcall'
import { AGENT_ID, type Phone, type ProjectRecord, type SessionMetaRecord } from './device.js'
import { EngineClient } from './engine-client.js'
import { Files } from './files.js'
import type { Gate } from './gate.js'
import { toLocal, toRemote } from './ids.js'
import { record as fields, text } from './mirror.js'
import type { KnownTeam } from './team.js'
import { hostMessage, WireHost, type WireHostOptions } from './wire-host.js'

/**
 * A message is shown as soon as the engine took it, in the turn it starts. The bridge runs inside the
 * engine, where that turn has not begun yet, and counts one on from the last. Here the answer and the
 * events come over separate connections, and the turn may be there already, still without its message.
 */
const record = DshSessionTrack.prototype.recordOptimisticUserMessage
DshSessionTrack.prototype.recordOptimisticUserMessage = function (clientMsgId, parts, command, steer) {
  const last = this.projector.getTurnsSorted().at(-1)
  const begun = last?.status === 'running' && !last.items.some((item) => item.type === 'user')
  return record.call(this, clientMsgId, parts, command, steer || begun)
}

/** How long what was read stays after the last computer left: a page being reloaded finds it again. */
const IDLE_MS = 60_000
const START_MS = 45_000
const RETRY_MS = 2_000

export interface PhoneOptions {
  engineUrl: string
  deviceId: string
  deviceName: string
  version: string
  /** `iPhone`, `iPhone Duo` or `iPad`. */
  model: string
  engineVersion: string | undefined
  locale: WireHostOptions['locale']
  home: string
  inbox: string
  team: KnownTeam
  teamRoute: string
  gate: Gate
  log: (level: 'info' | 'warn', message: string) => void
}

interface World { engine: EngineClient, host: WireHost, handler: DshAapHandler, hub: InteractionHub, close(): void }

const instant = (value: number | string | undefined) => { const at = new Date(value || 0); return Number.isNaN(at.getTime()) ? new Date(0).toISOString() : at.toISOString() }

export class PhoneHost implements Phone {
  readonly startedAt = Date.now()
  readonly deviceId: string
  readonly version: string
  readonly model: string
  readonly engineVersion: string | undefined
  readonly gate: Gate
  readonly lastSeen = new Map<string, string>()
  readonly files: Files
  deviceName: string
  private world: World | undefined
  private opening: Promise<World> | undefined
  private failedAt = 0
  private idleTimer: ReturnType<typeof setTimeout> | undefined
  private closed = false
  private readonly listeners = new Set<(what: 'projects' | 'clients' | 'info') => void>()

  constructor(private readonly options: PhoneOptions) {
    this.deviceId = options.deviceId
    this.deviceName = options.deviceName
    this.version = options.version
    this.model = options.model
    this.engineVersion = options.engineVersion
    this.gate = options.gate
    this.files = new Files(options.home, options.inbox, () => this.current.engine, () => this.world?.host.team.workspaces.map(workspace => workspace.path) ?? [])
  }

  onChange(listener: (what: 'projects' | 'clients' | 'info') => void): () => void {
    this.listeners.add(listener)
    return () => { this.listeners.delete(listener) }
  }
  private changed(what: 'projects' | 'clients' | 'info'): void { for (const listener of this.listeners) listener(what) }

  rename(name: string): void { this.deviceName = name; this.changed('info') }

  /** A computer came or went, was let in or taken off. */
  clientsChanged(): void {
    const connected = this.gate.connected
    for (const key of connected) this.lastSeen.set(key, new Date().toISOString())
    clearTimeout(this.idleTimer)
    if (connected.length === 0) {
      this.idleTimer = setTimeout(() => this.release('no computer is connected'), IDLE_MS)
      this.idleTimer.unref?.()
    }
    this.changed('clients')
  }

  private release(why: string): void {
    const { world } = this
    this.world = undefined
    if (!world) return
    this.options.log('info', `let go of the engine: ${why}`)
    world.close()
  }

  close(): void {
    this.closed = true
    clearTimeout(this.idleTimer)
    this.release('stopped')
  }

  private get current(): World {
    if (!this.world) throw new MeshCallError('unavailable', 'The phone is reading its conversations', { retryable: true })
    return this.world
  }

  async ready(signal: AbortSignal): Promise<void> {
    if (this.world) return
    await Promise.race([
      this.open(),
      new Promise<never>((_resolve, reject) => {
        const stop = () => reject(new MeshCallError('cancelled', 'The call was cancelled', { retryable: true }))
        if (signal.aborted) stop()
        else signal.addEventListener('abort', stop, { once: true })
      }),
    ])
  }

  private open(): Promise<World> {
    if (this.world) return Promise.resolve(this.world)
    this.opening ??= this.start().finally(() => { this.opening = undefined })
    return this.opening
  }

  private async start(): Promise<World> {
    const { options } = this
    const wait = this.failedAt + RETRY_MS - Date.now()
    if (wait > 0) await new Promise(resolve => setTimeout(resolve, wait))
    const engine = new EngineClient(options.engineUrl)
    const log = (message: string) => options.log('warn', message)
    let world: World | undefined
    const host = new WireHost({
      engine, locale: options.locale, team: options.team, teamRoute: options.teamRoute, files: this.files, log,
      lost: error => {
        this.failedAt = Date.now()
        log(`the engine's streams ended: ${hostMessage(error)}`)
        if (this.world !== world || !world) return
        this.release('its streams ended')
        this.gate.drop()
      },
    })
    let timer: ReturnType<typeof setTimeout> | undefined
    try {
      await Promise.race([host.start(), new Promise<never>((_resolve, reject) => { timer = setTimeout(() => reject(new Error('the engine did not answer in time')), START_MS) })])
      if (this.closed) throw new Error('stopped')
      const quiet = { debug() {}, info() {}, warn: (message: string, error?: unknown) => log(error === undefined ? message : `${message}: ${hostMessage(error)}`), error: (message: string) => log(message) }
      const hub = new InteractionHub(host.ctx as never, quiet as never)
      const handler = new DshAapHandler(host as never, hub, quiet as never, { ...(options.engineVersion ? { runtimeVersion: options.engineVersion } : {}) })
      const register = handler.engine.registerSession.bind(handler.engine)
      handler.engine.registerSession = (session, rest) => register({ ...session, native_session_id: toLocal(session.id), ext: { ...session.ext, 'aa/pinned': host.mirror.pinned.includes(toLocal(session.id)) } }, rest)
      host.prepare = id => handler.getSnapshot({ session_id: id, max_turns: 1 }, {} as never)
      const stopPins = host.ctx.on('domain/changed', () => {
        for (const session of handler.engine.listSessions({})) {
          const pinned = host.mirror.pinned.includes(toLocal(session.id))
          if (Boolean(session.ext?.['aa/pinned']) !== pinned) handler.engine.updateSession(session.id, now => ({ ...now, ext: { ...now.ext, 'aa/pinned': pinned } }))
        }
        this.changed('projects')
      })
      world = { engine, host, hub, handler, close: () => { stopPins(); handler.close(); void hub.close(); host.close(); engine.close() } }
      this.world = world
      options.log('info', 'following the engine')
      if (this.gate.connected.length === 0) this.clientsChanged()
      return world
    } catch (error) {
      this.failedAt = Date.now()
      host.close()
      engine.close()
      log(`could not follow the engine: ${hostMessage(error)}`)
      throw new MeshCallError('unavailable', 'The phone could not read its conversations', { retryable: true })
    } finally {
      clearTimeout(timer)
    }
  }

  // ── Folders and conversations (aa.v3.Device) ────────────────────────────

  projects(): ProjectRecord[] {
    return this.current.host.team.workspaces.map((workspace, index) => ({
      id: workspace.id, cwd: workspace.path, name: workspace.title || basename(workspace.path), pinned: false, sort_key: String(index).padStart(6, '0'),
      archived: false, manual: true, created_at: instant(workspace.createdAt), updated_at: instant(workspace.updatedAt),
    }))
  }

  private project(id: string): ProjectRecord {
    const project = this.projects().find(item => item.id === id)
    if (!project) throw new MeshCallError('not_found', 'No such folder', { retryable: false })
    return project
  }

  /** The folder of a conversation started without one: the phone's default, or the first there is. */
  private async defaultFolder(engine: EngineClient): Promise<string | undefined> {
    const made = await engine.call('workspace/initializeDefault').catch(() => undefined)
    return text(fields(fields(made).workspace).path) ?? this.current.host.team.workspaces[0]?.path
  }

  async ensureProject(cwd: string): Promise<ProjectRecord> {
    const workspace = await this.current.host.workspaces.create(cwd)
    this.changed('projects')
    return this.project(workspace.id)
  }

  async renameProject(id: string, name: string): Promise<ProjectRecord> {
    this.project(id)
    await this.current.engine.call('workspace/rename', { request: { workspaceId: id, title: name } })
    return { ...this.project(id), name }
  }

  sessionCount(): number { return this.world?.handler.engine.listSessions({}).length ?? 0 }

  private own(id: string): string {
    const own = toLocal(id)
    if (!this.current.host.team.own(own) || this.current.host.mirror.isSubagent(own)) throw new MeshCallError('not_found', 'No such conversation', { retryable: false, details: { reason: 'session_not_found' } })
    return own
  }

  /** Every call about a conversation passes here: one that is not listed is not there, whoever knows its id. */
  private async assertOwn(params: unknown): Promise<void> {
    const id = (params as { session_id?: unknown } | null | undefined)?.session_id
    if (id === undefined) return
    const { host } = this.current
    if (typeof id === 'string' && !host.team.own(toLocal(id))) await host.team.vet()
    try { this.own(String(id)) } catch { throw new AapError('not_found', 'No such conversation') }
  }

  sessionMeta(id: string): SessionMetaRecord {
    const own = this.own(id), { mirror } = this.current.host, row = mirror.rows.get(own)
    const at = instant(row?.updatedAt)
    return {
      id: toRemote(own), native_session_id: own, agent_id: AGENT_ID, cwd: row?.cwd ?? '', title: text(mirror.state(own).title) ?? '', pinned: mirror.pinned.includes(own), sort_key: '',
      unread: false, archived: mirror.archived.has(own), hidden: false, created_at: at, updated_at: at, selections: {}, layout: null,
    }
  }

  async renameSession(id: string, title: string): Promise<void> {
    this.own(id)
    await this.current.handler.renameSession({ session_id: toRemote(toLocal(id)), title }, {} as never)
  }

  async archiveSession(id: string, archived: boolean): Promise<void> {
    await this.current.engine.call(archived ? 'workspace/archiveSession' : 'workspace/unarchiveSession', { request: { sessionId: this.own(id) } })
  }

  async pinSession(id: string, pinned: boolean): Promise<void> {
    await this.current.engine.call(pinned ? 'workspace/pinSession' : 'workspace/unpinSession', { request: { sessionId: this.own(id) } })
  }

  // ── Conversations (AAP) ─────────────────────────────────────────────────

  /** A message goes with files sent for it, or ones a computer may read here; nothing else on the phone. */
  private async checkParts(parts: readonly ContentPart[] | undefined): Promise<void> {
    for (const part of parts ?? []) {
      if (part.type === 'attachment' && !this.files.isSaved(part.path)) await this.files.stat(part.path, false)
    }
  }

  /** The conversion, opened by the first call and by any call after it was let go. */
  readonly aap: AapHandler = new Proxy({} as AapHandler, {
    get: (_target, name) => {
      if (typeof name !== 'string' || name === 'then') return undefined
      const call = (handler: DshAapHandler, args: unknown[]) => {
        const method = (handler as unknown as Record<string, unknown>)[name]
        if (typeof method !== 'function') throw new AapError('unsupported_capability', `No such call: ${name}`)
        return Reflect.apply(method, handler, args) as unknown
      }
      if (name.startsWith('watch')) {
        const host = this
        return (...args: unknown[]) => (async function* () {
          const world = await host.open()
          await host.assertOwn(args[0])
          yield* call(world.handler, args) as AsyncIterable<unknown>
          // A watch only ends by itself when what it watched was let go: the computer opens it again.
          if (!(args[1] as { signal?: AbortSignal } | undefined)?.signal?.aborted) throw new AapError('unavailable' as never, 'The phone is reading its conversations again', { retryable: true })
        })()
      }
      return async (...args: unknown[]) => {
        const world = await this.open()
        await this.assertOwn(args[0])
        const params = args[0] as { cwd?: string, parts?: ContentPart[], initial_send?: { parts?: ContentPart[] } } | undefined
        if (name === 'send') await this.checkParts(params?.parts)
        if (name === 'createSession') {
          await this.checkParts(params?.initial_send?.parts)
          // No folder picked: the one the app itself starts in, not where the engine runs.
          if (params && !params.cwd) return call(world.handler, [{ ...params, cwd: await this.defaultFolder(world.engine) }, ...args.slice(1)])
        }
        return call(world.handler, args)
      }
    },
  })
}

export type { Session }
