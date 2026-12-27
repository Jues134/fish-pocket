// `aa.v3.Device` and `aa.v3.Agents` for a phone: what a computer lists beside its
// conversations. Only what a phone has: its name, its folders (DSH workspaces), the
// computers it let in, its one agent, and the files in the folders the user works in, to
// read. There is no terminal, no writing of files, no log and no preview here, and none of
// the calls about them exist: a client that asks gets
// `method_not_found`, as from an older device.
import { hostname, release } from 'node:os'
import { MeshCallError, mutates, query, service, stream, z, type RpcContext } from 'meshcall'
import { MAX_ATTACHMENT_BYTES, type Files } from './files.js'
import type { Gate } from './gate.js'

const Settings = z.object({
  idle_sleep_seconds: z.number().int().nonnegative().nullable(), sort_mode: z.enum(['recent', 'manual']), default_cwd: z.string().nullable(),
  device_name: z.string().nullable(), device_color: z.string().nullable(), telemetry_enabled: z.boolean().optional(),
}).meta({ id: 'DeviceSettings' })

const Info = z.object({
  device_id: z.string(), device_name: z.string(), device_color: z.string().nullable(), platform: z.enum(['macos', 'linux', 'windows']),
  arch: z.string(), hostname: z.string(), os_release: z.string(), node_version: z.string(), uptime_seconds: z.number().int().nonnegative(),
  max_rpc_file_bytes: z.number().int().positive(), connector_version: z.string(), mode: z.enum(['normal', 'encrypted']).nullable(),
  allow_mcp: z.boolean(), allow_local_mcp: z.boolean().optional(), allow_cloud_mcp: z.boolean().optional(), scratch_root: z.string(), settings: Settings,
}).meta({ id: 'DeviceInfo' })

const Project = z.object({
  id: z.string(), cwd: z.string(), name: z.string(), pinned: z.boolean(), sort_key: z.string(), archived: z.boolean(), manual: z.boolean(),
  created_at: z.string(), updated_at: z.string(),
}).meta({ id: 'ProjectRecord' })
export type ProjectRecord = z.infer<typeof Project>

const PairedClientInfo = z.object({
  client_pub_key: z.string(), client_label: z.string(), platform: z.string().nullable(), paired_at: z.string(), last_seen_at: z.string().nullable(),
  role: z.enum(['owner', 'collaborator']).optional(),
}).meta({ id: 'PairedClientInfo' })

const SessionMeta = z.object({
  id: z.string(), native_session_id: z.string(), agent_id: z.string(), cwd: z.string(), title: z.string(), pinned: z.boolean(), sort_key: z.string(),
  unread: z.boolean(), archived: z.boolean(), hidden: z.boolean(), created_at: z.string(), updated_at: z.string(),
  selections: z.record(z.string(), z.unknown()), layout: z.null(),
}).meta({ id: 'WorkbenchSessionMeta' })
export type SessionMetaRecord = z.infer<typeof SessionMeta>

const Entry = z.object({
  name: z.string(), path: z.string(), kind: z.enum(['dir', 'file', 'symlink', 'other']), is_dir: z.boolean(), is_symlink: z.boolean(),
  size_bytes: z.number().int().nonnegative(), mtime: z.string().nullable(),
}).meta({ id: 'FsEntry' })
const path = z.string().min(1).max(4_096)

const Watch = z.object({
  type: z.enum(['snapshot', 'settings_updated', 'projects_updated', 'paired_clients_updated', 'update_updated']),
  info: Info.optional(), projects: z.array(Project).optional(), paired_clients: z.array(PairedClientInfo).optional(),
}).meta({ id: 'DeviceWatchEvent' })

const Agent = z.object({
  agent_id: z.string(), name: z.string(), kind: z.enum(['builtin', 'custom']), protocol: z.enum(['acp', 'aap']), enabled: z.boolean(),
  status: z.enum(['disabled', 'starting', 'running', 'error']), sleeping: z.boolean(), restart_required: z.boolean(), last_error: z.string().nullable(),
  protocol_version: z.number().int().nullable(), started_at: z.string().nullable(), provider_id: z.string().nullable(),
  session_count: z.number().int().nonnegative(), installed: z.boolean(), program: z.string().nullable(), missing: z.string().nullable(),
  version: z.string().nullable(), website: z.string().nullable(), login: z.array(z.string()).nullable(),
  install_methods: z.array(z.object({ id: z.string(), command: z.string(), available: z.boolean() })), customized: z.boolean(), can_sign_out: z.boolean(),
  scratch_dirs: z.array(z.string()), default_scratch_dirs: z.array(z.string()), agy_app_data_dir: z.null(),
  auto_title: z.boolean().optional(), usage_supported: z.boolean(), cc_switch_supported: z.boolean(),
}).meta({ id: 'AgentInfo' })
type AgentInfo = z.infer<typeof Agent>

