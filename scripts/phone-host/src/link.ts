// The phone's one connection outwards: a token from the account's server, then a
// WebSocket to its Router, over which computers call this phone's services. The phone
// only ever dials out. When the connection goes, another try follows, later each time;
// when the server refuses this phone or speaks something else than this version
// understands, it stays down until the app says otherwise (`nudge`).
import { createAapMeshServices, type AapHandler } from './aap.js'
import { MeshCallError, Mesh, ProtocolError, Router, UnauthenticatedError, type RpcLogger, type RunningServer } from 'meshcall'
import { fetchRouterToken } from './cloud.js'
import type { DeviceAdminService } from './device-admin.js'
import type { AgentsService, DeviceService } from './device.js'
import type { Gate } from './gate.js'
import { FINAL, LinkError, type Trouble } from './trouble.js'

const CONTROL_SERVICE = 'aa.v3.Control'
const PRESENCE_MS = 20_000
const HANDSHAKE_MS = 15_000
/** The largest message either way: a 10 MB attachment in base64 fits. */
const MAX_FRAME_BYTES = 16 * 1024 * 1024
/** Answers in a row from something that is not the server, before the link stops asking. */
const MAX_STRANGE = 4
const RETRY_FIRST_MS = 2_000
const RETRY_LONGEST_MS = 5 * 60_000
/** A connection this old was a good one: the next loss starts from the shortest wait again. */
const HEALTHY_MS = 60_000

export type LinkStatus = 'connecting' | 'online' | 'waiting' | 'stopped'
export interface LinkState { status: LinkStatus, trouble?: Trouble, detail?: string, retryAt?: string }

/** The waits of a link; tests of a server that misbehaves use shorter ones. */
export interface Waits { answerMs?: number, handshakeMs?: number, retryFirstMs?: number }

export interface LinkOptions {
  waits?: Waits
  server: string
  deviceId: string
  deviceSecret: string
  e2ePrivateKey: string
  e2ePublicKey: string
  version: string
  gate: Gate
  admin: DeviceAdminService
  services: readonly [DeviceService, AgentsService]
  hub: AapHandler
  log: (level: 'info' | 'warn', message: string) => void
  changed: (state: LinkState) => void
}

/** Says nothing by itself: MeshCall's own lines may quote what a peer sent. */
const silent: RpcLogger = { log() {}, debug() {}, info() {}, warning() {}, error() {}, bind() { return silent } } as unknown as RpcLogger

/** What an error of the connection means for the next try. */
export function troubleOf(error: unknown): LinkError {
  if (error instanceof LinkError) return error
  // Never the message of a peer: it is shown and logged on this side.
  // Bytes this version cannot read, or an address that takes no such connection: a Router that
  // moved on, or something else in its place. One alone decides nothing (Link counts them).
  if ((error as Error | null)?.name === 'FrameDecodeError') return new LinkError('strange', 'the router answered in another form')
  const refused = /^Unexpected server response: (\d{3})$/.exec((error as Error | null)?.message ?? '')?.[1]
  if (refused) return new LinkError(refused.startsWith('5') || refused === '408' || refused === '429' ? 'server' : 'strange', `the router answered ${refused}`)
  if (error instanceof ProtocolError) return new LinkError('incompatible', 'the router speaks another version')
  if (error instanceof UnauthenticatedError) return new LinkError('server', 'the router refused the token')
  if (error instanceof MeshCallError) {
    if (String(error.code) === 'permission_denied') return new LinkError('incompatible', 'the router refused what this phone offers')
    return new LinkError('server', `the router answered ${String(error.code)}`)
  }
  const code = (error as { code?: unknown } | null)?.code
  return new LinkError('offline', typeof code === 'string' && /^[A-Z_]+$/.test(code) ? `the connection failed (${code})` : 'the connection failed')
}

function sleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise(resolve => {
    if (signal.aborted) { resolve(); return }
    const done = () => { clearTimeout(timer); signal.removeEventListener('abort', done); resolve() }
    const timer = setTimeout(done, ms)
    signal.addEventListener('abort', done, { once: true })
  })
}

export class Link {
  private readonly stopping = new AbortController()
  private running: Promise<void> | undefined
  private wake = new AbortController()
  private failures = 0
  private strange = 0
  state: LinkState = { status: 'connecting' }

  constructor(private readonly options: LinkOptions) {}

  private set(state: LinkState): void {
    this.state = state
    this.options.changed(state)
  }

  start(): void {
    this.running ??= this.run().catch(error => {
      this.options.log('warn', `link ended: ${troubleOf(error).message}`)
      this.set({ status: 'stopped', trouble: 'internal', detail: 'the link ended' })
    })
  }

  /**
   * The network is back, or the app came to the front: the next try is now. A link that stopped
   * because nothing it understood answered gets one more: the server may have been in the middle
   * of being replaced.
   */
  nudge(): void {
    if (this.state.status === 'waiting') {
      this.failures = 0
      this.wake.abort()
    } else if (this.state.status === 'stopped' && this.state.trouble === 'incompatible' && !this.stopping.signal.aborted) {
      this.strange = MAX_STRANGE - 1
      this.running = undefined
      this.start()
    }
  }

