// The person's own conversations. A Bot's chats, the groups' and their members' are Sessions
// of the same engine; a computer is not shown them (the app shows them on its Bot page, not
// in the conversation list). A Session is only listed once it is known not to be one of them:
// ds-bot answers late after a start, and makes new Sessions for a Bot that the app hears of a
// moment later.
import type { EngineClient } from './engine-client.js'
import { record, text, type Fields, type Mirror } from './mirror.js'

/** Where ds-bot makes the team's folder, unless the user moves it (`KnownTeam` in the app). */
const TEAM_FOLDER = '/.dsh/bot/workspace'
const RETRY_MS = 3_000

export interface KnownTeam { workspaceId?: string | undefined, sessionIds: readonly string[] }

/** The Sessions in ds-bot's `state`, as the app reads it (`KnownTeam.init`). */
export function teamSessions(state: Fields): string[] {
  const list = (value: unknown) => Array.isArray(value) ? value.map(record) : []
  const all = (value: unknown) => Array.isArray(value) ? value : []
  const ids = [
    ...list(state.bots).flatMap(bot => [bot.sessionId, ...all(bot.parts)]),
    ...list(state.rooms).flatMap(room => [room.sessionId, ...all(room.parts), ...all(room.ownParts)]),
  ]
  return ids.filter((id): id is string => typeof id === 'string' && id !== '')
}

export class Team {
  private readonly theirs = new Set<string>()
  private readonly cleared = new Set<string>()
  private workspaceId: string | undefined
  private reading: Promise<boolean> | undefined
  private timer: ReturnType<typeof setTimeout> | undefined
  private closed = false

  constructor(
    private readonly engine: EngineClient, private readonly mirror: Mirror, known: KnownTeam,
    /** The engine-side half, which sees the tools a running Session has. */
    private readonly route: string,
    private readonly changed: () => void,
  ) {
    for (const id of known.sessionIds) this.theirs.add(id)
    this.workspaceId = known.workspaceId
  }

  private folder(workspace: { id: string, path: string }): boolean { return workspace.id === this.workspaceId || workspace.path.endsWith(TEAM_FOLDER) }

  /** Whether a conversation is known to be the person's own. */
  own(id: string): boolean {
    if (this.theirs.has(id) || !this.cleared.has(id)) return false
    return this.mirror.state(id).agentPreset !== 'bot'
  }

  get workspaces() { return this.mirror.workspaces.filter(workspace => !this.folder(workspace)) }

  /** The person's conversations in no folder (the app lists them as 未分组). */
  get loose(): string[] {
    const filed = new Set(this.mirror.workspaces.flatMap(workspace => workspace.sessionIds))
    return [...this.mirror.rows.values()].filter(row => row.origin !== 'subagent' && !filed.has(row.sessionId) && this.own(row.sessionId)).map(row => row.sessionId)
  }

  /** Decides about every conversation not decided yet. Those it cannot tell stay unlisted and are asked again. */
  async vet(signal?: AbortSignal): Promise<void> {
    for (const workspace of this.mirror.workspaces) if (this.folder(workspace)) for (const id of workspace.sessionIds) this.theirs.add(id)
    const all = () => new Set([
      ...this.mirror.workspaces.flatMap(workspace => workspace.sessionIds),
      ...[...this.mirror.rows.values()].filter(row => row.origin !== 'subagent' && !row.blank).map(row => row.sessionId),
    ])
    const unknown = () => [...all()].filter(id => !this.theirs.has(id) && !this.cleared.has(id))
    const asked = unknown()
    if (asked.length === 0) return
    this.reading ??= this.read(asked, signal).finally(() => { this.reading = undefined })
    if (await this.reading) {
      // The stream says nothing of a new Session that has not begun; its preset is asked for.
      const unsaid = asked.filter(id => !this.theirs.has(id) && this.mirror.state(id).agentPreset === undefined)
      while (unsaid.length > 0) await Promise.all(unsaid.splice(0, 16).map(id => this.mirror.read(id, signal).catch(() => undefined)))
      for (const id of asked) if (!this.theirs.has(id)) this.cleared.add(id)
      return
    }
    if (this.closed) return
    clearTimeout(this.timer)
    this.timer = setTimeout(() => { if (unknown().length > 0) this.changed() }, RETRY_MS)
  }

  /** Whether ds-bot answered for all of `ids`. */
  private async read(ids: string[], signal?: AbortSignal): Promise<boolean> {
    const ask = async (path: string, body: unknown) => {
      const { status, value } = await this.engine.request(path, { body, ...(signal ? { signal } : {}) })
      if (status !== 200) throw new Error(`the engine answered ${status}`)
      return record(value)
    }
    try {
      const running = await ask(this.route, { sessionIds: ids })
      for (const id of Array.isArray(running.sessionIds) ? running.sessionIds : []) if (text(id)) this.theirs.add(id)
      if (running.bots === false) return true
      const answer = await ask('/api/bot', { endpoint: 'state', payload: {} })
      if (answer.ok !== true) return false
      const state = record(answer.value)
      this.workspaceId = text(state.workspaceId) ?? this.workspaceId
      for (const id of teamSessions(state)) this.theirs.add(id)
      for (const workspace of this.mirror.workspaces) if (this.folder(workspace)) for (const id of workspace.sessionIds) this.theirs.add(id)
      return true
    } catch {
      return false
    }
  }

  close(): void { this.closed = true; clearTimeout(this.timer) }
}