/** The phone's side of these two services: its engine's folders and conversations. */
export interface Phone {
  readonly deviceId: string
  readonly deviceName: string
  readonly version: string
  readonly model: string
  readonly engineVersion: string | undefined
  readonly startedAt: number
  readonly gate: Gate
  readonly lastSeen: ReadonlyMap<string, string>
  /** Until the engine's lists have been read once. */
  ready(signal: AbortSignal): Promise<void>
  projects(): ProjectRecord[]
  ensureProject(cwd: string): Promise<ProjectRecord>
  renameProject(id: string, name: string): Promise<ProjectRecord>
  sessionCount(): number
  sessionMeta(id: string): SessionMetaRecord
  renameSession(id: string, title: string): Promise<void>
  archiveSession(id: string, archived: boolean): Promise<void>
  pinSession(id: string, pinned: boolean): Promise<void>
  readonly files: Files
  /** Calls back after `projects`, `clients` or `info` changed. */
  onChange(listener: (what: 'projects' | 'clients' | 'info') => void): () => void
}

export const AGENT_ID = 'dsh'
export const AGENT_NAME = 'DeepSeek Harness'

@service('aa.v3.Device', { targeted: true, description: 'A phone running Fish Pocket: its name, folders and paired computers.' })
export class DeviceService {
  constructor(private readonly phone: Phone) {}

  private describe(): z.infer<typeof Info> {
    const { phone } = this
    return {
      device_id: phone.deviceId, device_name: phone.deviceName, device_color: null,
      // One of three, all computers': the server and the web client refuse the whole answer for
      // any other word. The model goes where the processor is shown, right after it.
      platform: 'macos', arch: phone.model, hostname: phone.deviceName || hostname(), os_release: release(), node_version: process.versions.node,
      uptime_seconds: Math.max(0, Math.floor((Date.now() - phone.startedAt) / 1000)), max_rpc_file_bytes: MAX_ATTACHMENT_BYTES,
      connector_version: phone.version, mode: 'encrypted', allow_mcp: false, allow_local_mcp: false, allow_cloud_mcp: false, scratch_root: phone.files.scratch,
      settings: { idle_sleep_seconds: null, sort_mode: 'recent', default_cwd: phone.projects()[0]?.cwd ?? null, device_name: phone.deviceName, device_color: null, telemetry_enabled: false },
    }
  }

  private clients(): z.infer<typeof PairedClientInfo>[] {
    return this.phone.gate.list.map(client => ({
      client_pub_key: client.key, client_label: client.label, platform: client.platform, paired_at: client.pairedAt,
      last_seen_at: this.phone.lastSeen.get(client.key) ?? null, role: 'owner' as const,
    }))
  }

  @query({ description: 'What this device is.', output: Info })
  async info(ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.describe()
  }

  @query({
    description: 'The folders conversations are in.',
    input: { include_archived: z.boolean().optional(), sort_mode: z.enum(['recent', 'manual']).optional() },
    output: z.object({ projects: z.array(Project) }).meta({ id: 'ProjectsListResponse' }),
  })
  async list_projects(_include_archived: boolean | undefined, _sort_mode: 'recent' | 'manual' | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return { projects: this.phone.projects() }
  }

  @mutates({ description: 'Open a folder that is already on this device.', idempotent: true, input: { cwd: z.string().min(1).max(4_096), name: z.string().max(256).optional() }, output: Project })
  async ensure_project(cwd: string, _name: string | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.ensureProject(cwd)
  }

  @mutates({
    description: 'Rename a folder.', idempotent: true,
    input: { id: z.string().min(1).max(256), name: z.string().trim().min(1).max(128).optional(), pinned: z.boolean().optional(), archived: z.boolean().optional() },
    output: Project,
  })
  async update_project(id: string, name: string | undefined, pinned: boolean | undefined, archived: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    if (name === undefined || pinned !== undefined || archived !== undefined) {
      throw new MeshCallError('unsupported_capability' as never, 'A phone\'s folders can only be renamed from here', { retryable: false })
    }
    return this.phone.renameProject(id, name)
  }