  async stop(): Promise<void> {
    this.stopping.abort()
    this.wake.abort()
    await Promise.race([this.running, sleep(3_000, new AbortController().signal)])
  }

  private async run(): Promise<void> {
    const { signal } = this.stopping
    while (!signal.aborted) {
      this.set({ status: 'connecting' })
      const startedAt = Date.now()
      let trouble: LinkError
      try {
        await this.connected(signal)
        trouble = new LinkError('offline', 'the connection was lost')
      } catch (error) {
        trouble = troubleOf(error)
      }
      if (signal.aborted) return
      this.strange = trouble.trouble === 'strange' ? this.strange + 1 : 0
      if (this.strange >= MAX_STRANGE) trouble = new LinkError('incompatible', trouble.message)
      this.options.log('warn', `not connected: ${trouble.trouble}, ${trouble.message}`)
      this.options.gate.drop()
      if (FINAL.has(trouble.trouble)) {
        this.set({ status: 'stopped', trouble: trouble.trouble, detail: trouble.message })
        return
      }
      this.failures = Date.now() - startedAt > HEALTHY_MS ? 0 : this.failures + 1
      const longest = Math.min(RETRY_LONGEST_MS, (this.options.waits?.retryFirstMs ?? RETRY_FIRST_MS) * 2 ** Math.min(this.failures, 20))
      // Spread out: a server that comes back is not met by every phone at once.
      const wait = Math.round(longest * (0.5 + Math.random() / 2))
      this.wake = new AbortController()
      this.set({ status: 'waiting', trouble: trouble.trouble, detail: trouble.message, retryAt: new Date(Date.now() + wait).toISOString() })
      await sleep(wait, AbortSignal.any([signal, this.wake.signal]))
    }
  }

  /** Resolves when a connection that worked is gone; throws when there was none. */
  private async connected(signal: AbortSignal): Promise<void> {
    const { options } = this
    const token = await fetchRouterToken(options.server, options.deviceId, options.deviceSecret, signal, options.waits?.answerMs)
    if (signal.aborted) return
    const mesh = new Mesh(new Router(token.url), {
      token: token.token, reconnect: { enabled: false }, maxFrameSize: MAX_FRAME_BYTES, handshakeTimeoutMs: options.waits?.handshakeMs ?? HANDSHAKE_MS, logger: silent,
    } as ConstructorParameters<typeof Mesh>[1])
    let serving: RunningServer | undefined
    const presenceEnd = new AbortController()
    try {
      const common = { instanceId: options.deviceId, accessLog: false, logger: silent, interceptors: [options.gate.interceptor] }
      mesh.mount(options.admin, common)
      mesh.mount(...options.services, ...createAapMeshServices(options.hub), {
        ...common, acceptTunnels: true, requireE2E: true, requireE2EPeer: true,
        e2ePrivateKey: options.e2ePrivateKey, authorizeE2EPeer: options.gate.authorize,
      })
      serving = await mesh.startServing({ instanceId: options.deviceId, accessLog: false, logger: silent, maxInflight: 256 })
      if (signal.aborted) return
      this.set({ status: 'online' })
      options.log('info', 'online')
      const presence = this.presence(mesh, AbortSignal.any([signal, presenceEnd.signal]))
      let presenceError: unknown
      presence.catch(error => { presenceError = error })
      // The runtime reports a lost connection by no longer holding it.
      while (!signal.aborted && serving.server.routerConnected) {
        if (presenceError !== undefined) throw presenceError
        await sleep(1_000, signal)
      }
    } finally {
      presenceEnd.abort()
      await Promise.race([
        (async () => {
          await serving?.close({ drain: false }).catch(() => undefined)
          await mesh.close().catch(() => undefined)
        })(),
        sleep(2_000, new AbortController().signal),
      ])
    }
  }

  /** Tells the server this phone is there. Its reports carry nothing of what is on it. */
  private async presence(mesh: Mesh, signal: AbortSignal): Promise<void> {
    const { options } = this
    let failures = 0
    while (!signal.aborted) {
      const startedAt = Date.now()
      try {
        await mesh.clientStream(CONTROL_SERVICE, 'presence', {}, (async function* () {
          while (!signal.aborted) {
            yield {
              device_id: options.deviceId, platform: 'macos', connector_version: options.version, mode_hint: 'encrypted',
              sent_at: new Date().toISOString(), e2e_public_key_hint: options.e2ePublicKey,
            }
            await sleep(PRESENCE_MS, signal)
          }
        })())
      } catch (error) {
        if (signal.aborted) return
        if (error instanceof MeshCallError && String(error.code) === 'method_not_found') {
          throw new LinkError('incompatible', 'the server takes no presence reports')
        }
        failures = Date.now() - startedAt > HEALTHY_MS ? 1 : failures + 1
        if (failures >= 5) throw error
      }
      await sleep(Math.min(30_000, 1_000 * 2 ** failures), signal)
    }
  }
}
