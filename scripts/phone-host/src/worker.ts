// The thread that lets a computer reach this phone. The engine starts it when the user has
// turned that on and ends it when they turn it off, or when it stops answering
// (engine/plugins/ios-phone-host/supervisor.mjs). It shares nothing with the engine but
// the messages below and the engine's own address on this device.
import { parentPort, workerData, type MessagePort } from 'node:worker_threads'
import { DeviceAdminService } from './device-admin.js'
import { AgentsService, DeviceService } from './device.js'
import { Gate } from './gate.js'
import { Link, type LinkState, type Waits } from './link.js'
import { Pairings, plainLine, type PairedClient } from './pairing.js'
import { PhoneHost } from './phone.js'
import { languageOf } from './words.js'

interface Config {
  engineUrl: string, server: string, deviceId: string, deviceSecret: string, privateKey: string, publicKey: string, name: string
  version: string, model: string, engineVersion?: string, locale: string, home: string, inbox: string, teamRoute: string
  clients: PairedClient[], team: { workspaceId?: string, sessionIds: string[] }, waits?: Waits
}
type Ask =
  | { type: 'ping', n: number } | { type: 'nudge' } | { type: 'stop' } | { type: 'rename', name: string } | { type: 'revoke', key: string }
  | { type: 'pair', ask: number, id: string, decision: 'allow' | 'approve' | 'reject', code?: string }

function run(port: MessagePort, config: Config): void {
  const post = (message: Record<string, unknown>) => port.postMessage(message)
  const log = (level: 'info' | 'warn', message: string) => post({ type: 'log', level, message: plainLine(message, 300) })

  // A call that failed with nobody waiting for it concerns that call. An exception ends the
  // thread, and the engine starts another.
  process.on('unhandledRejection', error => log('warn', `unhandled: ${error instanceof Error ? error.message : 'rejection'}`))

  let link: Link | undefined
  let state: LinkState = { status: 'connecting' }
  const gate = new Gate(config.clients, () => { phone.clientsChanged(); report() })
  const phone = new PhoneHost({
    engineUrl: config.engineUrl, deviceId: config.deviceId, deviceName: config.name, version: config.version, model: config.model, engineVersion: config.engineVersion,
    // The two it lacks are filled in from words.ts, over the English.
    locale: (['zh', 'ja', 'es'] as const).find(locale => locale === languageOf(config.locale)) ?? 'en',
    home: config.home, inbox: config.inbox, team: config.team, teamRoute: config.teamRoute, gate, log,
  })
  const pairings = new Pairings({ deviceId: config.deviceId, devicePublicKey: config.publicKey, changed: () => report(), paired: client => gate.add(client) })

  let reporting = false
  /** What the app shows: together, once for everything that changed in one go. */
  function report(): void {
    if (reporting) return
    reporting = true
    setImmediate(() => {
      reporting = false
      post({ type: 'state', link: state, pairing: pairings.open, clients: gate.list, connected: gate.connected })
    })
  }

  const admin = new DeviceAdminService({
    deviceId: config.deviceId, get deviceName() { return phone.deviceName }, version: config.version, pairings, startedAt: phone.startedAt,
    drop: key => gate.drop(key), removed: () => post({ type: 'removed' }),
  })
  link = new Link({
    server: config.server, deviceId: config.deviceId, deviceSecret: config.deviceSecret, e2ePrivateKey: config.privateKey, e2ePublicKey: config.publicKey,
    version: config.version, gate, admin, services: [new DeviceService(phone), new AgentsService(phone)], hub: phone.aap, log,
    changed: next => { state = next; report() }, waits: config.waits,
  })

  port.on('message', (message: Ask) => {
    switch (message.type) {
      case 'ping': post({ type: 'pong', n: message.n }); break
      case 'nudge': link?.nudge(); break
      case 'rename': phone.rename(message.name); break
      case 'revoke': gate.remove(message.key); break
      case 'pair':
        try { post({ type: 'answer', ask: message.ask, ok: true, status: pairings.decide(message.id, message.decision, message.code) }) }
        catch (error) { post({ type: 'answer', ask: message.ask, ok: false, reason: (error as { details?: { reason?: string } }).details?.reason ?? 'internal' }) }
        break
      case 'stop':
        pairings.close()
        phone.close()
        // Ends this thread, whatever a connection still holds on to.
        void link?.stop().finally(() => process.exit(0))
        break
    }
  })

  report()
  link.start()
}

if (parentPort && (workerData as Partial<Config> | null)?.deviceId) run(parentPort, workerData as Config)

// For the tests of the packed file (engine/test/phone-host*.test.mjs).
export { Gate, Link, Pairings, PhoneHost }
export * from './ids.js'
export * from './sas.js'
export { fetchRouterToken } from './cloud.js'
export { EngineClient } from './engine-client.js'
export { DeviceAdminService } from './device-admin.js'
export { AgentsService, DeviceService } from './device.js'
export { LABELS, WORDS, languageOf } from './words.js'
