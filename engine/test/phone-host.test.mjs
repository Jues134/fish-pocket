// Letting a computer reach this phone (plugins/ios-phone-host): what it may not do to the
// engine, whatever the other side does. The sources are in scripts/phone-host; what is
// tested here is the packed file the app ships. test/phone-host-engine.test.mjs runs the
// same faults next to a whole engine.
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { test } from 'node:test';
import { WebSocketServer } from 'ws';
import IosPhoneHost, { readConfig } from '../plugins/ios-phone-host/index.mjs';
import { Supervisor, readState } from '../plugins/ios-phone-host/supervisor.mjs';
import * as host from '../plugins/ios-phone-host/host.mjs';
import { requestForm } from '../plugins/fish-pocket/input-marks.mjs';
import { starter } from '../plugins/ios-telemetry/index.mjs';

const key = () => randomBytes(32).toString('base64url');
const until = async (check, ms = 8_000) => {
  const end = Date.now() + ms;
  for (;;) {
    const value = check();
    if (value) return value;
    if (Date.now() > end) assert.fail(`waited ${ms} ms in vain for ${check}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
};

// ── Off ────────────────────────────────────────────────────────────────────

const fakeContext = () => {
  const routes = new Map();
  const undo = [];
  return {
    routes,
    undo,
    ctx: {
      effect: (run) => { undo.push(run()); },
      get: () => undefined,
      logger: { info: () => {}, warn: () => {} },
      connection: { fetch: { register: (route) => { routes.set(route.path, route); return () => routes.delete(route.path); } } },
    },
  };
};
const ask = async (routes, name, body) => {
  const route = routes.get(`/api/ios-phone-host/${name.split('?')[0]}`);
  const response = await route.fetch(new Request(`http://x/api/ios-phone-host/${name}`, body === undefined ? {} : { method: 'POST', body: JSON.stringify(body) }));
  return { status: response.status, value: await response.json() };
};

test('off, the plugin is one small file that loads nothing and starts nothing', async () => {
  const source = fs.readFileSync(new URL('../plugins/ios-phone-host/index.mjs', import.meta.url), 'utf8');
  const imports = [...source.matchAll(/^import .* from '([^']+)'/gm)].map((match) => match[1]);
  assert.deepEqual(imports, ['node:fs', 'node:path']);
  assert.ok(source.length < 12_000);
  const { ctx, routes } = fakeContext();
  const plugin = new IosPhoneHost(ctx);
  assert.equal(plugin.supervisor, undefined);
  assert.equal((await ask(routes, 'state')).value.status, 'off');
  for (const name of ['nudge', 'revoke']) assert.equal((await ask(routes, name, {})).value.status, 'off');
  assert.deepEqual((await ask(routes, 'pair', { id: 'p', decision: 'allow' })).value, { ok: false, reason: 'off' });
  assert.equal(plugin.supervisor, undefined);
});

test('settings that make no sense are refused and start nothing', async () => {
  const { ctx, routes } = fakeContext();
  const plugin = new IosPhoneHost(ctx);
  const good = { server: 'https://example.test/api/control', deviceId: 'd', deviceSecret: 's', privateKey: key(), publicKey: key(), name: 'iPhone' };
  assert.equal(readConfig(good).config.name, 'iPhone');
  assert.equal(readConfig({ ...good, model: 'iPhone Duo' }).config.model, 'iPhone Duo');
  assert.equal(readConfig({ ...good, model: 7 }).config.model, 'iPhone');
  for (const wrong of [{ server: 'file:///etc' }, { server: 7 }, { deviceId: '' }, { deviceSecret: undefined }, { privateKey: 'short' }, { publicKey: null }, { name: '' }]) {
    assert.equal((await ask(routes, 'config', { ...good, ...wrong })).status, 400, JSON.stringify(wrong));
  }
  assert.equal((await ask(routes, 'config', [])).status, 400);
  assert.equal(plugin.supervisor, undefined);
  const { clients } = readConfig({ ...good, clients: [{ key: 'x' }, null, { key: key(), label: 'Mac' }] }).config;
  assert.equal(clients.length, 1);
});

test('a Bot’s and a group’s conversations are told apart by the app’s list and by ds-bot’s own tools', async () => {
  const { ctx, routes } = fakeContext();
  const agents = { get: (id) => (id.startsWith('live') ? { id } : undefined) };
  const tools = { get: (name, agent) => (name === 'group_relay' && agent.id === 'live-group' ? {} : undefined) };
  ctx.get = (name) => ({ agents, tools })[name];
  const plugin = new IosPhoneHost(ctx);
  plugin.team = { bots: true, sessionIds: ['bot-1'] };
  const { value } = await ask(routes, 'team', { sessionIds: ['bot-1', 'mine', 'live-mine', 'live-group', 7] });
  assert.deepEqual(value, { sessionIds: ['bot-1', 'live-group'], bots: true });
});

// ── The thread ─────────────────────────────────────────────────────────────

const LIMITS = { pingMs: 60, missed: 3, heapMb: 80, lookMs: 20, lookAfterMs: 10, stopMs: 150, askMs: 200, restartMs: [30, 30, 30], healthyMs: 60_000 };
const config = () => ({ clients: [], name: 'iPhone' });
/** A supervisor of a thread that runs `code`. */
const watched = (code, limits = {}) => {
  const lines = [];
  const states = [];
  const supervisor = new Supervisor({
    changed: () => states.push(supervisor.state), log: (line) => lines.push(line),
    entry: new URL(`data:text/javascript,${encodeURIComponent(`import { parentPort, workerData } from 'node:worker_threads';${code}`)}`), limits: { ...LIMITS, ...limits },
  });
  return { supervisor, lines, states };
};
const POLITE = "parentPort.on('message', (m) => { if (m.type === 'ping') parentPort.postMessage({ type: 'pong' }); if (m.type === 'stop') process.exit(0); });";

/** The engine’s own thread, which must not be held up meanwhile. */
const smooth = async (run) => {
  let longest = 0;
  let last = performance.now();
  const timer = setInterval(() => { const now = performance.now(); longest = Math.max(longest, now - last); last = now; }, 5);
  try { return await run(); } finally {
    clearInterval(timer);
    assert.ok(longest < 1_000, `the engine stood still for ${Math.round(longest)} ms`);
  }
};

for (const [name, code] of [
  ['throws while it loads', "throw new Error('nothing works')"],
  ['misses a part', "await import('not-there-at-all')"],
  ['ends by itself', `${POLITE} setTimeout(() => process.exit(3), 5)`],
  ['fails later, with nobody waiting', `${POLITE} setTimeout(() => { Promise.reject(new Error('lost')) }, 5)`],
]) {
  test(`a thread that ${name} is started again a few times, then left alone`, () => smooth(async () => {
    const { supervisor, lines } = watched(code);
    await supervisor.start(config());
    await until(() => supervisor.state.status === 'stopped');
    assert.equal(supervisor.state.trouble, 'internal');
    assert.equal(lines.length, 4);
    await new Promise((resolve) => setTimeout(resolve, 80));
    assert.equal(lines.length, 4);
    await supervisor.stop();
    assert.equal(supervisor.state.status, 'off');
  }));
}

test('a file that is not there does not reach the engine', async () => {
  const supervisor = new Supervisor({ changed: () => {}, entry: new URL('./nowhere.mjs', import.meta.url), limits: LIMITS });
  await supervisor.start(config());
  await until(() => supervisor.state.status === 'stopped');
  await supervisor.stop();
});

test('a thread caught in a loop is ended from outside', () => smooth(async () => {
  const { supervisor, lines } = watched(`${POLITE} setTimeout(() => { for (;;); }, 20)`, { restartMs: [] });
  await supervisor.start(config());
  await until(() => supervisor.state.status === 'stopped');
  assert.deepEqual(lines, ['stopped answering']);
}));

test('turning it off does not wait for a thread that is stuck', () => smooth(async () => {
  const { supervisor } = watched('for (;;);', { pingMs: 60_000 });
  await supervisor.start(config());
  await new Promise((resolve) => setTimeout(resolve, 60));
  const before = Date.now();
  await supervisor.stop();
  assert.ok(Date.now() - before < 1_000);
}));

test('a thread whose memory grows is ended before it takes the app with it', () => smooth(async () => {
  const { supervisor, lines } = watched(`${POLITE} const kept = []; setInterval(() => { for (let i = 0; i < 40; i++) kept.push(new Array(10000).fill(i + 0.5)); }, 5)`, { restartMs: [] });
  await supervisor.start(config());
  await until(() => supervisor.state.status === 'stopped');
  assert.match(lines[0], /^held \d+ MB$/);
}));

test('the app being suspended does not count as a thread that stopped answering', async () => {
  const { supervisor, lines } = watched(POLITE);
  await supervisor.start(config());
  await until(() => supervisor.unanswered === 0);
  const stop = Date.now() + 700; // iOS holds every thread; here this one stands still
  while (Date.now() < stop);
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.deepEqual(lines, []);
  await supervisor.stop();
});

test('what the thread says is taken only in the shape it should have', async () => {
  const { supervisor } = watched(`${POLITE} for (const m of [null, 7, 'x', {}, { type: 'state' }, { type: 'state', link: 5, pairing: 7, clients: 'no', connected: {} }, { type: 'answer' }, { type: 'answer', ask: 99, ok: true }, { type: 'log' }, { type: 'state', link: { status: 'online', trouble: 'made-up' }, clients: [{ key: 'short' }, null], connected: [7] }]) parentPort.postMessage(m);`);
  await supervisor.start(config());
  await until(() => supervisor.state.status === 'online');
  assert.deepEqual(supervisor.state, { status: 'online', trouble: null, detail: null, retryAt: null, pairing: null, clients: [], connected: [] });
  // Nobody answers: the user's word on a pairing comes back as a failure, not never.
  assert.deepEqual(await supervisor.pair('p', 'allow'), { ok: false, reason: 'internal' });
  await supervisor.stop();
  assert.deepEqual(await supervisor.pair('p', 'allow'), { ok: false, reason: 'off' });
});

test('a computer let in stays in when the thread is started again, and one taken off stays out', async () => {
  const [a, b] = [key(), key()];
  const client = (k) => ({ key: k, label: 'Mac', platform: 'desktop', pairedAt: '2026-01-01T00:00:00.000Z' });
  const { supervisor } = watched(`${POLITE} parentPort.postMessage({ type: 'state', link: { status: 'online' }, clients: workerData.clients.length ? workerData.clients : ${JSON.stringify([client(a), client(b)])}, connected: [] });`);
  await supervisor.start(config());
  await until(() => supervisor.state.clients.length === 2);
  supervisor.revoke(a);
  await supervisor.worker.terminate();
  await until(() => supervisor.state.status === 'online' && supervisor.state.clients.length === 1);
  assert.equal(supervisor.state.clients[0].key, b);
  await supervisor.stop();
});

test('a report of the thread is cut to what the app shows', () => {
  const state = readState({ link: { status: 'waiting', trouble: 'server', detail: 'x'.repeat(5_000) }, pairing: { id: 'p', status: 'awaiting_allow', label: 'y'.repeat(500) }, clients: [], connected: [] });
  assert.equal(state.detail.length, 200);
  assert.equal(state.pairing.label.length, 80);
});

// ── A server that misbehaves ───────────────────────────────────────────────

const listening = (server) => new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));
const closing = (server) => { server.closeAllConnections?.(); server.close(); };

