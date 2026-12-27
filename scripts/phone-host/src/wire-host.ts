// Takes the place of dsh-agent-bridge's `DshHost` (src/host/dsh-host.ts, MIT), which reads the
// engine's services from inside its process. This one runs in a thread of its own and is a
// client of the engine like the app's native pages: its HTTP calls and event streams, on this
// device only. A failure here, or this thread going away, is a client that disconnected.
import { EventEmitter } from 'node:events'
import { AGENT_ID } from './device.js'
import { EngineError, type EngineClient } from './engine-client.js'
import { clientMessageId, promptId, toLocal, toRemote } from './ids.js'
import type { InteractionOutcome, InteractionSource } from './interaction-stream.js'
import { Jobs } from './jobs.js'
import { Mirror, record, text, type Fields, type Row } from './mirror.js'
import { presentCall, subject } from './presentation.js'
import { Team, type KnownTeam } from './team.js'
import { localizeAgentPreset, localizePermissionPreset, type DshLocale } from '@bridge/host/locale.js'
import type { Files } from './files.js'
import { say } from './words.js'

/** A failure the computer should see with its message. */
export class HostError extends Error {
  constructor(message: string, readonly invalid = false) { super(message); this.name = 'HostError' }
}

export function hostMessage(error: unknown): string {
  return text(record(error).message) ?? (error instanceof Error ? error.message : String(error))
}

const REQUESTS: ReadonlySet<string> = new Set(['approval/request', 'user-questions/request'])
/** The parts of a Session's state its row in the list shows. */
const LIST_KEYS: ReadonlySet<string> = new Set(['title', 'contextPressure', 'sessionListMetadata'])
const CATALOG_MS = 60_000
/** How long a request may wait for its conversation to be opened before it is left to the app. */
const PREPARE_MS = 15_000
const DEFAULT_IMAGES = { mediaTypes: ['image/png', 'image/jpeg', 'image/webp', 'image/gif'], maxImageBytes: 10 * 1024 * 1024 }

export interface WireHostOptions {
  engine: EngineClient
  locale: DshLocale
  team: KnownTeam
  teamRoute: string
  files: Files
  log: (message: string) => void
  /** The engine's streams ended: everything built on this host is out of date. */
  lost: (error: unknown) => void
}

interface LiveAgent { id: string, status: 'running' | 'idle', session: { id: string, header: { origin?: string, parentSession?: string } }, inbox: { nextTurn: Fields[] } }
interface Command { name: string, description: string, input?: { hint?: string } }

export class WireHost {
  readonly mirror: Mirror
  readonly team: Team
  private readonly engine: EngineClient
  private readonly stopping = new AbortController()
  private readonly emitter = new EventEmitter()
  private readonly jobRegistry: Jobs
  private catalogRead: { at: number, value: Promise<unknown> } | undefined
  private permissions: Fields = {}
  private presets: Fields[] = []
  private readonly commandLists = new Map<string, Command[]>()
  private receive: ((frame: Fields) => Promise<void>) | undefined
  /** Requests handed on to the conversion, answered from there. */
  private readonly held = new Set<string>()
  /** Opens a conversation in the conversion, so that it takes the request. */
  prepare: ((sessionId: string) => Promise<unknown>) | undefined

  constructor(private readonly options: WireHostOptions) {
    this.engine = options.engine
    this.emitter.setMaxListeners(0)
    this.mirror = new Mirror(this.engine, {
      workspaces: () => this.emit('domain/changed', { domain: 'workspace' }),
      event: (name, args) => this.broadcast(name, args),
      projection: (id, changes) => {
        if (!this.team.own(id) || !changes.some(change => LIST_KEYS.has(change.key as string))) return
        this.emitter.emit('projection', { type: 'projection', sessionId: toRemote(id), changes })
      },
      request: frame => { void this.request(frame) },
    })
    this.team = new Team(this.engine, this.mirror, options.team, options.teamRoute, () => this.emit('domain/changed', { domain: 'workspace' }))
    this.jobRegistry = new Jobs(this.engine, this.stopping.signal, { toLocal }, error => options.log(`jobs: ${hostMessage(error)}`))
  }

