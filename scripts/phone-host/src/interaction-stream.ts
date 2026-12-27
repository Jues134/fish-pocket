// Stands in for dsh-agent-bridge's own stream of approvals and questions, which reads it
// inside the engine. The engine sends every such request to every client on its events
// stream and takes the first answer: the app keeps showing it, and a computer may answer it
// too. What is not for a computer is passed on at once (`WireHost.request`).
export type InteractionOutcome = { kind: 'next' } | { kind: 'result', value: unknown }
  | { kind: 'rejected', error: { name: string, code: string, message: string } }

type Receive = (frame: Record<string, unknown>) => Promise<void>
export interface InteractionSource {
  attach(receive: Receive): void
  readonly connected: boolean
  reply(eventId: string, outcome: InteractionOutcome): Promise<void>
}

export class InteractionStream {
  private readonly source: InteractionSource

  constructor(ctx: unknown, receive: Receive) {
    this.source = (ctx as { interactions: InteractionSource }).interactions
    this.source.attach(receive)
  }

  get available(): boolean { return this.source.connected }
  /** Requests are held here until their conversation is open, so none waits in the engine unseen. */
  waiting(): boolean { return false }
  reconnect(): void { /* nothing was passed on that would have to come again */ }
  reply(eventId: string, outcome: InteractionOutcome): Promise<void> { return this.source.reply(eventId, outcome) }
  async close(): Promise<void> { /* the host closes the stream */ }
}
