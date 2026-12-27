// Lets a computer reach the conversations on this phone, through the person's own account of
// Agents Anywhere 3 (docs/remote-control.md). Off until the app sends settings, which it
// does only when the user turned it on: until then this file is all there is of it, and none
// of what it needs is loaded, connected or running.
//
//   POST /api/ios-phone-host/config   settings, or null to turn it off   → state
//   GET  /api/ios-phone-host/state?after=<revision>                      → state, once it is another
//   POST /api/ios-phone-host/pair     { id, decision, code? }            → { ok, status | reason }
//   POST /api/ios-phone-host/revoke   { key }                            → state
//   POST /api/ios-phone-host/nudge                                       → state
//   POST /api/ios-phone-host/team     { sessionIds }                     → { sessionIds, bots }
//
// The settings hold the phone's credentials for the account. The app keeps them in the
// Keychain and sends them with every start of the engine; here they stay in memory.
//
// The work is done in a thread of its own (supervisor.mjs). `team` is asked by that thread:
// which of these Sessions belong to a Bot or a group, and are not shown to a computer.
import fs from 'node:fs';
import path from 'node:path';

export const ROUTE = '/api/ios-phone-host';
/** ds-bot's tools that it adds only to the Sessions it runs (`TEAM_TOOLS` in ios-voice-message). */
const TEAM_TOOLS = ['list_bots', 'group_relay'];
const WAIT_MS = 25_000;
const KEY = /^[A-Za-z0-9_-]{43}$/;