  /** Follows the engine; resolves once its lists have been read. */
  async start(): Promise<void> {
    const { ready, lost } = this.mirror.open(this.stopping.signal)
    lost.catch(error => { if (!this.stopping.signal.aborted) this.options.lost(error) })
    const [, permissions, presets] = await Promise.all([
      ready, this.engine.call('permissionPresets/catalog').catch(() => ({})), this.engine.call('agentPresets/list').catch(() => ({})),
    ])
    this.permissions = record(permissions)
    this.takePresets(presets)
    await this.team.vet(this.stopping.signal)
  }

  close(): void {
    this.stopping.abort()
    this.team.close()
    this.emitter.removeAllListeners()
    this.receive = undefined
    this.held.clear()
  }

  // ── What the conversion listens to ──────────────────────────────────────

  private emit(name: string, ...args: unknown[]): void {
    for (const listener of this.emitter.listeners(name)) {
      try { listener(...args) } catch (error) { this.options.log(`${name}: ${hostMessage(error)}`) }
    }
  }

  private broadcast(name: string, args: unknown[]): void {
    const id = text(args[0])
    switch (name) {
      case 'api-session/added': {
        const row = this.mirror.rows.get(text(record(args[0]).sessionId) ?? '')
        // An own conversation is listed once its folder says it holds it (`domain/changed`).
        if (row && this.team.own(row.sessionId)) this.emit(name, this.row(row))
        break
      }
      case 'api-session/status': {
        if (!id) return
        if (this.mirror.isSubagent(id)) {
          const parent = this.mirror.rows.get(id)?.parentSessionId
          if (!parent) return
          if (args[1] === true) this.emit('subagent/start', { id, parentSessionId: this.out(parent), local: true })
          else this.emit('subagent/end', { id, parentSessionId: this.out(parent), stopReason: 'completed' })
        } else this.emit(name, toRemote(id), args[1] === true)
        break
      }
      case 'api-session/activity': if (id) this.emit(name, this.out(id), args[1]); break
      case 'api-session/removed':
        // Its Agent was let go of; while a folder holds it, it is still there to open.
        if (id && !this.mirror.workspaces.some(workspace => workspace.sessionIds.includes(id))) this.emit(name, this.out(id))
        break
      case 'llm/adapters-updated': case 'llm/models-updated':
        this.catalogRead = undefined
        this.emit('llm/adapters-updated')
        break
      case 'permission-presets/catalog-changed':
        void this.engine.call('permissionPresets/catalog').then(value => { this.permissions = record(value) }, () => undefined)
        break
      case 'commands/change': this.commandLists.clear(); break
      case 'settings/document-updated': this.emit(name, ...args); break
    }
  }

  private out(id: string): string { return this.mirror.isSubagent(id) ? id : toRemote(id) }

  private row(row: Row): Fields {
    return {
      ...row, sessionId: this.out(row.sessionId), running: this.mirror.running.get(row.sessionId) ?? row.running,
      ...(row.parentSessionId ? { parentSessionId: this.out(row.parentSessionId) } : {}),
      projections: { ...row.projections, values: this.mirror.state(row.sessionId) },
    }
  }

  // ── Approvals and questions ─────────────────────────────────────────────

  private readonly interactions: InteractionSource = (() => {
    const host = this
    return {
      attach(receive: (frame: Fields) => Promise<void>) { host.receive = receive },
      get connected() { return host.mirror.clientId !== undefined },
      reply: (eventId: string, outcome: InteractionOutcome) => host.reply(eventId, outcome),
    }
  })()

  private async reply(eventId: string, outcome: InteractionOutcome): Promise<void> {
    this.held.delete(eventId)
    const clientId = this.mirror.clientId
    if (!clientId || this.stopping.signal.aborted) throw new HostError('The engine is not connected')
    await this.engine.call('$events/result', { clientId, eventId, outcome })
  }

