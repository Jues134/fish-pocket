// Names the phone and a computer use for the same thing.
import { AGENT_ID } from './device.js'

const PREFIX = `${AGENT_ID}:`

/** Agents Anywhere names a conversation `<agent>:<the agent's own id>`. A subagent's Session is no conversation there: its id stays. */
export const toRemote = (id: string): string => id.startsWith(PREFIX) ? id : PREFIX + id
export const toLocal = (id: string): string => id.startsWith(PREFIX) ? id.slice(PREFIX.length) : id

// A prompt sent from a computer: `fp:session:remote:<attachments>:<the computer's id for it>`, the
// format of the app's own prompts (app/DshIOS/Models/PromptRequest.swift). The computer finds its
// message again by its own id, so that is put back when the conversation is read.
const PROMPT = /^fp:(?:session|subagent):remote:[^:]*:(.+)$/
const PLAIN = /^[A-Za-z0-9_-]{1,96}$/

export function promptId(clientMessageId: string, chat: 'session' | 'subagent', origins: readonly string[]): string {
  const id = PLAIN.test(clientMessageId) ? clientMessageId : `~${Buffer.from(clientMessageId.slice(0, 256)).toString('base64url')}`
  return `fp:${chat}:remote:${origins.join(',')}:${id}`
}

export function clientMessageId(requestId: string): string {
  const id = PROMPT.exec(requestId)?.[1]
  if (id === undefined) return requestId
  return id.startsWith('~') ? Buffer.from(id.slice(1), 'base64url').toString('utf8') : id
}