const json = (value, status = 200) =>
  new Response(JSON.stringify(value), { status, headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' } });

const isText = (value, limit) => typeof value === 'string' && value !== '' && value.length <= limit;
const ids = (value) => (Array.isArray(value) ? value.filter((id) => isText(id, 200)) : []);

/** The app's settings, or what is wrong with them. */
export function readConfig(body) {
  if (body === null || typeof body !== 'object') return { problem: 'settings expected' };
  const { server, deviceId, deviceSecret, privateKey, publicKey, name, version, model, locale, clients, team } = body;
  let url;
  try { url = new URL(server); } catch { return { problem: 'server' }; }
  if (url.protocol !== 'https:' && url.protocol !== 'http:') return { problem: 'server' };
  if (!isText(deviceId, 128)) return { problem: 'deviceId' };
  if (!isText(deviceSecret, 1_024)) return { problem: 'deviceSecret' };
  if (!KEY.test(privateKey ?? '') || !KEY.test(publicKey ?? '')) return { problem: 'keys' };
  if (!isText(name, 128)) return { problem: 'name' };
  return {
    config: {
      server: server.replace(/\/+$/, ''), deviceId, deviceSecret, privateKey, publicKey, name,
      version: isText(version, 32) ? version : '3.0.0', model: isText(model, 40) ? model : 'iPhone', locale: isText(locale, 16) ? locale : 'en',
      clients: (Array.isArray(clients) ? clients : []).filter((client) => KEY.test(client?.key ?? '')).slice(0, 100).map((client) => ({
        key: client.key, label: isText(client.label, 200) ? client.label : '', platform: isText(client.platform, 40) ? client.platform : null,
        pairedAt: isText(client.pairedAt, 40) ? client.pairedAt : new Date(0).toISOString(),
      })),
    },
    team: { bots: team?.bots !== false, workspaceId: isText(team?.workspaceId, 200) ? team.workspaceId : undefined, sessionIds: ids(team?.sessionIds) },
  };
}

/** What makes another connection necessary; the rest changes while it runs. */
const identity = (config) => JSON.stringify([config.server, config.deviceId, config.deviceSecret, config.privateKey, config.publicKey, config.version, config.locale]);

export default class IosPhoneHost {
  static inject = ['connection'];

  constructor(ctx) {
    this.ctx = ctx;
    this.revision = 0;
    this.waiters = new Set();
    this.team = { bots: true, workspaceId: undefined, sessionIds: [] };
    /** One change of the settings after another. */
    this.turn = Promise.resolve();
    const route = (name, methods, fetch) => ctx.effect(() => ctx.connection.fetch.register({
      path: `${ROUTE}/${name}`,
      methods,
      requestBody: 'buffered',
      fetch: async (request) => {
        try { return await fetch(request); } catch (error) {
          this.log(`${name}: ${error?.message}`);
          return json({ error: { kind: 'internal' } }, 500);
        }
      },
    }), `ios-phone-host: ${name}`);
    const body = async (request) => { try { return await request.json(); } catch { return undefined; } };

    route('config', ['POST'], async (request) => {
      const value = await body(request);
      if (value === null) return json(await this.next(() => this.off()));
      const { config, team, problem } = readConfig(value ?? undefined);
      if (problem) return json({ error: { kind: 'invalid', message: problem } }, 400);
      this.team = team;
      return json(await this.next(() => this.on(config)));
    });
    route('state', ['GET'], async (request) => {
      const query = new URL(request.url).searchParams;
      const after = Number(query.get('after'));
      if (query.has('after') && Number.isInteger(after)) await this.wait(after, request.signal);
      return json(this.view());
    });
    route('pair', ['POST'], async (request) => {
      const { id, decision, code } = (await body(request)) ?? {};
      if (!isText(id, 200) || !['allow', 'approve', 'reject'].includes(decision)) return json({ error: { kind: 'invalid' } }, 400);
      return json((await this.supervisor?.pair(id, decision, isText(code, 16) ? code : undefined)) ?? { ok: false, reason: 'off' });
    });
    route('revoke', ['POST'], async (request) => {
      const { key } = (await body(request)) ?? {};
      if (KEY.test(key ?? '')) this.supervisor?.revoke(key);
      return json(this.view());
    });
    route('nudge', ['POST'], async () => { this.supervisor?.nudge(); return json(this.view()); });
    route('team', ['POST'], async (request) => json(this.teamOf(ids((await body(request))?.sessionIds))));

    ctx.effect(() => () => { void this.supervisor?.stop(); }, 'ios-phone-host: end the thread');
  }

  log(line) { this.ctx.logger.info('ios-phone-host: %s', line); }

  next(step) {
    const run = this.turn.then(step, step);
    this.turn = run.catch(() => {});
    return run;
  }

  async on(config) {
    // Sent again with every connection of the app, and when the Bot team changes: the thread stays.
    if (this.running === identity(config)) {
      this.supervisor.rename(config.name);
      return this.view();
    }
    // Loaded when it is first needed, and only then.
    const { Supervisor } = await import('./supervisor.mjs');
    const { PRELOAD } = await import('../../runtime/real-paths.mjs');
    this.supervisor ??= new Supervisor({
      changed: () => this.changed(),
      removed: () => { this.signedOut = true; void this.next(() => this.off(true)); },
      log: (line) => this.log(line),
      execArgv: [...PRELOAD],
    });
    this.signedOut = false;
    this.running = identity(config);
    const data = process.env.DSH_IOS_DATA;
    await this.supervisor.start({
      ...config,
      engineUrl: fs.readFileSync(path.join(data, 'web-url'), 'utf8').trim(),
      engineVersion: this.engineVersion(),
      home: process.env.HOME,
      inbox: path.join(data, 'phone-host'),
      teamRoute: `${ROUTE}/team`,
      team: { workspaceId: this.team.workspaceId, sessionIds: this.team.sessionIds },
    });
    return this.view();
  }

  /** @param {boolean} signedOut - the account took the phone off, not the user here. */
  async off(signedOut = false) {
    this.signedOut = signedOut;
    this.running = undefined;
    await this.supervisor?.stop();
    fs.rmSync(path.join(process.env.DSH_IOS_DATA, 'phone-host'), { recursive: true, force: true });
    this.changed();
    return this.view();
  }

  engineVersion() {
    try { return JSON.parse(fs.readFileSync(new URL('../../node_modules/@deepseek-ai/dsh/package.json', import.meta.url), 'utf8')).version; } catch { return undefined; }
  }

  view() {
    const state = this.supervisor?.state ?? { status: 'off', trouble: null, detail: null, retryAt: null, pairing: null, clients: [], connected: [] };
    return { revision: this.revision, ...state, ...(this.signedOut ? { trouble: 'signed-out' } : {}) };
  }

  changed() {
    this.revision += 1;
    const { waiters } = this;
    this.waiters = new Set();
    for (const wake of waiters) wake();
  }

  wait(after, signal) {
    if (this.revision !== after) return Promise.resolve();
    return new Promise((resolve) => {
      const done = () => { clearTimeout(timer); this.waiters.delete(done); signal?.removeEventListener('abort', done); resolve(); };
      const timer = setTimeout(done, WAIT_MS);
      this.waiters.add(done);
      signal?.addEventListener('abort', done, { once: true });
    });
  }

  /** Which of `asked` a Bot or a group runs, as far as the app and the running Sessions tell. */
  teamOf(asked) {
    const known = new Set(this.team.sessionIds);
    const { ctx } = this;
    const agents = ctx.get('agents');
    const tools = ctx.get('tools');
    const theirs = asked.filter((id) => {
      if (known.has(id)) return true;
      const agent = agents?.get?.(id);
      return agent !== undefined && TEAM_TOOLS.some((name) => tools?.get?.(name, agent) !== undefined);
    });
    return { sessionIds: theirs, bots: this.team.bots };
  }
}
