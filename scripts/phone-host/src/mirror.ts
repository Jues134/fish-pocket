// What the engine's live streams say, kept in this thread: the folders, every Session's
// state and what it waits for. The conversion to AAP (dsh-agent-bridge) was written to run
// inside the engine and asks for these at any moment; here they are answered from this copy.
import type { EngineClient } from './engine-client.js'

export type Fields = Record<string, unknown>
export const record = (value: unknown): Fields => value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Fields : {}
export const text = (value: unknown): string | undefined => typeof value === 'string' && value !== '' ? value : undefined
const strings = (value: unknown): string[] => Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : []

export interface Workspace { id: string, path: string, title: string, sessionIds: string[], createdAt: string, updatedAt: string }
/** A row of `session/list`. */
export interface Row { sessionId: string, updatedAt: number, running: boolean, blank: boolean, origin?: string, parentSessionId?: string, cwd?: string, projections?: Fields }

function workspaceOf(value: unknown): Workspace | undefined {
  const { workspaceId, path, title, sessionIds, createdAt, updatedAt } = record(value)
  if (!text(workspaceId) || !text(path)) return undefined
  return { id: workspaceId as string, path: path as string, title: text(title) ?? '', sessionIds: strings(sessionIds), createdAt: text(createdAt) ?? '', updatedAt: text(updatedAt) ?? '' }
}

export function rowOf(value: unknown): Row | undefined {
  const row = record(value)
  if (!text(row.sessionId)) return undefined
  return {
    sessionId: row.sessionId as string, updatedAt: typeof row.updatedAt === 'number' ? row.updatedAt : 0, running: row.running === true, blank: row.blank === true,
    ...(text(row.origin) ? { origin: row.origin as string } : {}), ...(text(row.parentSessionId) ? { parentSessionId: row.parentSessionId as string } : {}),
    ...(text(row.cwd) ? { cwd: row.cwd as string } : {}), ...(row.projections ? { projections: record(row.projections) } : {}),
  }
}

export interface MirrorEvents {
  /** The folders, their Sessions, what is archived or pinned. */
  workspaces(): void
  /** An event the engine broadcasts, as its plugins would hear it. */
  event(name: string, args: unknown[]): void
  /** What changed in a Session's state. */
  projection(id: string, changes: Fields[]): void
  /** A request someone has to answer (`waterfall`), or one that no longer needs it (`cancel`). */
  request(frame: Fields): void
}

export class Mirror {
  workspaces: Workspace[] = []
  archived = new Set<string>()
  pinned: string[] = []
  readonly rows = new Map<string, Row>()
  readonly running = new Map<string, boolean>()
  private readonly projections = new Map<string, Fields>()
  /** The engine's name for this client on its events stream, which answers are given with. */
  clientId: string | undefined

  constructor(private readonly engine: EngineClient, private readonly events: MirrorEvents) {}

  /** Opens the three streams. Resolves once each has said where things stand; `lost` rejects when one ends. */
  open(signal: AbortSignal): { ready: Promise<void>, lost: Promise<never> } {
    const streams = [
      this.follow('workspace/follow', signal, frame => this.workspaceFrame(frame)),
      this.follow('session/control', signal, frame => this.controlFrame(frame)),
      this.follow('$events', signal, frame => this.eventFrame(frame)),
    ]
    return {
      ready: Promise.all(streams.map(stream => stream.first)).then(() => undefined),
      lost: Promise.race(streams.map(stream => stream.lost)),
    }
  }

  private follow(endpoint: string, signal: AbortSignal, take: (frame: Fields) => void): { first: Promise<void>, lost: Promise<never> } {
    let arrived!: () => void
    const first = new Promise<void>(resolve => { arrived = resolve })
    const lost = (async () => {
      for await (const frame of this.engine.stream(endpoint, {}, signal)) {
        take(record(frame))
        arrived()
      }
      throw new Error(`${endpoint} ended`)
    })()
    lost.catch(() => undefined)
    return { first: Promise.race([first, lost]), lost }
  }