/** A stand-in for the account's server: `answer` for the token, `socket` for the Router it names. */
export async function badServer({ answer, socket }) {
  let asked = 0;
  const server = http.createServer((request, response) => {
    // One try each: going on to the Router is part of the same one.
    if (!request.url.startsWith('/mesh')) asked += 1;
    request.resume();
    answer(response, server.address().port, request);
  });
  if (socket) new WebSocketServer({ server, handleProtocols: (offered) => [...offered][0] }).on('connection', socket);
  const port = await listening(server);
  return { port, asked: () => asked, close: () => closing(server), address: `http://127.0.0.1:${port}/api/control` };
}
const send = (status, body, type = 'application/json') => (response) => { response.writeHead(status, { 'content-type': type }); response.end(typeof body === 'string' ? body : JSON.stringify(body)); };
const token = (response, port) => send(200, { tokens: [{ router_url: `ws://127.0.0.1:${port}/mesh`, token: 't', expires_at: new Date(Date.now() + 60_000).toISOString() }] })(response);

export const FAULTS = {
  'cannot be reached': { trouble: 'offline', status: 'waiting' },
  'takes the request and never answers': { trouble: 'offline', status: 'waiting', answer: () => {} },
  'answers with a sign-in page': { trouble: 'strange', status: 'waiting', answer: send(200, '<html>Welcome to Airport Wi-Fi</html>', 'text/html') },
  'is down': { trouble: 'server', status: 'waiting', answer: send(503, { detail: 'maintenance' }) },
  'refuses this phone': { trouble: 'signed-out', status: 'stopped', answer: send(401, { code: 'unauthenticated', detail: 'unknown or revoked device credentials' }) },
  // None of these is a word about the phone: the app must not forget its keys and computers for them.
  'moved to another address': { trouble: 'incompatible', status: 'stopped', answer: send(404, { detail: 'Not Found' }) },
  'wants something else first': { trouble: 'incompatible', status: 'stopped', answer: send(403, { code: 'invalid_device_mode', detail: 'device must declare a valid mode_hint' }) },
  'is behind a gateway with a sign-in of its own': { trouble: 'strange', status: 'waiting', answer: send(401, { message: 'Unauthorized' }) },
  'answers in another shape': { trouble: 'incompatible', status: 'stopped', answer: send(200, { credentials: { v4: true } }) },
  'names a Router that is no address': { trouble: 'incompatible', status: 'stopped', answer: send(200, { tokens: [{ router_url: 'file:///etc/passwd', token: 't' }, null, 7] }) },
  'sends far too much': { trouble: 'incompatible', status: 'stopped', answer: (response) => { response.writeHead(200); const more = () => { while (response.write('x'.repeat(65_536))); response.once('drain', more); }; more(); } },
  'has a Router that says nothing': { trouble: 'server', other: 'offline', status: 'waiting', answer: token, socket: () => {} },
  'has a Router that sends garbage': { trouble: 'strange', status: 'waiting', answer: token, socket: (ws) => { ws.on('error', () => {}); ws.send(randomBytes(4_096)); ws.send('not a frame'); ws.on('message', () => ws.send(randomBytes(300))); } },
  'has a Router of another version': { trouble: 'server', other: 'offline', status: 'waiting', answer: token, socket: (ws) => ws.close(1002, 'unsupported version') },
  'has a Router that moved away': { trouble: 'strange', status: 'waiting', answer: token },
  'has a Router that hangs up each time': { trouble: 'offline', other: 'server', status: 'waiting', answer: token, socket: (ws) => ws.terminate() },
  'has a Router that is a plain socket': { trouble: 'offline', status: 'waiting', plain: true },
};
const services = () => ({ admin: new host.DeviceAdminService({}), services: [new host.DeviceService({}), new host.AgentsService({})] });
// Short, but long enough for a busy machine: a wait that runs out reads as a server that is down.
const WAITS = { answerMs: 2_000, handshakeMs: 2_000, retryFirstMs: 40 };

