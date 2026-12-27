// Why the phone is not reachable, in the words the app shows for it (ComputerAccess.swift).

/**
 * - `offline`: the server did not answer; tried again later.
 * - `server`: it answered that it cannot serve right now; tried again later.
 * - `strange`: something that is not the server answered; after a few in a row the link stops as `incompatible`.
 * - `signed-out`: the server does not know this phone any more. Stops.
 * - `incompatible`: it answers in a way this version does not understand. Stops.
 * - `internal`: something failed on this side; tried again later.
 */
export type Trouble = 'offline' | 'server' | 'strange' | 'signed-out' | 'incompatible' | 'internal'

export class LinkError extends Error {
  constructor(readonly trouble: Trouble, message: string) {
    super(message)
    this.name = 'LinkError'
  }
}

/** Troubles another try cannot change: the link stays down until the app says otherwise. */
export const FINAL: ReadonlySet<Trouble> = new Set(['signed-out', 'incompatible'])