  @mutates({ description: 'Rename a conversation.', idempotent: true, input: { session_id: z.string().min(1).max(256), title: z.string().trim().min(1).max(512), also_agent: z.boolean().optional() }, output: SessionMeta })
  async rename_session(session_id: string, title: string, _also_agent: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    await this.phone.renameSession(session_id, title)
    return this.phone.sessionMeta(session_id)
  }

  @mutates({
    description: 'Archive a conversation, or bring it back.', idempotent: true,
    input: { session_id: z.string().min(1).max(256), archived: z.boolean(), also_agent: z.boolean().optional() }, output: SessionMeta,
  })
  async set_session_archived(session_id: string, archived: boolean, _also_agent: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    const meta = this.phone.sessionMeta(session_id)
    await this.phone.archiveSession(session_id, archived)
    return { ...meta, archived }
  }

  @mutates({ description: 'Unread marks stay on each client: nothing changes here.', idempotent: true, input: { session_id: z.string().min(1).max(256), unread: z.boolean().optional() }, output: SessionMeta })
  async mark_session_read(session_id: string, _unread: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.sessionMeta(session_id)
  }

  @mutates({ description: 'Pin a conversation, or let it go.', idempotent: true, input: { session_id: z.string().min(1).max(256), pinned: z.boolean() }, output: SessionMeta })
  async set_session_pinned(session_id: string, pinned: boolean, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    const meta = this.phone.sessionMeta(session_id)
    await this.phone.pinSession(session_id, pinned)
    return { ...meta, pinned }
  }

  @query({
    description: 'What is in a folder.', input: { dir_path: path, show_hidden: z.boolean().optional() },
    output: z.object({ path: z.string(), parent: z.string().nullable(), entries: z.array(Entry), truncated: z.boolean() }).meta({ id: 'FsListResponse' }),
  })
  async fs_list(dir_path: string, _show_hidden: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.files.list(dir_path)
  }

  @query({
    description: 'Files under a folder whose name contains the words.',
    input: { cwd: path, query: z.string().min(1).max(256), max_results: z.number().int().positive().optional() },
    output: z.object({ root: z.string(), entries: z.array(Entry), truncated: z.boolean() }).meta({ id: 'FsSearchResponse' }),
  })
  async fs_search(cwd: string, words: string, max_results: number | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.files.search(cwd, words, Math.min(max_results ?? 50, 200), ctx.signal)
  }

  @query({
    description: 'What a file is.', input: { file_path: path, include_sha256: z.boolean().optional() },
    output: z.object({
      path: z.string(), name: z.string(), kind: z.enum(['dir', 'file', 'symlink', 'other']), is_dir: z.boolean(), is_file: z.boolean(),
      size_bytes: z.number().int().nonnegative(), mtime: z.string(), sha256: z.string().nullable(),
    }).meta({ id: 'FsStatResponse' }),
  })
  async fs_stat(file_path: string, include_sha256: boolean | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.files.stat(file_path, include_sha256 === true)
  }

  @query({
    description: 'A file\'s contents, at most 5 MB at a time.',
    input: { file_path: path, max_bytes: z.number().int().positive().optional(), offset_bytes: z.number().int().nonnegative().optional() },
    output: z.object({
      path: z.string(), encoding: z.enum(['utf8', 'base64']), content: z.string(), size_bytes: z.number().int().nonnegative(),
      offset_bytes: z.number().int().nonnegative(), bytes_read: z.number().int().nonnegative(), truncated: z.boolean(), eof: z.boolean(), mtime: z.string(),
    }).meta({ id: 'FsReadResponse' }),
  })
  async fs_read(file_path: string, max_bytes: number | undefined, offset_bytes: number | undefined, ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return this.phone.files.read(file_path, max_bytes ?? 1024 * 1024, offset_bytes ?? 0)
  }

  @mutates({
    description: 'Keeps a file a message is about to be sent with, up to 10 MB.',
    input: { filename: z.string().min(1).max(1_024), data_base64: z.string(), session_id: z.string().max(256).optional(), cwd: z.string().max(4_096).optional() },
    output: z.object({ path: z.string(), uri: z.string(), size_bytes: z.number().int().nonnegative(), sha256: z.string() }).meta({ id: 'SavedFileResponse' }),
  })
  async save_attachment(filename: string, data_base64: string, _session_id: string | undefined, _cwd: string | undefined, _ctx: RpcContext) {
    return this.phone.files.save(filename, data_base64)
  }