test('a server that misbehaves: a clear state, waits between tries, and off is off', { concurrency: 12 }, (t) => smooth(() => Promise.all(Object.entries(FAULTS).map(([name, fault]) =>
  t.test(`a server that ${name}`, async () => {
    let server;
    let plain;
    if (fault.plain) {
      plain = net.createServer((socket) => { socket.on('error', () => {}); socket.write('SSH-2.0-OpenSSH_9.9\r\n'); });
      const port = await listening(plain);
      server = await badServer({ answer: (response) => token(response, port) });
    } else if (fault.answer) server = await badServer(fault);
    const supervisor = new Supervisor({ changed: () => {}, limits: { stopMs: 1_500 } });
    try {
      await supervisor.start({
        engineUrl: 'http://127.0.0.1:9/?token=x', server: server?.address ?? 'http://127.0.0.1:9/api/control', deviceId: 'd', deviceSecret: 's', privateKey: key(), publicKey: key(),
        name: 'iPhone', version: '3.0.0', model: 'iPhone', locale: 'en', home: '/tmp', inbox: '/tmp/none', teamRoute: '/x', clients: [], team: { sessionIds: [] }, waits: WAITS,
      });
      const seen = await until(() => (supervisor.state.trouble ? supervisor.state : undefined));
      assert.ok([fault.trouble, fault.other].includes(seen.trouble), `${seen.trouble}: ${seen.detail}`);
      assert.equal(seen.status, fault.status);
      if (seen.status === 'stopped') {
        const asked = server.asked();
        await new Promise((resolve) => setTimeout(resolve, 200));
        assert.equal(server.asked(), asked, 'it asked again after it had stopped');
      } else {
        assert.ok(Date.parse(seen.retryAt) > 0);
        await new Promise((resolve) => setTimeout(resolve, 400));
        // 80, 160, 320 ms and on, each at least half of that: not a storm.
        if (server) assert.ok(server.asked() <= 7, `${server.asked()} tries in 400 ms`);
      }
    } finally {
      const before = Date.now();
      await supervisor.stop();
      assert.ok(Date.now() - before < 2_500);
      assert.equal(supervisor.state.status, 'off');
      if (server) {
        const asked = server.asked();
        await new Promise((resolve) => setTimeout(resolve, 150));
        assert.equal(server.asked(), asked, 'it went on after it was turned off');
        server.close();
      }
      plain?.close();
    }
  })))));