  /** The engine waits for every client's word on a request: one that is not shown to a computer is passed on. */
  private async request(frame: Fields): Promise<void> {
    const eventId = text(frame.eventId), agentId = text(frame.agentId)
    if (!eventId) return
    if (frame.type === 'cancel') {
      if (this.held.delete(eventId)) await this.receive?.(frame)
      return
    }
    try {
      if (!agentId || !REQUESTS.has(String(frame.event)) || this.held.has(eventId)) {
        if (!this.held.has(eventId)) await this.reply(eventId, { kind: 'next' })
        return
      }
      this.held.add(eventId)
      if (!this.mirror.rows.has(agentId)) await this.mirror.list(this.stopping.signal)
      const root = this.mirror.root(agentId)
      await this.team.vet(this.stopping.signal)
      const opened = this.team.own(root) && this.prepare && await Promise.race([
        this.prepare(toRemote(root)).then(() => true, () => false),
        new Promise<false>(resolve => { setTimeout(resolve, PREPARE_MS, false).unref?.() }),
      ])
      if (!this.held.has(eventId)) return
      if (opened && this.receive) await this.receive({ ...frame, agentId: this.out(agentId), request: await this.explained(record(frame.request)) })
      else await this.reply(eventId, { kind: 'next' })
    } catch (error) {
      this.options.log(`request: ${hostMessage(error)}`)
      if (this.held.has(eventId)) await this.reply(eventId, { kind: 'next' }).catch(() => undefined)
    }
  }

  /** An approval names the tool and why it asks; what it would run is in the call itself. */
  private async explained(request: Fields): Promise<Fields> {
    const callId = text(request.callId)
    if (!text(request.toolName) || !callId) return request
    // The call comes with the conversation's events, and may be a moment behind the request.
    for (const until = Date.now() + 1_000; !this.calls.has(callId) && Date.now() < until;) await new Promise(resolve => setTimeout(resolve, 25))
    const words = [text(request.reason), this.calls.get(callId)].filter(Boolean)
    return words.length === 0 ? request : { ...request, reason: words.join('\n\n') }
  }

  /** The latest calls, by id, in the words an approval shows. */
  private readonly calls = new Map<string, string>()
  private noteCall(value: unknown): void {
    const event = record(value), data = record(event.data), callId = text(data.callId)
    if (event.type !== 'tool/call' || !callId) return
    let args: unknown
    try { args = JSON.parse(String(data.arguments)) } catch { args = { input: text(data.arguments) } }
    const words = subject(args)
    if (!words) return
    this.calls.set(callId, words)
    if (this.calls.size > 200) this.calls.delete(this.calls.keys().next().value!)
  }

  // ── The engine's services, as the conversion names them ─────────────────

  private readonly services: Record<string, unknown> = {
    approval: true,
    userQuestions: true,
    attachments: { get imageLimits() { return DEFAULT_IMAGES } },
    fileUploads: {
      upload: (agent: LiveAgent, file: { data: string, name: string }, signal?: AbortSignal) =>
        this.engine.call('fileUploads/upload', { agentId: toLocal(agent.id), request: file }, signal),
    },
    subagents: {
      prompt: (request: Fields, signal?: AbortSignal) => this.engine.call('subagents/prompt', {
        request: { ...request, requestId: promptId(String(request.requestId), 'subagent', []) },
      }, signal),
      interruptByUser: (childSessionId: string) => { this.engine.call('subagents/interruptByUser', { childSessionId }).catch(error => this.options.log(`interrupt: ${hostMessage(error)}`)) },
    },
    commands: {
      find: (agent: LiveAgent, name: string) => this.commandLists.get(toLocal(agent.id))?.find(command => command.name === name),
      execute: (agent: LiveAgent, line: string, _attachments: unknown, signal?: AbortSignal) => this.execute(agent.id, line, signal),
    },
    agentPresets: {
      select: async (agent: LiveAgent, preset: string) => {
        await this.engine.call('agentPresets/select', { agentId: toLocal(agent.id), agentPreset: preset })
        await this.mirror.read(toLocal(agent.id))
      },
      presetForSession: (session: { id: string }) => text(this.mirror.state(toLocal(session.id)).agentPreset),
    },
    // Without `/permission` there is no way to set one from here.
    permissionPresets: { set: () => { throw new HostError('The permission level cannot be changed in this conversation') } },
    sessions: { flush: async (session: { id: string }) => { await this.planChange; await this.mirror.read(toLocal(session.id)) } },
  }
  private planChange: Promise<unknown> = Promise.resolve()

