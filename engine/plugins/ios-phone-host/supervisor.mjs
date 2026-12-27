// Runs the thread that lets a computer reach this phone (host.mjs), and keeps the engine out
// of its trouble. Everything that talks to the other side lives in that thread: the
// connection, its encryption, what a computer asks for. Here it is only started, watched and
// ended, so whatever happens in it, the engine goes on as if a client had disconnected:
//
// - it throws or exits: started again, later each time, and left alone after a few in a row;
// - it stops answering (a loop that never ends): ended from outside after missed pings;
// - its memory grows: ended before the system takes the whole app down for it. V8's own limit
//   (`resourceLimits`) is no help: reaching it ends the process, not the thread.
//
// Nothing here waits for the thread without a limit, and none of its messages is trusted to
// have the right shape.
import { Worker } from 'node:worker_threads';

export const ENTRY = new URL('./host.mjs', import.meta.url);

const DEFAULTS = {
  pingMs: 10_000,
  /** Pings in a row without an answer before the thread counts as stuck. */
  missed: 3,
  /** The heap the thread may hold. It can grow by 200 MB in a second, so it is looked at each time the thread has run a while. */
  heapMb: 160,
  lookMs: 250,
  lookAfterMs: 100,
  stopMs: 1_500,
  askMs: 5_000,
  /** Waits between restarts; after the last one it stays down until it is turned on again. */
  restartMs: [2_000, 10_000, 30_000, 120_000, 300_000],
  /** Running this long means the last restart worked. */
  healthyMs: 10 * 60_000,
};

const STATUSES = new Set(['connecting', 'online', 'waiting', 'stopped']);
const TROUBLES = new Set(['offline', 'server', 'strange', 'signed-out', 'incompatible', 'internal']);
const PAIRING = new Set(['awaiting_allow', 'pending_reveal', 'awaiting_approval']);

const string = (value, limit = 200) => (typeof value === 'string' && value !== '' ? value.slice(0, limit) : null);
const list = (value) => (Array.isArray(value) ? value.slice(0, 200) : []);

/** The thread's report as the app reads it. */
export function readState(message) {
  const link = message.link ?? {};
  const pairing = message.pairing;
  return {
    status: STATUSES.has(link.status) ? link.status : 'connecting',
    trouble: TROUBLES.has(link.trouble) ? link.trouble : null,
    detail: string(link.detail),
    retryAt: string(link.retryAt, 40),
    pairing: pairing && PAIRING.has(pairing.status) && string(pairing.id)
      ? { id: string(pairing.id), status: pairing.status, label: string(pairing.label, 80) ?? '', platform: string(pairing.platform, 40), code: string(pairing.code, 16), expiresAt: string(pairing.expiresAt, 40) }
      : null,
    clients: list(message.clients).filter((client) => /^[A-Za-z0-9_-]{43}$/.test(client?.key ?? ''))
      .map((client) => ({ key: client.key, label: string(client.label, 80) ?? '', platform: string(client.platform, 40), pairedAt: string(client.pairedAt, 40) ?? '' })),
    connected: list(message.connected).filter((key) => typeof key === 'string'),
  };
}

const OFF = Object.freeze({ status: 'off', trouble: null, detail: null, retryAt: null, pairing: null, clients: [], connected: [] });

export class Supervisor {
  /**
   * @param {{changed: () => void, removed?: () => void, log?: (line: string) => void, entry?: URL | string,
   *   execArgv?: string[], limits?: Partial<typeof DEFAULTS>}} options
   */
  constructor({ changed, removed = () => {}, log = () => {}, entry = ENTRY, execArgv = [], limits = {} }) {
    Object.assign(this, { changed, removed, log, entry, execArgv });
    this.limits = { ...DEFAULTS, ...limits };
    this.state = OFF;
    this.asks = new Map();
    this.nextAsk = 1;
    this.crashes = 0;
  }

  set(state) {
    this.state = state;
    this.changed();
  }

  /** Starts it with `config`, in place of one that runs. */
  async start(config) {
    await this.stop();
    this.config = config;
    this.crashes = 0;
    this.launch();
  }

  launch() {
    clearTimeout(this.restart);
    if (!this.config) return;
    const { config } = this;
    // Computers let in since the settings were sent stay in through a restart.
    this.set({ ...OFF, status: 'connecting', clients: config.clients });
    let worker;
    try {
      worker = new Worker(this.entry, { workerData: config, execArgv: this.execArgv, trackUnmanagedFds: false, env: {}, name: 'phone-host' });
    } catch (error) {
      this.crashed(undefined, `did not start: ${error?.message}`);
      return;
    }
    this.worker = worker;
    this.startedAt = Date.now();
    worker.unref();
    worker.on('message', (message) => {
      if (this.worker !== worker) return;
      try { this.take(message); } catch (error) { this.log(`unreadable message: ${error?.message}`); }
    });
    worker.on('messageerror', () => this.log('unreadable message'));
    worker.on('error', (error) => this.crashed(worker, `failed: ${String(error?.message ?? error).slice(0, 200)}`));
    worker.on('exit', (code) => this.crashed(worker, `ended (${code})`));
    this.watch(worker);
  }