for (const [name, fault] of [['a page instead of an answer', { answer: send(200, '<html></html>', 'text/html') }], ['a Router whose words are not understood', { answer: token, socket: (ws) => { ws.on('error', () => {}); ws.send(randomBytes(400)); } }]]) test(`${name}, again and again, ends as a version that does not fit`, async () => {
  const server = await badServer(fault);
  const states = [];
  const link = new host.Link({
    server: server.address, deviceId: 'd', deviceSecret: 's', e2ePrivateKey: key(), e2ePublicKey: key(), version: '3.0.0',
    gate: new host.Gate([], () => {}), ...services(), hub: {}, log: () => {}, changed: (state) => states.push(state), waits: { retryFirstMs: 5 },
  });
  try {
    link.start();
    await until(() => link.state.status === 'stopped');
    assert.equal(link.state.trouble, 'incompatible');
    assert.equal(server.asked(), 4);
  } finally {
    await link.stop();
    server.close();
  }
});

test('given up as another version, it tries once more for each nudge, and goes on once the server is itself again', async () => {
  let answer = send(200, '<html>Moving house</html>', 'text/html');
  const server = await badServer({ answer: (...all) => answer(...all) });
  const link = new host.Link({
    server: server.address, deviceId: 'd', deviceSecret: 's', e2ePrivateKey: key(), e2ePublicKey: key(), version: '3.0.0',
    gate: new host.Gate([], () => {}), ...services(), hub: {}, log: () => {}, changed: () => {}, waits: { retryFirstMs: 5 },
  });
  try {
    link.start();
    await until(() => link.state.status === 'stopped');
    assert.equal(server.asked(), 4);
    link.nudge();
    await until(() => server.asked() === 5 && link.state.status === 'stopped');
    assert.equal(link.state.trouble, 'incompatible');
    await new Promise((resolve) => setTimeout(resolve, 100));
    assert.equal(server.asked(), 5);
    answer = send(503, { detail: 'starting' });
    link.nudge();
    // An answer it understands: back to trying by itself.
    await until(() => link.state.status === 'waiting' && link.state.trouble === 'server');
    await until(() => server.asked() > 7);
  } finally {
    await link.stop();
    const asked = server.asked();
    link.nudge();
    await new Promise((resolve) => setTimeout(resolve, 50));
    assert.equal(server.asked(), asked, 'a nudge woke a link that was turned off');
    server.close();
  }
});

