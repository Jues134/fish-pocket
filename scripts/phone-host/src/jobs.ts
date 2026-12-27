// The engine's background jobs, as its registry answers inside the engine: rows per
// conversation, and the output of a job someone looks at.
import type { EngineClient } from './engine-client.js'
import { record, text, type Fields } from './mirror.js'

interface Job { id: string, status: string, output: { total: number, earliest: number }, [key: string]: unknown }
interface Chunk { at: number, text: string, channel?: string, gapBefore?: true }
type JobEvent = { type: string, job: Job, [key: string]: unknown } | { type: 'output', id: string, owner: string, total: number }

const MAX_FOLLOWED = 24
const MAX_KEPT_CHARS = 512 * 1024
const DONE = new Set(['completed', 'killed', 'failed'])

interface Output { chunks: { from: number, chunk: Chunk }[], start: number, next: number, chars: number, lossy: boolean, stop: AbortController }

function jobOf(value: unknown, owner: string): Job | undefined {
  const row = record(value), output = record(row.output)
  if (!text(row.id) || !text(row.status)) return undefined
  return {
    ...row, id: row.id as string, status: row.status as string, kind: text(row.kind) ?? 'job', label: text(row.label) ?? '', owner,
    startedAt: typeof row.startedAt === 'number' ? row.startedAt : Date.now(),
    output: { total: typeof output.total === 'number' ? output.total : 0, earliest: typeof output.earliest === 'number' ? output.earliest : 0 },
  }
}

export class Jobs {
  private readonly bySession = new Map<string, { jobs: Map<string, Job>, stop: AbortController }>()
  private readonly outputs = new Map<string, Output>()
  private readonly listeners = new Set<(event: JobEvent) => void>()

  constructor(
    private readonly engine: EngineClient, private readonly signal: AbortSignal,
    private readonly names: { toLocal(id: string): string },
    private readonly closed: (error: unknown) => void,
  ) {}

  readonly events = {
    subscribe: (_filter: unknown, listener: (event: never) => void): (() => void) => {
      this.listeners.add(listener as (event: JobEvent) => void)
      return () => { this.listeners.delete(listener as (event: JobEvent) => void) }
    },
  }

  private emit(event: JobEvent): void { for (const listener of this.listeners) listener(event) }

  /** The jobs of a conversation; the first time it is asked about, they are followed from here on. */
  list(caller?: string): Job[] {
    if (!caller) return []
    const held = this.bySession.get(caller)
    if (held) return [...held.jobs.values()]
    if (this.bySession.size >= MAX_FOLLOWED) this.drop(this.bySession.keys().next().value!)
    const jobs = new Map<string, Job>(), stop = new AbortController()
    this.bySession.set(caller, { jobs, stop })
    void (async () => {
      const signal = AbortSignal.any([this.signal, stop.signal])
      for await (const frame of this.engine.stream('job/list', { request: { sessionId: this.names.toLocal(caller) } }, signal)) {
        const rows = record(frame).jobs
        const now = new Map((Array.isArray(rows) ? rows : []).map(row => jobOf(row, caller)).filter(job => job !== undefined).map(job => [job.id, job]))
        const before = new Map(jobs)
        jobs.clear()
        for (const [id, job] of now) jobs.set(id, job)
        for (const [id, job] of now) {
          const old = before.get(id)
          if (!old) this.emit({ type: DONE.has(job.status) ? 'settled' : 'registered', job, cause: 'exit', awaited: false })
          else if (!DONE.has(old.status) && DONE.has(job.status)) this.emit({ type: 'settled', job, cause: 'exit', awaited: false })
          else if (JSON.stringify(old) !== JSON.stringify(job)) this.emit({ type: job.status === 'stopping' ? 'stopping' : 'progress', job })
        }
        for (const [id, job] of before) if (!now.has(id)) this.emit({ type: 'removed', job })
      }
    })().catch(error => { this.bySession.delete(caller); if (!stop.signal.aborted && !this.signal.aborted) this.closed(error) })
    return []
  }

  private drop(caller: string): void {
    this.bySession.get(caller)?.stop.abort()
    this.bySession.delete(caller)
  }

  get(id: string, caller?: string): Job {
    const job = caller ? this.bySession.get(caller)?.jobs.get(id) : undefined
    if (!job) throw new Error(`unknown job ${id}`)
    return job
  }

  /** What a job printed since `from`, as far as it has arrived; asking starts following it. */
  readAt(id: string, from: number, caller?: string): { chunks: Chunk[], next: number, lossy: boolean } {
    this.get(id, caller)
    const key = `${caller}\0${id}`
    let output = this.outputs.get(key)
    if (!output) {
      const stop = new AbortController()
      const made: Output = output = { chunks: [], start: from, next: from, chars: 0, lossy: false, stop }
      if (this.outputs.size >= MAX_FOLLOWED) { const [oldest, held] = this.outputs.entries().next().value!; held.stop.abort(); this.outputs.delete(oldest) }
      this.outputs.set(key, made)
      void (async () => {
        const signal = AbortSignal.any([this.signal, stop.signal])
        for await (const value of this.engine.stream('job/follow', { request: { sessionId: this.names.toLocal(caller!), jobId: id, from } }, signal)) {
          const frame: Fields = record(value)
          if (frame.type !== 'output') continue
          const chunks = (Array.isArray(frame.chunks) ? frame.chunks : []).filter((chunk): chunk is Chunk => text(record(chunk).text) !== undefined)
          for (const chunk of chunks) {
            made.chunks.push({ from: made.next, chunk })
            made.chars += chunk.text.length
          }
          if (typeof frame.next === 'number') made.next = frame.next
          if (frame.lossy === true) made.lossy = true
          while (made.chars > MAX_KEPT_CHARS && made.chunks.length > 1) { made.chars -= made.chunks.shift()!.chunk.text.length; made.lossy = true }
          this.emit({ type: 'output', id, owner: caller!, total: made.next })
        }
      })().catch(() => { if (this.outputs.get(key) === made) this.outputs.delete(key) })
    }
    // Handed over once: whoever reads continues from `next`.
    const chunks = output.chunks.map(entry => entry.chunk), lossy = output.lossy
    output.chunks = []
    output.chars = 0
    output.lossy = false
    return { chunks, next: output.next, lossy }
  }

  /** The registry's answer is not waited for: the job's row says when it stopped. */
  kill(id: string, caller?: string): 'requested' {
    this.get(id, caller)
    this.engine.call('job/kill', { request: { sessionId: this.names.toLocal(caller!), jobId: id } }).catch(() => undefined)
    return 'requested'
  }
}