  @query({ description: 'The computers this device let in.', output: z.object({ profile_id: z.string().nullable(), clients: z.array(PairedClientInfo) }).meta({ id: 'PairedClientsListResponse' }) })
  async list_paired_clients(_ctx: RpcContext) {
    return { profile_id: null, clients: this.clients() }
  }

  @mutates({
    description: 'Take a computer off this device.', idempotent: true, destructive: true,
    input: { client_pub_key: z.string().min(1).max(64) },
    output: z.object({ client_pub_key: z.string(), revoked: z.boolean() }).meta({ id: 'RevokePairedClientResponse' }),
  })
  async revoke_paired_client(client_pub_key: string, _ctx: RpcContext) {
    const known = this.phone.gate.list.some(client => client.key === client_pub_key)
    // After the answer is out: the computer may be taking itself off.
    if (known) setTimeout(() => this.phone.gate.remove(client_pub_key), 50)
    return { client_pub_key, revoked: known }
  }

  @stream({ description: 'What of the above changes.', output: Watch })
  async *watch(ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    const changed = new Set<'projects' | 'clients' | 'info'>()
    let wake: (() => void) | undefined
    const notify = () => { const go = wake; wake = undefined; go?.() }
    const stop = this.phone.onChange(what => { changed.add(what); notify() })
    ctx.signal.addEventListener('abort', notify, { once: true })
    try {
      yield { type: 'snapshot' as const, info: this.describe(), projects: this.phone.projects() }
      while (!ctx.signal.aborted) {
        if (changed.size === 0) await new Promise<void>(resolve => { wake = resolve })
        if (ctx.signal.aborted) return
        const now = [...changed]
        changed.clear()
        for (const what of now) {
          if (what === 'projects') yield { type: 'projects_updated' as const, projects: this.phone.projects() }
          else if (what === 'clients') yield { type: 'paired_clients_updated' as const, paired_clients: this.clients() }
          else yield { type: 'settings_updated' as const, info: this.describe() }
        }
      }
    } finally {
      stop()
    }
  }
}

@service('aa.v3.Agents', { targeted: true, description: 'The one agent of a phone running Fish Pocket.' })
export class AgentsService {
  constructor(private readonly phone: Phone) {}

  private describe(): AgentInfo {
    return {
      agent_id: AGENT_ID, name: AGENT_NAME, kind: 'builtin', protocol: 'aap', enabled: true, status: 'running', sleeping: false, restart_required: false,
      last_error: null, protocol_version: 1, started_at: new Date(this.phone.startedAt).toISOString(), provider_id: null, session_count: this.phone.sessionCount(),
      installed: true, program: 'dsh', missing: null, version: this.phone.engineVersion ?? null, website: null, login: null, install_methods: [], customized: false,
      can_sign_out: false, scratch_dirs: [], default_scratch_dirs: [], agy_app_data_dir: null, auto_title: true, usage_supported: false, cc_switch_supported: false,
    }
  }

  @query({ description: 'The agents of this device.', output: z.object({ agents: z.array(Agent) }).meta({ id: 'AgentsListResponse' }) })
  async list(ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    return { agents: [this.describe()] }
  }

  @mutates({ description: 'Looks for agents again; a phone has the one.', idempotent: true, output: z.object({ agents: z.array(Agent) }).meta({ id: 'AgentsListResponse' }) })
  async refresh_scan(ctx: RpcContext) {
    return this.list(ctx)
  }

  @mutates({
    description: 'Reads the conversations again; the list is always current here.', idempotent: true, input: { agent_id: z.string().max(128).optional() },
    output: z.object({ refreshed: z.array(z.string()), skipped: z.record(z.string(), z.string()) }).meta({ id: 'RefreshSessionsResponse' }),
  })
  async refresh_sessions(_agent_id: string | undefined, _ctx: RpcContext) {
    return { refreshed: [AGENT_ID], skipped: {} }
  }

  @stream({
    description: 'The agents of this device, and when one changes.',
    output: z.object({ type: z.enum(['snapshot', 'upsert']), agents: z.array(Agent).optional(), agent: Agent.optional() }).meta({ id: 'AgentsEvent' }),
  })
  async *watch(ctx: RpcContext) {
    await this.phone.ready(ctx.signal)
    yield { type: 'snapshot' as const, agents: [this.describe()] }
    await new Promise<void>(resolve => {
      if (ctx.signal.aborted) resolve()
      else ctx.signal.addEventListener('abort', () => resolve(), { once: true })
    })
  }
}