test('the device’s secret goes to the server the user signed in to, and is not carried on by a redirect', async () => {
  let bodies = 0;
  const elsewhere = await badServer({ answer: (response) => { bodies += 1; send(200, {})(response); } });
  const server = await badServer({ answer: (response) => { response.writeHead(307, { location: elsewhere.address }); response.end(); } });
  await assert.rejects(host.fetchRouterToken(server.address, 'd', 's', new AbortController().signal), { trouble: 'offline' });
  assert.equal(bodies, 0);
  server.close();
  elsewhere.close();
});

test('a server with TLS cannot send the token over a Router without it', async () => {
  const original = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ tokens: [{ router_url: 'ws://router.test/mesh', token: 't' }] }));
  try {
    await assert.rejects(host.fetchRouterToken('https://example.test/api/control', 'd', 's', new AbortController().signal), { trouble: 'incompatible' });
  } finally { globalThis.fetch = original; }
});

// ── Who gets in ────────────────────────────────────────────────────────────

const { vectors } = JSON.parse(fs.readFileSync(new URL('./fixtures/phone-host-sas.json', import.meta.url), 'utf8'));
test('the code to compare is the one Agents Anywhere shows', () => {
  assert.ok(vectors.length >= 4);
  for (const v of vectors) {
    const [clientPub, devicePub, nonceC, nonceD] = [v.client_pub, v.device_pub, v.nonce_c, v.nonce_d].map(host.bytes32);
    const ids = { deviceId: v.device_id, pairingId: v.pairing_id };
    assert.equal(host.sasCommit({ ...ids, clientPub, nonceC }).toString('base64url'), v.commit, v.name);
    assert.equal(host.sasCode({ ...ids, clientPub, devicePub, nonceC, nonceD }), v.sas_code, v.name);
  }
  assert.equal(host.bytes32('AAAA'), undefined);
});