  readonly ctx = {
    get: (name: string): unknown => this.services[name],
    on: (name: string, listener: (...args: never[]) => void): (() => void) => {
      this.emitter.on(name, listener as (...args: unknown[]) => void)
      return () => { this.emitter.off(name, listener as (...args: unknown[]) => void) }
    },
    interactions: this.interactions,
  }

  private async execute(id: string, line: string, signal?: AbortSignal): Promise<unknown> {
    const value = await this.engine.call('commands/execute', { agentId: toLocal(id), line, submittedAttachments: [] }, signal)
    await this.mirror.read(toLocal(id)).catch(() => undefined)
    return value ?? undefined
  }

  readonly controller = {
    list: async (_request: unknown, signal?: AbortSignal) => {
      const rows = await this.mirror.list(signal)
      await this.team.vet(signal)
      return { items: rows.filter(row => row.origin === 'subagent' || this.team.own(row.sessionId)).map(row => this.row(row)) }
    },
    create: async (request: { workspaceId: string, agentPreset?: string }) => {
      const created = record(await this.engine.call('session/create', { request }))
      const id = text(created.sessionId)
      if (!id) throw new HostError('The engine made no conversation')
      // Known at once: its folder names it a moment later.
      this.mirror.workspaces.find(workspace => workspace.id === request.workspaceId)?.sessionIds.push(id)
      await this.team.vet()
      return { sessionId: toRemote(id) }
    },
    prompt: (request: { requestId: string, sessionId: string, content: { type: string }[] }, signal?: AbortSignal) => {
      const origins = request.content.filter(part => part.type !== 'text').map(() => 'file')
      return this.engine.call('session/prompt', { request: { ...request, sessionId: toLocal(request.sessionId), requestId: promptId(request.requestId, 'session', origins) } }, signal)
    },
    cancel: (request: { sessionId: string }) => this.engine.call('session/cancel', { request: { sessionId: toLocal(request.sessionId) } }),
    updateQueue: (request: { sessionId: string }) => this.engine.call('session/updateQueue', { request: { ...request, sessionId: toLocal(request.sessionId) } }),
    /** Only this conversation's model: `session/selectModel` would also make it the one new conversations start with. */
    selectModel: async (request: { sessionId: string, provider: string, model: string, reasoningEffort?: string }) => {
      const id = toLocal(request.sessionId)
      const { status, value } = await this.engine.request('/api/ios-host/session-model', {
        body: { sessionId: id, model: `${request.provider}/${request.model}`, ...(request.reasoningEffort ? { effort: request.reasoningEffort } : {}) },
      })
      if (status !== 200) throw new HostError(text(record(record(value).error).message) ?? 'The model could not be set')
      await this.mirror.read(id)
    },
    fork: async (request: { sessionId: string, atSeq?: number }) => {
      const forked = record(await this.engine.call('session/fork', { request: { ...request, sessionId: toLocal(request.sessionId) } }))
      const id = text(forked.sessionId)
      if (!id) throw new HostError('The engine made no copy')
      const source = this.mirror.workspaces.find(workspace => workspace.sessionIds.includes(toLocal(request.sessionId)))
      if (source && !source.sessionIds.includes(id)) source.sessionIds.push(id)
      await this.mirror.list()
      await this.team.vet()
      return { sessionId: toRemote(id) }
    },
    follow: (request: { address: { sessionId: string } }, signal: AbortSignal) => this.conversation('session/follow', request, signal),
    events: async (request: { address: { sessionId: string } }, signal?: AbortSignal) => {
      const page = record(await this.engine.call('session/events', { request: { ...request, address: { ...request.address, sessionId: toLocal(request.address.sessionId) } } }, signal))
      return { ...page, records: this.records(request.address.sessionId, page.records) }
    },
    /** What changes in the rows of the list, from the stream the mirror already follows. */
    control: (signal: AbortSignal): AsyncIterable<unknown> => this.listChanges(signal),
    projections: async (request: { sessionId: string }, signal?: AbortSignal) => ({ values: await this.mirror.read(toLocal(request.sessionId), signal) }),
  }