  take(message) {
    switch (message?.type) {
      case 'state': {
        const state = readState(message);
        this.config.clients = state.clients;
        this.set(state);
        break;
      }
      case 'pong': this.unanswered = 0; break;
      case 'answer': {
        const ask = this.asks.get(message.ask);
        this.asks.delete(message.ask);
        ask?.(message.ok === true ? { ok: true, status: string(message.status, 40) } : { ok: false, reason: string(message.reason, 60) ?? 'internal' });
        break;
      }
      case 'removed': this.removed(); break;
      case 'log': this.log(string(message.message, 300) ?? ''); break;
    }
  }

  watch(worker) {
    const { pingMs, missed, heapMb } = this.limits;
    this.unanswered = 0;
    let last = Date.now();
    clearInterval(this.pings);
    this.pings = setInterval(() => {
      if (this.worker !== worker) return;
      const now = Date.now();
      // The whole app was held in between (iOS suspends it): the thread had no time either.
      if (now - last > pingMs * 3) this.unanswered = 0;
      last = now;
      if (this.unanswered >= missed) {
        this.end(worker, 'stopped answering');
        return;
      }
      if (Date.now() - this.startedAt > this.limits.healthyMs) this.crashes = 0;
      this.unanswered += 1;
      worker.postMessage({ type: 'ping', n: now });
    }, pingMs);
    this.pings.unref?.();
    let ran = 0, looking = false;
    clearInterval(this.looks);
    this.looks = setInterval(async () => {
      if (looking || this.worker !== worker) return;
      const { idle, active } = worker.performance.eventLoopUtilization();
      if (idle < 0 || active - ran < this.limits.lookAfterMs) return;
      ran = active;
      looking = true;
      try {
        const heap = await worker.getHeapStatistics();
        const used = (heap.used_heap_size + heap.external_memory) / 2 ** 20;
        if (this.worker === worker && used > heapMb) this.end(worker, `held ${Math.round(used)} MB`);
      } catch { /* it ended first */ }
      looking = false;
    }, this.limits.lookMs);
    this.looks.unref?.();
  }

  end(worker, why) {
    this.crashed(worker, why);
    worker.terminate().catch(() => {});
  }

  /** The thread is gone, or about to be: another one follows, unless too many went before it. */
  crashed(worker, why) {
    if (worker !== undefined && this.worker !== worker) return;
    this.worker = undefined;
    this.clear();
    if (!this.config) return;
    this.log(why);
    const wait = this.limits.restartMs[this.crashes];
    this.crashes += 1;
    const { clients } = this.config;
    if (wait === undefined) {
      this.set({ ...OFF, status: 'stopped', trouble: 'internal', detail: why, clients });
      return;
    }
    this.set({ ...OFF, status: 'waiting', trouble: 'internal', detail: why, retryAt: new Date(Date.now() + wait).toISOString(), clients });
    this.restart = setTimeout(() => this.launch(), wait);
    this.restart.unref?.();
  }

  clear() {
    clearInterval(this.pings);
    clearInterval(this.looks);
    clearTimeout(this.restart);
    for (const answer of this.asks.values()) answer({ ok: false, reason: 'internal' });
    this.asks.clear();
  }

  /** Ends it. Resolves once the thread is gone, whatever it was doing. */
  async stop() {
    const { worker } = this;
    this.config = undefined;
    this.worker = undefined;
    this.clear();
    if (this.state !== OFF) this.set(OFF);
    if (!worker) return;
    const gone = new Promise((resolve) => worker.once('exit', resolve));
    worker.postMessage({ type: 'stop' });
    let timer;
    await Promise.race([gone, new Promise((resolve) => { timer = setTimeout(resolve, this.limits.stopMs); })]);
    clearTimeout(timer);
    await worker.terminate().catch(() => {});
  }

  /** The user's word on a pairing. */
  pair(id, decision, code) {
    const { worker } = this;
    if (!worker) return Promise.resolve({ ok: false, reason: 'off' });
    const ask = this.nextAsk++;
    return new Promise((resolve) => {
      const timer = setTimeout(() => { this.asks.delete(ask); resolve({ ok: false, reason: 'internal' }); }, this.limits.askMs);
      this.asks.set(ask, (answer) => { clearTimeout(timer); resolve(answer); });
      worker.postMessage({ type: 'pair', ask, id, decision, ...(code === undefined ? {} : { code }) });
    });
  }

  /** Takes a computer off, also while the thread is down. */
  revoke(key) {
    if (!this.config) return;
    this.config.clients = this.config.clients.filter((client) => client.key !== key);
    if (this.worker) this.worker.postMessage({ type: 'revoke', key });
    else this.set({ ...this.state, clients: this.config.clients });
  }

  /** The network is back or the app came to the front: no need to wait for the next try. */
  nudge() {
    if (this.worker) this.worker.postMessage({ type: 'nudge' });
    else if (this.config && this.state.status === 'waiting') this.launch();
  }

  rename(name) {
    if (!this.config) return;
    this.config.name = name;
    this.worker?.postMessage({ type: 'rename', name });
  }
}
