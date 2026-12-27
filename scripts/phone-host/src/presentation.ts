// One line for a tool call, as the engine's own tools describe themselves to its web page.
// That description is made inside the engine and is not part of a conversation's events, so
// the common tools are described here; any other shows its name and its input.
import { record, text } from './mirror.js'

interface CallView { title?: string, kind?: string, locations?: { path: string, line?: number }[] }

const clip = (value: string, limit = 160) => value.length > limit ? `${value.slice(0, limit - 1)}…` : value
const line = (value: unknown) => { const words = text(value); return words && clip(words.replace(/\s+/g, ' ').trim()) }

const TITLES: Record<string, (args: Record<string, unknown>) => CallView | undefined> = {
  bash: args => ({ title: line(args.description) ?? line(args.command) ?? 'bash', kind: 'execute' }),
  web_search: args => ({ title: line(args.query) ?? 'web_search', kind: 'search' }),
  web_fetch: args => ({ title: line(args.url) ?? 'web_fetch', kind: 'fetch' }),
  grep: args => ({ title: line(args.pattern) ?? 'grep', kind: 'search' }),
  glob: args => ({ title: line(args.pattern) ?? 'glob', kind: 'search' }),
  subagent: args => ({ title: line(args.description) ?? 'subagent', kind: 'other' }),
}
const FILE_TOOLS: Record<string, string> = { read: 'read', view: 'read', write: 'edit', edit: 'edit', apply_patch: 'edit', delete: 'delete' }

export function presentCall(name: string, args: unknown): CallView | undefined {
  const input = record(args)
  const known = TITLES[name]?.(input)
  if (known) return known
  const kind = FILE_TOOLS[name]
  const path = text(input.path) ?? text(input.file_path) ?? text(input.filePath)
  if (!kind || !path) return undefined
  return { title: `${name} ${clip(path)}`, kind, locations: [{ path }] }
}

const NOTES = new Set(['description', 'justification', 'sandbox_permissions', 'timeoutMs', 'run_in_background'])

/** What a call would do, in full: a person allows the command or the change, not a tool's name. */
export function subject(args: unknown, limit = 2_000): string | undefined {
  const input = record(args)
  const command = text(input.command)
  const rest = Object.entries(input).filter(([key, value]) => !NOTES.has(key) && value !== undefined && value !== '')
  const words = command ?? rest.map(([key, value]) => `${key}: ${typeof value === 'string' ? value : JSON.stringify(value)}`).join('\n')
  return words === '' ? undefined : clip(words, limit)
}