  private workspaceFrame(frame: Fields): void {
    switch (frame.type) {
      case 'baseline':
      case 'replace': {
        const { items, archivedSessionIds, pinnedSessionIds } = record(frame.value)
        this.workspaces = (Array.isArray(items) ? items : []).map(workspaceOf).filter(item => item !== undefined)
        this.archived = new Set(strings(archivedSessionIds))
        this.pinned = strings(pinnedSessionIds)
        break
      }
      case 'upsert': {
        const workspace = workspaceOf(frame.workspace)
        if (workspace) this.noteWorkspace(workspace)
        break
      }
      case 'remove': this.workspaces = this.workspaces.filter(item => item.id !== frame.workspaceId); break
      case 'order': {
        const order = strings(frame.workspaceIds)
        const at = (id: string) => { const index = order.indexOf(id); return index < 0 ? order.length : index }
        this.workspaces = [...this.workspaces].sort((a, b) => at(a.id) - at(b.id))
        break
      }
      case 'archived': this.archived = new Set(strings(frame.archivedSessionIds)); break
      case 'pinned': this.pinned = strings(frame.pinnedSessionIds); break
      default: return
    }
    this.events.workspaces()
  }

  /** A folder the engine just answered with: here before its stream says so. */
  noteWorkspace(value: unknown): Workspace | undefined {
    const workspace = workspaceOf(value) ?? (value as Workspace)
    if (!workspace?.id) return undefined
    const index = this.workspaces.findIndex(item => item.id === workspace.id)
    this.workspaces = index < 0 ? [...this.workspaces, workspace] : this.workspaces.map((item, at) => at === index ? workspace : item)
    return workspace
  }

  private controlFrame(frame: Fields): void {
    if (frame.type === 'baseline') {
      this.projections.clear()
      for (const [id, held] of Object.entries(record(record(frame.value).projections))) this.projections.set(id, { ...record(record(held).values) })
    } else if (frame.type === 'projection' && text(frame.sessionId)) {
      const id = frame.sessionId as string
      const values = this.projections.get(id) ?? {}
      const changes = (Array.isArray(frame.changes) ? frame.changes.map(record) : []).filter(change => text(change.key))
      for (const change of changes) values[change.key as string] = change.val
      this.projections.set(id, values)
      this.events.projection(id, changes)
    }
  }

  private eventFrame(frame: Fields): void {
    if (frame.type === 'ready') this.clientId = text(frame.clientId)
    else if (frame.type === 'waterfall' || frame.type === 'cancel') this.events.request(frame)
    else if (frame.type === 'emit' && text(frame.event)) {
      const args = Array.isArray(frame.args) ? frame.args : []
      const name = frame.event as string
      const id = text(args[0])
      if (name === 'api-session/added') {
        const row = rowOf(args[0])
        if (!row) return
        this.rows.set(row.sessionId, row)
        this.running.set(row.sessionId, row.running)
      } else if (name === 'api-session/status' && id) this.running.set(id, args[1] === true)
      else if (name === 'api-session/removed' && id) { this.running.delete(id); this.projections.delete(id) }
      this.events.event(name, args)
    }
  }

  /** Reads every Session's row. */
  async list(signal?: AbortSignal): Promise<Row[]> {
    const { items } = record(await this.engine.call('session/list', { _request: {} }, signal))
    const rows = (Array.isArray(items) ? items : []).map(rowOf).filter(row => row !== undefined)
    this.rows.clear()
    for (const row of rows) {
      this.rows.set(row.sessionId, row)
      this.running.set(row.sessionId, row.running)
    }
    return rows
  }

  /** What is known of a Session's state without asking. */
  state(id: string): Fields { return this.projections.get(id) ?? record(this.rows.get(id)?.projections?.values) }

  /** A Session's state now. */
  async read(id: string, signal?: AbortSignal): Promise<Fields> {
    const values = record(record(await this.engine.call('session/projections', { request: { sessionId: id } }, signal)).values)
    this.projections.set(id, { ...this.projections.get(id), ...values })
    return values
  }

  isSubagent(id: string): boolean { return this.rows.get(id)?.origin === 'subagent' }

  /** The conversation a Session belongs to: itself, or the one its subagent works for. */
  root(id: string): string {
    let at = id
    for (let depth = 0; depth < 16; depth++) {
      const row = this.rows.get(at)
      if (row?.origin !== 'subagent' || !row.parentSessionId) return at
      at = row.parentSessionId
    }
    return at
  }
}
