// A computer asking to be let in. The steps are Agents Anywhere 3's (its connector's
// sas-pairing.ts, Apache-2.0): the computer commits to a random number, the user allows
// the exchange here, both sides show the same code, and only the user's word on this
// phone lets the computer's key in. One at a time; too many that fail in a row close the
// door for a while. Unlike a computer, a phone is never paired with a collaborator.
import { randomBytes, timingSafeEqual } from 'node:crypto'
import { MeshCallError } from 'meshcall'
import { bytes32, sasCode, sasCommit } from './sas.js'

export const PAIRING_TTL_MS = 120_000
const MAX_FAILURES = 5
const FAILURE_WINDOW_MS = 10 * 60_000
const LOCKOUT_MS = 10 * 60_000
const REMEMBERED = 64

export type PairingStatus =
  | 'awaiting_allow' | 'pending_reveal' | 'awaiting_approval' | 'approved' | 'rejected' | 'expired' | 'invalidated'

const OPEN: ReadonlySet<PairingStatus> = new Set(['awaiting_allow', 'pending_reveal', 'awaiting_approval'])

/** A computer that may read and drive this phone's conversations. */
export interface PairedClient { key: string, label: string, platform: string | null, pairedAt: string }

/** What the app shows of a pairing. */
export interface PairingView { id: string, status: PairingStatus, label: string, platform: string | null, code: string | null, expiresAt: string }

interface Pairing {
  id: string
  status: PairingStatus
  label: string
  platform: string | null
  clientPub: Uint8Array
  key: string
  commit: Uint8Array
  nonceD: Uint8Array | undefined
  code: string | null
  expiresAt: number
}

const refused = (code: string, reason: string, message: string, extra: Record<string, unknown> = {}, retryable = false) =>
  new MeshCallError(code as never, message, { retryable, details: { reason, ...extra } })

/** What the server, or whoever speaks through it, wants shown on this phone: one short line of plain text. */
export function plainLine(value: string, limit: number): string {
  return [...value.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/gu, ' ').replace(/\s+/gu, ' ').trim()].slice(0, limit).join('')
}

export class Pairings {
  private readonly all = new Map<string, Pairing>()
  private failures: number[] = []
  private lockedUntil = 0
  private timer: ReturnType<typeof setTimeout> | undefined

  constructor(private readonly options: {
    deviceId: string
    devicePublicKey: string
    changed: () => void
    /** The user let this computer in. */
    paired: (client: PairedClient) => void
    now?: () => number
  }) {}

  private now(): number { return this.options.now?.() ?? Date.now() }

  private expire(): void {
    const now = this.now()
    for (const pairing of this.all.values()) {
      if (OPEN.has(pairing.status) && now >= pairing.expiresAt) this.end(pairing, 'expired')
    }
    this.failures = this.failures.filter(at => now - at < FAILURE_WINDOW_MS)
  }

  private end(pairing: Pairing, status: PairingStatus): void {
    pairing.status = status
    pairing.code = null
    if (status !== 'approved') {
      const now = this.now()
      this.failures = [...this.failures.filter(at => now - at < FAILURE_WINDOW_MS), now]
      if (this.failures.length >= MAX_FAILURES) {
        this.lockedUntil = now + LOCKOUT_MS
        this.failures = []
      }
    }
    this.options.changed()
  }

  /** The pairing the user has to say something about, if any. */
  get open(): PairingView | null {
    this.expire()
    for (const pairing of this.all.values()) {
      if (!OPEN.has(pairing.status)) continue
      const { id, status, label, platform, code } = pairing
      return { id, status, label, platform, code, expiresAt: new Date(pairing.expiresAt).toISOString() }
    }
    return null
  }

  private find(id: string): Pairing {
    this.expire()
    const pairing = this.all.get(id)
    if (!pairing) throw refused('not_found', 'pairing_not_found', 'Unknown pairing')
    return pairing
  }