  private async* listChanges(signal: AbortSignal): AsyncGenerator<unknown> {
    const waiting: unknown[] = []
    let wake: (() => void) | undefined
    const take = (frame: unknown) => { waiting.push(frame); wake?.() }
    const stop = () => wake?.()
    this.emitter.on('projection', take)
    signal.addEventListener('abort', stop, { once: true })
    try {
      while (!signal.aborted) {
        if (waiting.length === 0) await new Promise<void>(resolve => { wake = resolve })
        yield* waiting.splice(0)
      }
    } finally {
      this.emitter.off('projection', take)
      signal.removeEventListener('abort', stop)
    }
  }

  private async* conversation(endpoint: string, request: { address: { sessionId: string } }, signal: AbortSignal): AsyncGenerator<Fields> {
    const own = { ...request, address: { ...request.address, sessionId: toLocal(request.address.sessionId) } }
    for await (const value of this.engine.stream(endpoint, { request: own }, signal)) {
      const frame = record(value)
      if (frame.type === 'snapshot') {
        const projections = record(frame.projections), values = record(projections.values)
        yield {
          ...frame, records: this.records(own.address.sessionId, frame.records),
          projections: { ...projections, values: { ...values, ...(values.inbox ? { inbox: restoreInbox(values.inbox) } : {}) } },
        }
      } else if (frame.type === 'event') { this.notePictures(own.address.sessionId, frame.event); this.noteCall(frame.event); yield { ...frame, event: restoreEvent(frame.event) } }
      else yield frame
    }
  }

  private records(sessionId: string, value: unknown): unknown[] {
    const records = Array.isArray(value) ? value : []
    for (const entry of records) { this.notePictures(toLocal(sessionId), record(entry).event); this.noteCall(record(entry).event) }
    return records.map(restoreRecord)
  }

  /** The engine hands a picture out for the Session that shows it, which its own record does not name. */
  private readonly pictureSessions = new Map<string, string>()
  private notePictures(sessionId: string, value: unknown): void {
    const data = record(record(value).data)
    const lists = [data.content, record(data.message).content, ...(Array.isArray(data.inserted) ? data.inserted.map(item => record(item).content) : [])]
    for (const list of lists) {
      for (const block of Array.isArray(list) ? list : []) {
        const id = text(record(record(block).attachment).attachmentId)
        if (!id) continue
        if (this.pictureSessions.size > 5_000) this.pictureSessions.delete(this.pictureSessions.keys().next().value!)
        this.pictureSessions.set(id, sessionId)
      }
    }
  }

  readonly workspaces = (() => {
    const host = this
    return {
      // The conversion lists what some folder holds: those in none stand in one without a name, only here.
      list: () => [
        ...host.team.workspaces.map(workspace => ({ ...workspace, sessionIds: workspace.sessionIds.filter(id => host.team.own(id)).map(toRemote) })),
        { id: '', path: '', title: '', createdAt: '', updatedAt: '', sessionIds: host.team.loose.map(toRemote) },
      ],
      get archivedSessionIds() { return [...host.mirror.archived].map(toRemote) },
      create: async (path: string) => {
        const known = host.team.workspaces.find(workspace => workspace.path === path)
        if (known) return known
        host.options.files.assertFolder(path)
        const made = host.mirror.noteWorkspace(record(await host.engine.call('workspace/create', { request: { path } })).workspace)
        if (!made) throw new HostError('The folder could not be opened')
        return made
      },
      archiveSession: (id: string) => host.engine.call('workspace/archiveSession', { request: { sessionId: toLocal(id) } }),
    }
  })()

  // ── The rest of DshHost ─────────────────────────────────────────────────

  readonly canRename = true

  async rename(id: string, title: string): Promise<string> {
    const accepted = record(await this.engine.call('session/rename', { request: { sessionId: toLocal(id), title } }))
    return text(accepted.title) ?? title
  }

  defaultModel(): Fields | undefined { return undefined }

  /** Whether a model takes images is the engine's to say, when a message with one arrives. */
  async imageInput(route: { model: string }): Promise<{ name: string, accepted: boolean }> { return { name: route.model, accepted: true } }
  async modelContextWindow(): Promise<number | undefined> { return undefined }

