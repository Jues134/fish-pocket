// The engine's own local interface, used from the phone-host thread the way the app's
// native pages use it: HTTP calls and one WebSocket that carries the live streams
// (EngineClient.swift, StreamMux.swift). Nothing here runs in the engine's thread, so
// whatever goes wrong here is, to the engine, a client that went away.
import { randomUUID } from 'node:crypto'
import WebSocket from 'ws'

/** The longest a call may take before it is given up. */
const CALL_TIMEOUT_MS = 30_000
/** The largest answer read from the engine; a longer one is refused, not collected. */
const MAX_ANSWER_BYTES = 48 * 1024 * 1024
/** How much of a stream may wait for a slow reader before the stream is ended. */
const MAX_WAITING_ITEMS = 5_000

/** What the engine answered instead of a result: its code and its own words. */
export class EngineError extends Error {
  constructor(readonly code: string, message: string, readonly reason?: string) {
    super(message)
    this.name = 'EngineError'
  }
}

type Fields = Record<string, unknown>
const fields = (value: unknown): Fields =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Fields : {}

function failure(value: unknown): EngineError {
  const error = fields(value)
  return new EngineError(
    typeof error.code === 'string' ? error.code : 'engine/failed',
    typeof error.message === 'string' && error.message ? error.message : 'The engine refused the request',
    typeof error.reason === 'string' ? error.reason : undefined,
  )
}

interface Follower { push(item: unknown): void, end(error?: Error): void }

export class EngineClient {
  private readonly base: string
  private readonly token: string
  private cookie: string | undefined
  private signingIn: Promise<string> | undefined
  private socket: WebSocket | undefined
  private opening: Promise<WebSocket> | undefined
  private readonly followers = new Map<string, Follower>()
  private closed = false

  /** @param url - The engine's address with its access token, `http://127.0.0.1:<port>/?token=…`. */
  constructor(url: string) {
    const parsed = new URL(url)
    if (!['127.0.0.1', 'localhost', '[::1]'].includes(parsed.hostname)) throw new Error('not a local engine')
    this.token = parsed.searchParams.get('token') ?? ''
    this.base = parsed.origin
  }

  /** The token is exchanged once for the session cookie every request carries. */
  private signIn(): Promise<string> {
    if (this.cookie) return Promise.resolve(this.cookie)
    this.signingIn ??= (async () => {
      try {
        const response = await fetch(`${this.base}/?token=${encodeURIComponent(this.token)}`, {
          redirect: 'manual', signal: AbortSignal.timeout(CALL_TIMEOUT_MS),
        })
        await response.body?.cancel()
        const cookie = response.headers.getSetCookie().map(line => line.split(';', 1)[0]!).join('; ')
        if (!cookie) throw new EngineError('engine/unauthorized', 'The engine gave no session')
        this.cookie = cookie
        return cookie
      } finally {
        this.signingIn = undefined
      }
    })()
    return this.signingIn
  }

  /** One request to one of the engine's routes; the answer as JSON. */
  async request(path: string, init: { method?: string, body?: unknown, signal?: AbortSignal } = {}): Promise<{ status: number, value: unknown }> {
    if (this.closed) throw new EngineError('engine/closed', 'The engine client is closed')
    const cookie = await this.signIn()
    const timeout = AbortSignal.timeout(CALL_TIMEOUT_MS)
    const response = await fetch(this.base + path, {
      method: init.method ?? 'POST',
      headers: { cookie, ...(init.body === undefined ? {} : { 'content-type': 'application/json' }) },
      ...(init.body === undefined ? {} : { body: JSON.stringify(init.body) }),
      signal: init.signal ? AbortSignal.any([init.signal, timeout]) : timeout,
    })
    if (response.status === 401) this.cookie = undefined
    const chunks: Uint8Array[] = []
    let size = 0
    for await (const chunk of response.body ?? []) {
      size += (chunk as Uint8Array).byteLength
      if (size > MAX_ANSWER_BYTES) throw new EngineError('engine/too-large', 'The engine sent more than can be read')
      chunks.push(chunk as Uint8Array)
    }
    const text = Buffer.concat(chunks).toString('utf8')
    let value: unknown
    try { value = JSON.parse(text) } catch { value = undefined }
    return { status: response.status, value }
  }