  start(input: { id: string, clientPub: string, label: string, platform?: string | undefined, commit: string }): { status: PairingStatus, expires_at: string } {
    this.expire()
    const now = this.now()
    if (now < this.lockedUntil) {
      const seconds = Math.max(1, Math.ceil((this.lockedUntil - now) / 1000))
      throw refused('resource_exhausted', 'pairing_rate_limited', 'Too many pairings failed; try again later', { retry_after_seconds: seconds }, true)
    }
    if (this.open) {
      throw refused('resource_exhausted', 'pairing_in_progress', 'Another pairing is already in progress for this device', { max_concurrent: 1 }, true)
    }
    if (input.id.length > 128 || this.all.has(input.id)) throw refused('invalid_argument', 'pairing_id_reused', 'This pairing id was already used')
    const clientPub = bytes32(input.clientPub)
    const commit = bytes32(input.commit)
    if (!clientPub || !commit) throw refused('invalid_argument', 'invalid_base64url', 'Expected 32 bytes of base64url')
    const pairing: Pairing = {
      id: input.id, status: 'awaiting_allow', label: plainLine(input.label, 60) || 'Agents Anywhere',
      platform: input.platform ? plainLine(input.platform, 32) || null : null,
      clientPub, key: input.clientPub, commit, nonceD: undefined, code: null, expiresAt: now + PAIRING_TTL_MS,
    }
    this.all.set(pairing.id, pairing)
    for (const [id, old] of this.all) {
      if (this.all.size <= REMEMBERED) break
      if (!OPEN.has(old.status)) this.all.delete(id)
    }
    this.watchExpiry(pairing)
    this.options.changed()
    return { status: pairing.status, expires_at: new Date(pairing.expiresAt).toISOString() }
  }

  private watchExpiry(pairing: Pairing): void {
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.expire(), Math.max(1, pairing.expiresAt - this.now()) + 50)
    this.timer.unref?.()
  }

  reveal(id: string, nonce: string): void {
    const pairing = this.find(id)
    if (pairing.status === 'awaiting_allow') throw refused('failed_precondition', 'pairing_not_allowed', 'Pairing must be allowed on the phone first')
    if (pairing.status === 'expired') throw refused('failed_precondition', 'pairing_expired', 'Pairing has expired')
    if (pairing.status !== 'pending_reveal' || !pairing.nonceD) throw refused('failed_precondition', 'pairing_already_revealed', 'Pairing was already revealed or closed')
    const nonceC = bytes32(nonce)
    if (!nonceC) throw refused('invalid_argument', 'invalid_base64url', 'Expected 32 bytes of base64url')
    const { deviceId } = this.options
    if (!timingSafeEqual(sasCommit({ deviceId, pairingId: id, clientPub: pairing.clientPub, nonceC }), pairing.commit)) {
      this.end(pairing, 'invalidated')
      throw refused('unauthenticated', 'sas_commit_mismatch', 'SAS commit mismatch')
    }
    pairing.code = sasCode({
      deviceId, pairingId: id, clientPub: pairing.clientPub, devicePub: bytes32(this.options.devicePublicKey)!, nonceC, nonceD: pairing.nonceD,
    })
    pairing.status = 'awaiting_approval'
    this.options.changed()
  }

  /** What the computer may know: never the code, and this phone's key only once the user allowed the exchange. */
  status(id: string): { pairing_id: string, device_id: string, status: PairingStatus, expires_at: string, d_pub: string | null, nonce_d: string | null } {
    const pairing = this.find(id)
    const shared = pairing.nonceD !== undefined && ['pending_reveal', 'awaiting_approval', 'approved'].includes(pairing.status)
    return {
      pairing_id: id, device_id: this.options.deviceId, status: pairing.status, expires_at: new Date(pairing.expiresAt).toISOString(),
      d_pub: shared ? this.options.devicePublicKey : null,
      nonce_d: shared ? Buffer.from(pairing.nonceD!).toString('base64url') : null,
    }
  }

  /** The user's word on this phone. `code` is the one they were shown: a pairing that changed underneath is not approved. */
  decide(id: string, decision: 'allow' | 'approve' | 'reject', code?: string): PairingStatus {
    const pairing = this.find(id)
    if (decision === 'reject') {
      if (OPEN.has(pairing.status)) this.end(pairing, 'rejected')
    } else if (decision === 'allow' && pairing.status === 'awaiting_allow') {
      pairing.nonceD = new Uint8Array(randomBytes(32))
      pairing.status = 'pending_reveal'
      pairing.expiresAt = this.now() + PAIRING_TTL_MS
      this.watchExpiry(pairing)
      this.options.changed()
    } else if (decision === 'approve' && pairing.status === 'awaiting_approval' && pairing.code !== null && pairing.code === code) {
      this.options.paired({ key: pairing.key, label: pairing.label, platform: pairing.platform, pairedAt: new Date(this.now()).toISOString() })
      this.end(pairing, 'approved')
    } else {
      throw refused('failed_precondition', 'pairing_wrong_step', `The pairing is ${pairing.status}`)
    }
    return pairing.status
  }

  close(): void { clearTimeout(this.timer) }
}