const pairing = () => {
  const clock = { now: 1_000_000 };
  const paired = [];
  const devicePublicKey = key();
  const pairings = new host.Pairings({ deviceId: 'phone', devicePublicKey, changed: () => {}, paired: (client) => paired.push(client), now: () => clock.now });
  const computer = (id, label = 'Mac') => {
    const clientPub = key();
    const nonceC = randomBytes(32);
    return {
      id, clientPub, nonceC,
      start: () => pairings.start({ id, clientPub, label, commit: host.sasCommit({ deviceId: 'phone', pairingId: id, clientPub: host.bytes32(clientPub), nonceC }).toString('base64url') }),
      code: () => host.sasCode({ deviceId: 'phone', pairingId: id, clientPub: host.bytes32(clientPub), devicePub: host.bytes32(devicePublicKey), nonceC, nonceD: host.bytes32(pairings.status(id).nonce_d) }),
    };
  };
  return { clock, paired, pairings, computer };
};
const reason = (expected) => (error) => { assert.equal(error.details?.reason, expected); return true; };

test('a computer gets in only by the user’s two words and the same code on both sides', () => {
  const { paired, pairings, computer } = pairing();
  const mac = computer('p1', 'Mac\n\u202Eevil  Pro');
  assert.equal(mac.start().status, 'awaiting_allow');
  assert.equal(pairings.open.label, 'Mac evil Pro');
  assert.equal(pairings.status('p1').d_pub, null);
  assert.throws(() => pairings.reveal('p1', mac.nonceC.toString('base64url')), reason('pairing_not_allowed'));
  assert.throws(() => pairings.decide('p1', 'approve', 'AAAA-AAAA'), reason('pairing_wrong_step'));
  pairings.decide('p1', 'allow');
  assert.equal(pairings.open.code, null);
  pairings.reveal('p1', mac.nonceC.toString('base64url'));
  assert.equal(pairings.open.code, mac.code());
  assert.throws(() => pairings.decide('p1', 'approve', 'AAAA-AAAA'), reason('pairing_wrong_step'));
  assert.throws(() => pairings.decide('p1', 'approve'), reason('pairing_wrong_step'));
  assert.deepEqual(paired, []);
  assert.equal(pairings.decide('p1', 'approve', mac.code()), 'approved');
  assert.equal(paired[0].key, mac.clientPub);
  assert.equal(pairings.open, null);
  pairings.close();
});

test('a number that was not committed to ends the pairing; five that fail close the door for a while', () => {
  const { clock, paired, pairings, computer } = pairing();
  for (let i = 0; i < 5; i++) {
    const mac = computer(`p${i}`);
    mac.start();
    assert.throws(() => computer('other').start(), reason('pairing_in_progress'));
    pairings.decide(mac.id, 'allow');
    assert.throws(() => pairings.reveal(mac.id, key()), reason('sas_commit_mismatch'));
    assert.throws(() => pairings.decide(mac.id, 'approve', 'AAAA-AAAA'), reason('pairing_wrong_step'));
  }
  assert.throws(() => computer('p9').start(), reason('pairing_rate_limited'));
  clock.now += 10 * 60_000 + 1;
  assert.equal(computer('p10').start().status, 'awaiting_allow');
  clock.now += 121_000;
  assert.equal(pairings.open, null);
  assert.equal(pairings.status('p10').status, 'expired');
  assert.throws(() => pairings.decide('p10', 'allow'), reason('pairing_wrong_step'));
  assert.deepEqual(paired, []);
  pairings.close();
});