  live(id: string): LiveAgent | undefined {
    const own = toLocal(id), row = this.mirror.rows.get(own)
    const running = this.mirror.running.get(own)
    if (running === undefined && !row) return undefined
    const inbox = restoreInbox(this.mirror.state(own).inbox)
    return {
      id, status: running ? 'running' : 'idle',
      session: { id, header: { ...(row?.origin ? { origin: row.origin } : {}), ...(row?.parentSessionId ? { parentSession: this.out(row.parentSessionId) } : {}) } },
      inbox: { nextTurn: Array.isArray(inbox['next-turn']) ? inbox['next-turn'] as Fields[] : [] },
    }
  }

  async idle(id: string, timeoutMs: number): Promise<boolean> {
    const until = Date.now() + timeoutMs
    while (this.live(id)?.status === 'running') {
      if (Date.now() > until || this.stopping.signal.aborted) return false
      await new Promise(resolve => setTimeout(resolve, 30))
    }
    return true
  }

  /** The conversation with its commands read, which also has the engine load it. */
  async agent(id: string): Promise<LiveAgent> {
    await this.readCommands(id)
    return this.live(id) ?? { id, status: 'idle', session: { id, header: {} }, inbox: { nextTurn: [] } }
  }

  private async readCommands(id: string): Promise<Command[]> {
    const own = toLocal(id), held = this.commandLists.get(own)
    if (held) return held
    const list = await this.engine.call('commands/list', { agentId: own })
    const commands = (Array.isArray(list) ? list : []).map(record).filter(item => text(item.name)).map(item => ({
      name: item.name as string, description: text(item.description) ?? '', ...(text(record(item.input).hint) ? { input: { hint: record(item.input).hint as string } } : {}),
    }))
    this.commandLists.set(own, commands)
    return commands
  }

  async catalog(): Promise<unknown> {
    if (!this.catalogRead || Date.now() - this.catalogRead.at > CATALOG_MS) {
      const value = this.engine.call('session/modelCatalog')
      const read = { at: Date.now(), value }
      this.catalogRead = read
      value.catch(() => { if (this.catalogRead === read) this.catalogRead = undefined })
    }
    try { return await this.catalogRead.value } catch (error) {
      this.options.log(`models: ${hostMessage(error)}`)
      return undefined
    }
  }

  locale(): DshLocale { return this.options.locale }

  permissionChoices(locale = this.locale()) {
    const options = Array.isArray(this.permissions.options) ? this.permissions.options.map(record) : []
    return options.filter(option => text(option.value)).map(option => localizePermissionPreset(option.value as never, text(option.name) ?? String(option.value), text(option.description), locale))
  }
  defaultPermission(): string | undefined { return text(this.permissions.defaultPreset) }
  currentPermission(agent: LiveAgent | undefined): string | undefined {
    return agent && text(record(this.mirror.state(toLocal(agent.id)).permissions).currentValue)
  }

  private takePresets(value: unknown): void {
    const list = record(value).presets
    // A Bot's preset is not offered for a conversation, as in the app.
    this.presets = (Array.isArray(list) ? list : []).map(record).filter(preset => text(preset.id) && preset.id !== 'bot' && preset.broken !== true)
  }
  async presetChoices(locale = this.locale()) {
    this.takePresets(await this.engine.call('agentPresets/list').catch(() => ({ presets: this.presets })))
    return this.presets.map(preset => localizeAgentPreset((preset.id === 'chat' ? { ...preset, name: say('聊天模式'), description: say('聊天、联网搜索和画图，也能看你发的图片和文本文件。默认关闭思考，回复更快。读不了 PDF 和 Word，也用不了本机能力、浏览器和 Mini Apps，需要时换成标准模式。') } : preset) as never, locale))
  }
  defaultPreset(): string | undefined { return text(this.presets.find(preset => preset.isDefault === true)?.id) }
  async initialPreset(): Promise<string | undefined> { return this.defaultPreset() ?? text(this.presets[0]?.id) }

  planMode(agent: LiveAgent) {
    return {
      get: () => { const plan = record(this.mirror.state(toLocal(agent.id)).plan); return { active: plan.active === true, pending: plan.pending === true } },
      // Waited for by the caller through `sessions.flush`.
      set: (_agent: LiveAgent, active: boolean) => { this.planChange = this.execute(agent.id, active ? '/plan' : '/plan off'); this.planChange.catch(() => undefined) },
    }
  }

