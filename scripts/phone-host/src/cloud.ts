// The one request the phone makes to the account's server by itself: its device secret
// for a short-lived token of the Router that carries the calls. Everything the server
// answers is checked before it is used.
import { LinkError } from './trouble.js'

export const ANSWER_MS = 15_000
const MAX_ANSWER_BYTES = 256 * 1024

export interface RouterToken { url: string, token: string, expiresAt: number }

/** A WebSocket address a token may be sent to: encrypted, or on this machine (tests). */
function routerAddress(value: unknown, server: URL): string | undefined {
  if (typeof value !== 'string' || value.length > 2_048) return undefined
  let url: URL
  try { url = new URL(value) } catch { return undefined }
  if (url.protocol === 'wss:') return value
  // A server the user runs without TLS keeps its Router the same way; one with TLS may not drop it.
  return url.protocol === 'ws:' && server.protocol === 'http:' ? value : undefined
}

async function readLimited(response: Response): Promise<string> {
  const chunks: Uint8Array[] = []
  let size = 0
  for await (const chunk of response.body ?? []) {
    size += (chunk as Uint8Array).byteLength
    if (size > MAX_ANSWER_BYTES) throw new LinkError('incompatible', 'the server sent far more than a token')
    chunks.push(chunk as Uint8Array)
  }
  return Buffer.concat(chunks).toString('utf8')
}

/** @param server - The API's address, `https://…/api/control`. */
export async function fetchRouterToken(
  server: string, deviceId: string, deviceSecret: string, signal: AbortSignal, answerMs = ANSWER_MS,
): Promise<RouterToken> {
  const base = new URL(server)
  const timeout = AbortSignal.timeout(answerMs)
  let response: Response
  let text: string
  try {
    response = await fetch(`${server.replace(/\/+$/, '')}/devices/router-token`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ device_id: deviceId, device_secret: deviceSecret }),
      redirect: 'error',
      signal: AbortSignal.any([signal, timeout]),
    })
    text = await readLimited(response)
  } catch (error) {
    if (error instanceof LinkError) throw error
    throw new LinkError('offline', timeout.aborted ? 'the server did not answer in time' : 'the server could not be reached')
  }
  let body: unknown
  try { body = JSON.parse(text) } catch { body = undefined }
  if (body === null || typeof body !== 'object') {
    // A sign-in page of the Wi-Fi, a proxy, a server being replaced: not a word from the
    // account's server, so nothing is decided from one of these alone (Link counts them).
    throw new LinkError(response.status >= 500 ? 'server' : 'strange', `something else answered (${response.status})`)
  }
  if (response.status === 401) {
    // Only the account's server, in its own words, says that it does not know this phone any more:
    // the app then forgets the phone's keys and the computers it let in. A 401 of something in
    // between says nothing about the phone, and a 404 is an address that moved.
    if ((body as { code?: unknown }).code === 'unauthenticated') throw new LinkError('signed-out', 'the server refused this phone')
    throw new LinkError('strange', 'something else asked to sign in')
  }
  if (response.status === 408 || response.status === 429 || response.status >= 500) {
    throw new LinkError('server', `the server answered ${response.status}`)
  }
  if (!response.ok) throw new LinkError('incompatible', `the server answered ${response.status}`)
  const { tokens } = body as { tokens?: unknown }
  for (const entry of Array.isArray(tokens) ? tokens.slice(0, 16) : []) {
    const { router_url: url, token, expires_at: expires } = (entry ?? {}) as Record<string, unknown>
    const address = routerAddress(url, base)
    if (address === undefined || typeof token !== 'string' || token === '' || token.length > 16_384) continue
    const until = typeof expires === 'string' ? Date.parse(expires) : Number.NaN
    return { url: address, token, expiresAt: Number.isFinite(until) ? until : Date.now() + 5 * 60_000 }
  }
  throw new LinkError('incompatible', 'the server gave no usable token')
}