test('only a paired computer’s sealed tunnel reaches the conversations; the server and guests do not', async () => {
  const mine = key();
  const gate = new host.Gate([{ key: mine, label: 'Mac', platform: null, pairedAt: '' }], () => {});
  const context = (service, extra = {}) => ({ service, metadata: {}, ...extra });
  const sealed = (peerKey, principal = 'user:1') => ({ tunnel: { sealed: true, principal }, e2e: { peerKey } });
  const call = (ctx) => gate.interceptor(ctx, {}, async () => 'done');
  const denied = (ctx) => assert.rejects(call(ctx), /required|revoked|control plane/i);
  assert.equal(await call(context('aa.v3.Device', sealed(mine))), 'done');
  await denied(context('aa.v3.Device'));
  await denied(context('aap.v1.Sessions', sealed(key())));
  await denied(context('aap.v1.Sessions', { tunnel: { sealed: false }, e2e: { peerKey: mine } }));
  await denied(context('aap.v1.Sessions', sealed(mine, 'share:42')));
  assert.equal(await call(context('aa.v3.DeviceAdmin')), 'done');
  await denied(context('aa.v3.DeviceAdmin', sealed(mine)));
  await denied(context('aa.v3.DeviceAdmin', { tokenPrincipal: 'mcp:x' }));
  const peer = { protocol: 'Noise_IK_25519_AESGCM_SHA256', peerKey: mine, tunnel: { sealed: true, principal: 'user:1' } };
  assert.equal(gate.authorize(peer), true);
  assert.equal(gate.authorize({ ...peer, peerKey: key() }), false);
  assert.equal(gate.authorize({ ...peer, protocol: 'Noise_NN' }), false);
  assert.equal(gate.authorize({ ...peer, tunnel: { sealed: true, principal: 'SHARE:42' } }), false);
  // Taking a computer off ends what it has open, at once.
  const open = gate.interceptor(context('aap.v1.Sessions', sealed(mine)), {}, () => new Promise(() => {}));
  assert.deepEqual(gate.connected, [mine]);
  gate.remove(mine);
  await assert.rejects(open, /revoked/);
  assert.deepEqual(gate.connected, []);
  await denied(context('aa.v3.Device', sealed(mine)));
  assert.equal(gate.authorize(peer), false);
});

test('a phone offers its conversations and nothing that writes files, runs a terminal or reads logs', () => {
  const methods = (type) => Object.getOwnPropertyNames(type.prototype).filter((name) => !['constructor', 'clients', 'describe'].includes(name)).sort();
  assert.deepEqual(methods(host.DeviceService), [
    'ensure_project', 'fs_list', 'fs_read', 'fs_search', 'fs_stat', 'info', 'list_paired_clients', 'list_projects', 'mark_session_read',
    'rename_session', 'revoke_paired_client', 'save_attachment', 'set_session_archived', 'set_session_pinned', 'update_project', 'watch',
  ]);
  assert.deepEqual(methods(host.AgentsService), ['list', 'refresh_scan', 'refresh_sessions', 'watch']);
  assert.deepEqual(methods(host.DeviceAdminService), ['close_tunnel_sessions', 'force_logout', 'pairing_reveal', 'pairing_start', 'pairing_status', 'ping']);
});

// ── Names and words ────────────────────────────────────────────────────────

test('a message from the computer keeps its id there and says here how it was sent', () => {
  for (const id of ['0194f1a0-7b2c', 'odd id: with, signs', '~x', '']) {
    const request = host.promptId(id, 'session', ['library', 'file']);
    assert.equal(host.clientMessageId(request), id);
    assert.deepEqual(requestForm(request), { chat: 'session', form: 'remote', origins: ['library', 'file'] });
    assert.equal(starter({ kind: 'user', rpcId: request }), 'remote');
  }
  assert.equal(starter({ kind: 'user', rpcId: 'fp:session:typed::1' }), 'app');
  assert.equal(host.clientMessageId('fp:session:typed::1'), 'fp:session:typed::1');
  assert.equal(host.toLocal(host.toRemote('session-1')), 'session-1');
});

test('what the computer shows is there in every language of the app', () => {
  const signs = (words) => (words.match(/%\d/g) ?? []).sort().join();
  for (const [chinese, words] of Object.entries(host.WORDS)) {
    for (const language of ['zh-Hant', 'en', 'ja', 'ko', 'es']) {
      assert.ok(words[language], `${chinese}: ${language}`);
      assert.equal(signs(words[language]), signs(chinese), `${chinese}: ${language}`);
    }
  }
  const shape = (labels) => Object.entries(labels).map(([kind, rows]) => [kind, Object.keys(rows)]);
  assert.deepEqual(shape(host.LABELS['zh-Hant']), shape(host.LABELS.ko));
  assert.deepEqual(['zh-Hans-CN', 'zh-Hant', 'zh_TW', 'en-GB', 'ko', 'fr', undefined].map(host.languageOf), ['zh', 'zh-Hant', 'zh-Hant', 'en', 'ko', 'en', 'en']);
});
