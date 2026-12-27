// `aa.v3.DeviceAdmin`: what the account's server may do with this phone. It sees whether
// the phone is there and passes a computer's request to pair along; it never reaches a
// conversation, and the code both screens show never leaves the phone this way.
import { MeshCallError, mutates, query, service, z, type RpcContext } from 'meshcall'
import type { Pairings } from './pairing.js'

const Status = z.enum(['awaiting_allow', 'pending_reveal', 'awaiting_approval', 'approved', 'rejected', 'expired', 'invalidated'])
const PairingStatus = z.object({
  pairing_id: z.string(), device_id: z.string(), status: Status, expires_at: z.string(), d_pub: z.string().nullable(), nonce_d: z.string().nullable(),
}).meta({ id: 'DeviceAdminPairingStatusResponse' })

export interface AdminHost {
  readonly deviceId: string
  readonly deviceName: string
  readonly version: string
  readonly pairings: Pairings
  readonly startedAt: number
  /** Ends what one computer (or every one) has open. */
  drop(key?: string): number
  /** The account took this phone off its list. */
  removed(): void
}

@service('aa.v3.DeviceAdmin', { targeted: true, description: 'Management channel of a phone running Fish Pocket: ping and pairing.' })
export class DeviceAdminService {
  constructor(private readonly host: AdminHost) {}

  @query({
    description: 'Liveness check.',
    output: z.object({
      ok: z.literal(true), device_id: z.string().nullable(), device_name: z.string().nullable(), mode: z.enum(['normal', 'encrypted']).nullable(),
      connector_version: z.string(), server_time: z.string(), uptime_seconds: z.number().int().nonnegative(),
    }).meta({ id: 'DeviceAdminPingResponse' }),
  })
  async ping(_ctx: RpcContext) {
    return {
      ok: true as const, device_id: this.host.deviceId, device_name: this.host.deviceName, mode: 'encrypted' as const,
      connector_version: this.host.version, server_time: new Date().toISOString(),
      uptime_seconds: Math.max(0, Math.floor((Date.now() - this.host.startedAt) / 1000)),
    }
  }

  @mutates({
    description: 'Close the sessions of one paired client, or of every one; clients may reconnect.',
    idempotent: true, destructive: false,
    input: { client_pub_key: z.string().min(1).max(256).optional(), tunnel_id: z.string().min(1).max(256).optional(), reason: z.string().max(256).optional() },
    output: z.object({ closed: z.number().int().nonnegative() }).meta({ id: 'DeviceAdminCloseTunnelSessionsResponse' }),
  })
  async close_tunnel_sessions(client_pub_key: string | undefined, tunnel_id: string | undefined, _reason: string | undefined, _ctx: RpcContext) {
    // A closed tunnel ends its calls by itself (the Router tells the runtime).
    return { closed: tunnel_id !== undefined && client_pub_key === undefined ? 0 : this.host.drop(client_pub_key) }
  }

  @mutates({
    description: 'The account signed this device out: it stops and forgets its credentials.',
    idempotent: true, destructive: true,
    input: { reason: z.string().max(256).optional() },
    output: z.object({ ok: z.literal(true) }).meta({ id: 'DeviceAdminForceLogoutResponse' }),
  })
  async force_logout(_reason: string | undefined, _ctx: RpcContext) {
    setTimeout(() => this.host.removed(), 100).unref?.()
    return { ok: true as const }
  }

  @mutates({
    description: 'Pairing step 1: a computer asks, with its commitment; the user allows it on the phone. Only the account\'s owner may pair.',
    input: {
      pairing_id: z.string().min(1).max(128), c_pub: z.string().min(1).max(64), client_label: z.string().trim().min(1).max(128),
      commit: z.string().min(1).max(64), platform: z.string().max(32).optional(), role: z.enum(['owner', 'collaborator']).optional(),
      share_id: z.string().max(128).optional(), requester_user_id: z.string().max(128).optional(),
      requester_display_name: z.string().max(256).optional(), requester_email: z.string().max(320).optional(),
    },
    output: z.object({ device_id: z.string(), status: Status, expires_at: z.string() }).meta({ id: 'DeviceAdminPairingStartResponse' }),
  })
  async pairing_start(
    pairing_id: string, c_pub: string, client_label: string, commit: string, platform: string | undefined, role: 'owner' | 'collaborator' | undefined,
    share_id: string | undefined, requester_user_id: string | undefined, _name: string | undefined, _email: string | undefined, _ctx: RpcContext,
  ) {
    if (role === 'collaborator' || share_id !== undefined || requester_user_id !== undefined) {
      throw new MeshCallError('permission_denied', 'This device cannot be shared', { retryable: false, details: { reason: 'collaborator_forbidden' } })
    }
    const started = this.host.pairings.start({ id: pairing_id, clientPub: c_pub, label: client_label, commit, platform })
    return { device_id: this.host.deviceId, ...started }
  }

  @mutates({
    description: 'Pairing step 3: the computer shows its random number, checked against its commitment.',
    input: { pairing_id: z.string().min(1).max(128), nonce_c: z.string().min(1).max(64) },
    output: PairingStatus,
  })
  async pairing_reveal(pairing_id: string, nonce_c: string, _ctx: RpcContext) {
    this.host.pairings.reveal(pairing_id, nonce_c)
    return this.host.pairings.status(pairing_id)
  }

  @query({ description: 'How far a pairing is. Never returns the code.', input: { pairing_id: z.string().min(1).max(128) }, output: PairingStatus })
  async pairing_status(pairing_id: string, _ctx: RpcContext) {
    return this.host.pairings.status(pairing_id)
  }
}
