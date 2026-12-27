// The code both screens show while a computer pairs with this phone, as Agents Anywhere 3
// computes it (contracts/aa-v3/sas-vectors.json, Apache-2.0): eight characters of Crockford
// Base32 taken from a hash of both public keys and both random numbers. Whoever sits between
// the two cannot make both screens show the same code.
import { createHash } from 'node:crypto'

const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

function framed(text: string): Buffer {
  const bytes = Buffer.from(text, 'utf8')
  const length = Buffer.alloc(4)
  length.writeUInt32BE(bytes.length)
  return Buffer.concat([length, bytes])
}

const hash = (tag: string, parts: readonly (string | Uint8Array)[]): Buffer =>
  createHash('sha256').update(Buffer.concat([framed(tag), ...parts.map(part => typeof part === 'string' ? framed(part) : part)])).digest()

/** 32 bytes of unpadded base64url, or undefined. */
export function bytes32(value: string): Uint8Array | undefined {
  if (!/^[A-Za-z0-9_-]{43}$/.test(value)) return undefined
  const bytes = Buffer.from(value, 'base64url')
  return bytes.length === 32 && bytes.toString('base64url') === value ? new Uint8Array(bytes) : undefined
}

/** What a computer commits to before either side shows its random number. */
export function sasCommit(input: { deviceId: string, pairingId: string, clientPub: Uint8Array, nonceC: Uint8Array }): Buffer {
  return hash('aa-v3/sas/commit', [input.deviceId, input.pairingId, input.clientPub, input.nonceC])
}

/** The code, `XXXX-XXXX`. */
export function sasCode(input: {
  deviceId: string, pairingId: string, clientPub: Uint8Array, devicePub: Uint8Array, nonceC: Uint8Array, nonceD: Uint8Array,
}): string {
  const digest = hash('aa-v3/sas/code', [input.deviceId, input.pairingId, input.clientPub, input.devicePub, input.nonceC, input.nonceD])
  let bits = 0n
  for (const byte of digest.subarray(0, 5)) bits = bits << 8n | BigInt(byte)
  let code = ''
  for (let shift = 35n; shift >= 0n; shift -= 5n) code += ALPHABET[Number(bits >> shift & 31n)]
  return `${code.slice(0, 4)}-${code.slice(4)}`
}