  agentTeams() {
    return {
      isEnabled: (agent: LiveAgent) => record(this.mirror.state(toLocal(agent.id)).agentTeam).enabled === true,
      setEnabled: async (agent: LiveAgent, enabled: boolean) => {
        await this.engine.call('agentTeams/setEnabled', { agentId: toLocal(agent.id), enabled })
        await this.mirror.read(toLocal(agent.id))
      },
    }
  }

  jobs() { return this.jobRegistry }

  async listSubagentDescendants(rootId: string): Promise<unknown[]> {
    const children = new Map<string, Row[]>()
    for (const row of this.mirror.rows.values()) {
      if (row.origin !== 'subagent' || !row.parentSessionId) continue
      children.set(row.parentSessionId, [...children.get(row.parentSessionId) ?? [], row])
    }
    const found: unknown[] = []
    const walk = (parent: string, depth: number) => {
      if (depth > 8 || found.length > 200) return
      for (const row of children.get(parent) ?? []) {
        found.push({
          id: row.sessionId, parentId: this.out(parent), depth, mode: 'unknown', activity: this.mirror.running.get(row.sessionId) ? 'running' : 'inactive',
          ...(text(this.mirror.state(row.sessionId).title) ? { label: this.mirror.state(row.sessionId).title } : {}),
        })
        walk(row.sessionId, depth + 1)
      }
    }
    walk(toLocal(rootId), 1)
    return found
  }

  presentCall(_agent: unknown, name: string, args: unknown) { return presentCall(name, args) }
  presentResult(): undefined { return undefined }

  async commands(agent: LiveAgent | undefined, _cwd: string): Promise<unknown[]> {
    if (!agent) return []
    const [commands, skills] = await Promise.all([
      this.readCommands(agent.id).catch(() => []),
      this.engine.call('skills/list', { request: { sessionId: toLocal(agent.id) } }).catch(() => ({})),
    ])
    const names = new Set(commands.map(command => command.name))
    const listed = record(skills).skills
    return [
      ...commands.map(command => ({ name: command.name, description: command.description, source: 'command', ...(command.input?.hint ? { inputHint: command.input.hint } : {}) })),
      ...(Array.isArray(listed) ? listed : []).map(record).filter(skill => text(skill.name) && !names.has(skill.name as string))
        .map(skill => ({ name: skill.name, description: text(skill.description) ?? '', source: 'skill' })),
    ]
  }

  async imageData(): Promise<undefined> { return undefined }

  /** A stored picture gets a path of its own, which only `aa.v3.Device/fs_read` answers (files.ts). */
  resolveAttachmentPath(kind: 'image' | 'file', attachment: Fields): string | undefined {
    const sessionId = this.pictureSessions.get(text(attachment.attachmentId) ?? '')
    return kind === 'image' && sessionId ? this.options.files.attachmentPath(attachment, sessionId) : undefined
  }

  usage(id: string): { used: number, size: number } | undefined {
    const pressure = record(this.mirror.state(toLocal(id)).contextPressure)
    const used = pressure.projectedTokens ?? pressure.pressureTokens, size = pressure.contextWindow
    return typeof used === 'number' && used >= 0 && typeof size === 'number' && size > 0 ? { used: Math.round(used), size: Math.round(size) } : undefined
  }
}

// ── The computer's own ids, put back into what the engine kept ─────────────

function restoreMessage(value: unknown): unknown {
  const message = record(value), source = record(message.source)
  return source.kind === 'user' && typeof source.rpcId === 'string' ? { ...message, source: { ...source, rpcId: clientMessageId(source.rpcId) } } : value
}
function restoreInbox(value: unknown): Fields {
  return Object.fromEntries(Object.entries(record(value)).map(([key, list]) => [key, Array.isArray(list) ? list.map(restoreMessage) : list]))
}
function restoreEvent(value: unknown): unknown {
  const event = record(value), data = record(event.data)
  if (event.type === 'user/message') return { ...event, data: restoreMessage(data) }
  return Array.isArray(data.inserted) ? { ...event, data: { ...data, inserted: data.inserted.map(restoreMessage) } } : value
}
function restoreRecord(value: unknown): unknown {
  const entry = record(value)
  return entry.type === 'event' ? { ...entry, event: restoreEvent(entry.event) } : value
}

export { AGENT_ID, EngineError }
