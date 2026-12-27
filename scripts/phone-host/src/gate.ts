// Who may call what. Two kinds of callers reach a device of Agents Anywhere: the server's
// control plane, which only gets `aa.v3.DeviceAdmin` (is it there, pairing), and computers
// through a tunnel sealed end to end, whose key the user let in on this phone. Everything
// else is refused: plain tunnels, people the account shares devices with, the server's own
// tools. Taking a computer off ends what it has open at once.
import { PermissionDeniedError, UnauthenticatedError, type E2EPeer, type RpcContext, type ServerCallNext, type ServerInterceptor } from 'meshcall'
import type { PairedClient } from './pairing.js'

const ADMIN_SERVICE = 'aa.v3.DeviceAdmin'
const NOISE_IK = 'Noise_IK_25519_AESGCM_SHA256'
/** Calls and live streams one computer may have open: its pages use a dozen or two. */
const MAX_OPEN_PER_CLIENT = 96

/** Tunnels opened for someone the account shares a device with carry `share:…` as who asked. */
const isShare = (principal: string | null | undefined) => typeof principal === 'string' && principal.trim().toLowerCase().startsWith('share:')

export interface Visitor { key: string, label: string }

export class Gate {
  private readonly clients = new Map<string, PairedClient>()
  private readonly open = new Map<string, Set<AbortController>>()

  constructor(clients: readonly PairedClient[], private readonly changed: () => void) {
    for (const client of clients) this.clients.set(client.key, client)
  }

  get list(): PairedClient[] { return [...this.clients.values()] }
  /** The computers with something open right now. */
  get connected(): string[] { return [...this.open].filter(([, calls]) => calls.size > 0).map(([key]) => key) }

  add(client: PairedClient): void {
    this.clients.set(client.key, client)
    this.changed()
  }

  /** Takes a computer off and ends everything it has open. */
  remove(key: string): boolean {
    const known = this.clients.delete(key)
    const calls = this.open.get(key)
    this.open.delete(key)
    for (const call of calls ?? []) {
      call.abort(new UnauthenticatedError('Client access was revoked', { retryable: false, details: { reason: 'client_revoked' } }))
    }
    if (known) this.changed()
    return known
  }

  /** Ends what `key` (or every computer) has open; it may come back. */
  drop(key?: string): number {
    let count = 0
    for (const [peer, calls] of [...this.open]) {
      if (key !== undefined && peer !== key) continue
      this.open.delete(peer)
      count += calls.size
      for (const call of calls) {
        call.abort(new UnauthenticatedError('Client sessions were closed by the device', { retryable: true, details: { reason: 'sessions_closed' } }))
      }
    }
    return count
  }

  /** Whether a computer's key may open a sealed tunnel to this phone. */
  readonly authorize = (peer: E2EPeer): boolean =>
    peer.protocol === NOISE_IK && !peer.pairingId && peer.tunnel?.sealed !== false
    && !isShare(peer.tunnel?.principal) && typeof peer.peerKey === 'string' && this.clients.has(peer.peerKey)

  /** MeshCall runs one chain for every service of a connection, so the split is made here. */
  readonly interceptor: ServerInterceptor = async (ctx, _request, next) => {
    if (ctx.service !== ADMIN_SERVICE) return this.fromClient(ctx, next)
    // The control plane's service: its own calls only, never one that came through a tunnel.
    if (ctx.tunnel || ctx.e2e || ctx.tokenPrincipal?.startsWith('mcp:') || ctx.metadata['aa-caller'] === 'mcp') {
      throw new PermissionDeniedError('Only the control plane may call this', { details: { reason: 'control_plane_only' } })
    }
    return next()
  }

  private async fromClient(ctx: RpcContext, next: ServerCallNext): Promise<unknown> {
    const key = this.visitor(ctx).key
    const calls = this.open.get(key) ?? new Set<AbortController>()
    if (calls.size >= MAX_OPEN_PER_CLIENT) {
      throw new PermissionDeniedError('Too many calls at once', { retryable: true, details: { reason: 'overloaded' } })
    }
    const call = new AbortController()
    const first = calls.size === 0
    calls.add(call)
    this.open.set(key, calls)
    if (first) this.changed()
    let stop: (() => void) | undefined
    try {
      return await Promise.race([
        next(),
        new Promise<never>((_resolve, reject) => {
          stop = () => reject(call.signal.reason as Error)
          call.signal.addEventListener('abort', stop, { once: true })
        }),
      ])
    } finally {
      if (stop) call.signal.removeEventListener('abort', stop)
      calls.delete(call)
      if (calls.size === 0 && this.open.get(key) === calls) {
        this.open.delete(key)
        this.changed()
      }
    }
  }

  /** The computer behind a call; refuses every other caller. */
  visitor(ctx: RpcContext): Visitor {
    const key = ctx.e2e?.peerKey
    if (!ctx.tunnel?.sealed || !key || ctx.e2e?.pairingId || isShare(ctx.tunnel.principal)) {
      throw new PermissionDeniedError('Authenticated E2E peer is required', { details: { reason: 'e2e_peer_required' } })
    }
    const client = this.clients.get(key)
    if (!client) throw new UnauthenticatedError('Client access was revoked', { retryable: false, details: { reason: 'client_revoked' } })
    return { key, label: client.label }
  }
}