  /** A call to one of the engine's methods, `session/list` for one. */
  async call<T = unknown>(method: string, args: Fields = {}, signal?: AbortSignal): Promise<T> {
    const rpcId = randomUUID()
    const { status, value } = await this.request(`/api/${method}`, {
      body: { type: 'client-request', rpcId, method, payload: { args } }, ...(signal ? { signal } : {}),
    })
    const result = fields(fields(value).result)
    if (result.ok === true) return result.value as T
    if (result.ok === false) throw failure(result.error)
    throw new EngineError(status === 401 ? 'engine/unauthorized' : 'engine/unreadable', `The engine answered ${status}`)
  }

  private connect(): Promise<WebSocket> {
    if (this.socket?.readyState === WebSocket.OPEN) return Promise.resolve(this.socket)
    this.opening ??= (async () => {
      try {
        const cookie = await this.signIn()
        const socket = new WebSocket(`${this.base.replace(/^http/, 'ws')}/api/remote.mux`, {
          headers: { cookie, origin: this.base }, maxPayload: MAX_ANSWER_BYTES, handshakeTimeout: 10_000,
        })
        await new Promise<void>((resolve, reject) => {
          socket.once('open', () => resolve())
          socket.once('error', reject)
          socket.once('close', () => reject(new EngineError('engine/closed', 'The engine closed the connection')))
        })
        if (this.closed) { socket.terminate(); throw new EngineError('engine/closed', 'The engine client is closed') }
        socket.on('error', () => undefined)
        socket.on('message', data => this.receive(String(data)))
        socket.on('close', () => {
          if (this.socket === socket) this.socket = undefined
          const waiting = [...this.followers.values()]
          this.followers.clear()
          for (const follower of waiting) follower.end(new EngineError('engine/closed', 'The engine closed the connection'))
        })
        this.socket = socket
        return socket
      } finally {
        this.opening = undefined
      }
    })()
    return this.opening
  }

  private receive(text: string): void {
    let frame: Fields
    try { frame = fields(JSON.parse(text)) } catch { return }
    const id = typeof frame.streamId === 'string' ? frame.streamId : ''
    const follower = this.followers.get(id)
    if (!follower) return
    if (frame.type === 'item') { follower.push(frame.value ?? frame.item ?? frame.payload); return }
    this.followers.delete(id)
    follower.end(frame.type === 'error' ? failure(frame.error) : undefined)
  }

  /** Follows one of the engine's streams until `signal` ends it, the engine does, or the connection drops. */
  async *stream(endpoint: string, args: Fields = {}, signal?: AbortSignal): AsyncGenerator<unknown> {
    if (signal?.aborted) return
    const socket = await this.connect()
    const streamId = randomUUID()
    const waiting: unknown[] = []
    let done = false
    let error: Error | undefined
    let wake: (() => void) | undefined
    const notify = () => { const go = wake; wake = undefined; go?.() }
    const cancel = () => {
      if (this.followers.delete(streamId) && socket.readyState === WebSocket.OPEN) {
        socket.send(JSON.stringify({ type: 'cancel', streamId }))
      }
      done = true
      notify()
    }
    this.followers.set(streamId, {
      push: item => {
        waiting.push(item)
        // A reader this far behind reads the state afresh rather than every change it missed.
        if (waiting.length > MAX_WAITING_ITEMS) { error = new EngineError('engine/slow-reader', 'Too far behind the engine'); waiting.length = 0; cancel() }
        notify()
      },
      end: reason => { done = true; error = reason; notify() },
    })
    signal?.addEventListener('abort', cancel, { once: true })
    try {
      socket.send(JSON.stringify({ type: 'open', streamId, endpoint, payload: { args } }))
      while (true) {
        while (waiting.length > 0) {
          if (signal?.aborted) return
          yield waiting.shift()
        }
        if (done) break
        await new Promise<void>(resolve => { wake = resolve })
      }
      if (error && !signal?.aborted) throw error
    } finally {
      signal?.removeEventListener('abort', cancel)
      cancel()
    }
  }

  close(): void {
    if (this.closed) return
    this.closed = true
    this.socket?.terminate()
    this.socket = undefined
  }
}
