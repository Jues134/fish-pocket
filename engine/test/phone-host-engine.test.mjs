// The way in for a computer next to a whole engine (plugins/ios-phone-host): whatever
// happens to it, conversations on the phone go on; and what a computer does through it
// arrives in them. The model is a stand-in on this machine, and so is the account's server.
// The connection itself is not part of this: there is no Router of MeshCall's to run here.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { WebSocketServer } from 'ws';
import * as host from '../plugins/ios-phone-host/host.mjs';

const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
let seenLast;
const until = async (check, ms = 8_000) => {
  const end = Date.now() + ms;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > end) assert.fail(`waited ${ms} ms in vain for ${check}${seenLast ? `: ${JSON.stringify(seenLast.turns.at(-1)).slice(0, 900)}` : ''}`);
    await pause(25);
  }
};
const listening = (server) => new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));
const key = () => randomBytes(32).toString('base64url');

/** Answers by what was said last: 审批, 提问, 计划, 慢 and anything else. */
function model() {
  let count = 0;
  const server = http.createServer(async (request, response) => {
    let raw = '';
    for await (const chunk of request) raw += chunk;
    if (!request.url.includes('/messages')) { response.end(JSON.stringify({ data: [] })); return; }
    const { messages, tools = [], model: name } = JSON.parse(raw);
    const since = messages.slice(messages.findLastIndex((message) => message.role === 'assistant') + 1);
    const blocks = since.flatMap((message) => (Array.isArray(message.content) ? message.content : [{ type: 'text', text: message.content }]));
    const said = blocks.filter((block) => block.type === 'text' && !/^(<system-reminder>|Time sampled)/.test(block.text)).map((block) => block.text).join('\n');
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    const event = (type, data) => response.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    count += 1;
    event('message_start', { message: { id: `m${count}`, type: 'message', role: 'assistant', model: name, content: [], stop_reason: null, usage: { input_tokens: 10, output_tokens: 1 } } });
    const text = async (words, wait = 0) => {
      event('content_block_start', { index: 0, content_block: { type: 'text', text: '' } });
      for (const word of words) { if (response.destroyed) return; event('content_block_delta', { index: 0, delta: { type: 'text_delta', text: word } }); if (wait) await pause(wait); }
      event('content_block_stop', { index: 0 });
    };
    const call = (tool, input) => {
      event('content_block_start', { index: 0, content_block: { type: 'tool_use', id: `call${count}`, name: tool, input: {} } });
      event('content_block_delta', { index: 0, delta: { type: 'input_json_delta', partial_json: JSON.stringify(input) } });
      event('content_block_stop', { index: 0 });
    };
    let stop = 'end_turn';
    if (tools.length === 0) await text(['A title']);
    else if (blocks.some((block) => block.type === 'tool_result')) await text(['done']);
    else if (said.includes('审批')) { call('bash', { command: 'echo hello > note.txt', description: 'write', sandbox_permissions: 'workspace-write', justification: 'to keep it' }); stop = 'tool_use'; }
    else if (said.includes('提问')) { call('ask_user_question', { questions: [{ id: 'q', question: 'Which one?', options: [{ label: 'Red' }, { label: 'Blue' }] }] }); stop = 'tool_use'; }
    else if (said.includes('计划')) { call('exit_plan_mode', { plan: '# A plan\n\n1. Do it' }); stop = 'tool_use'; }
    else if (said.includes('慢')) await text(Array.from({ length: 400 }, (_, i) => `${i} `), 50);
    else await text(['heard: ', said.trim().slice(-20)]);
    event('message_delta', { delta: { stop_reason: stop, stop_sequence: null }, usage: { output_tokens: 5 } });
    event('message_stop', {});
    response.end();
  });
  return server;
}

let engine;
let data;
let workspace;
let models;
let address;
let cookie;
let output = '';

async function post(route, body) {
  const response = await fetch(new URL(`/api/${route}`, address), { method: 'POST', headers: { cookie, 'content-type': 'application/json' }, body: JSON.stringify(body) });
  return response.json();
}
const phoneHost = async (route, body) => (body === undefined
  ? (await fetch(new URL(`/api/ios-phone-host/${route}`, address), { headers: { cookie } })).json()
  : post(`ios-phone-host/${route}`, body));

/** A conversation started and answered on the phone itself, as its own screen does. */
async function onThePhone() {
  const started = performance.now();
  const client = new host.EngineClient(address);
  const stop = new AbortController();
  try {
    const { sessionId } = await client.call('session/create', { request: { workspaceId: workspace } });
    await client.call('session/prompt', { request: { sessionId, requestId: `fp:session:typed::${randomUUID()}`, content: [{ type: 'text', text: 'hi' }], mode: 'queue' } });
    const timer = setTimeout(() => stop.abort(), 10_000);
    const request = { address: { kind: 'session', sessionId }, activate: false, assistantStream: true, maxMessages: 50, turnWindow: { minMessages: 20, minTurns: 5 } };
    for await (const frame of client.stream('session/follow', { request }, stop.signal)) {
      const events = frame.type === 'snapshot' ? frame.records.map((entry) => entry.event) : [frame.event];
      if (events.some((event) => event?.type === 'turn/end')) { clearTimeout(timer); return performance.now() - started; }
    }
    assert.fail('no answer on the phone');
  } finally { stop.abort(); client.close(); }
}

before(async () => {
  data = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'phone-host-')));
  models = model();
  const port = await listening(models);
  engine = spawn(process.execPath, ['main.mjs'], {
    cwd: fileURLToPath(new URL('..', import.meta.url)), stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, DSH_IOS_DATA: data, DSH_IOS_HOME: '', DSH_IOS_PORT: String(20_000 + Math.floor(Math.random() * 20_000)), DEEPSEEK_BASE_URL: `http://127.0.0.1:${port}/anthropic` },
  });
  for (const stream of [engine.stdout, engine.stderr]) stream.on('data', (chunk) => { output = (output + chunk).slice(-20_000); });
  const file = path.join(data, 'web-url');
  await until(() => engine.exitCode !== null || (fs.existsSync(file) && fs.readFileSync(file, 'utf8').trim()), 40_000);
  assert.equal(engine.exitCode, null, output);
  address = fs.readFileSync(file, 'utf8').trim();
  cookie = await until(async () => {
    try { return ((await fetch(address, { redirect: 'manual' })).headers.get('set-cookie') ?? '').split(';')[0]; } catch { return ''; }
  }, 40_000);
  const client = new host.EngineClient(address);
  await client.call('credentials/set', { ref: 'DEEPSEEK_API_KEY', value: 'test' });
  fs.mkdirSync(path.join(data, 'project'));
  const made = await client.call('workspace/create', { request: { path: path.join(data, 'project') } });
  workspace = made.workspace?.workspaceId;
  assert.ok(workspace, JSON.stringify(made));
  client.close();
}, { timeout: 90_000 });

after(async () => {
  if (engine && engine.exitCode === null) { const gone = new Promise((resolve) => engine.once('exit', resolve)); engine.kill('SIGKILL'); await gone; }
  models?.closeAllConnections();
  models?.close();
  fs.rmSync(data, { recursive: true, force: true });
});

describe('next to a whole engine', { concurrency: false }, () => {
  test('until it is turned on there is nothing of it but its routes', async () => {
    assert.equal((await phoneHost('state')).status, 'off');
    assert.equal(fs.existsSync(path.join(data, 'phone-host')), false);
    await onThePhone();
  });

  const token = (response, port) => response.end(JSON.stringify({ tokens: [{ router_url: `ws://127.0.0.1:${port}/mesh`, token: 't' }] }));
  const FAULTS = {
    'cannot be reached': { want: 'offline' },
    'never answers': { want: 'connecting', answer: () => {} },
    'answers nonsense': { want: 'strange', answer: (response) => response.end('<html>') },
    'speaks another version': { want: 'incompatible', answer: (response) => response.end('{"v":4}') },
    'no longer knows this phone': { want: 'signed-out', answer: (response) => { response.statusCode = 401; response.end('{"code":"unauthenticated","detail":"unknown or revoked device credentials"}'); } },
    'hangs up again and again': { want: 'server', answer: token, socket: (ws) => ws.terminate() },
    'sends garbage': { want: 'strange', answer: token, socket: (ws) => { ws.on('error', () => {}); ws.send(randomBytes(2_000)); } },
  };
  for (const [name, fault] of Object.entries(FAULTS)) {
    test(`a server that ${name}: the phone’s own conversations go on, and off leaves nothing`, async () => {
      const server = http.createServer((request, response) => { request.resume(); fault.answer?.(response, server.address().port); });
      if (fault.socket) new WebSocketServer({ server, handleProtocols: (offered) => [...offered][0] }).on('connection', fault.socket);
      const port = fault.answer ? await listening(server) : 9;
      try {
        await phoneHost('config', { server: `http://127.0.0.1:${port}/api/control`, deviceId: 'd', deviceSecret: 's', privateKey: key(), publicKey: key(), name: 'iPhone', clients: [], team: { bots: true, sessionIds: [] } });
        const state = await until(async () => { const seen = await phoneHost('state'); return (seen.trouble ?? seen.status) === fault.want ? seen : undefined; });
        assert.equal(state.status === 'stopped', ['incompatible', 'signed-out'].includes(fault.want));
        const took = await onThePhone();
        assert.ok(took < 5_000, `the phone’s own answer took ${Math.round(took)} ms`);
      } finally {
        assert.equal((await phoneHost('config', null)).status, 'off');
        server.closeAllConnections();
        server.close();
      }
      assert.equal(fs.existsSync(path.join(data, 'phone-host')), false);
    });
  }

  describe('a computer', { concurrency: false }, () => {
    let phone;
    let sessionId;
    const lines = [];
    const text = (words) => [{ type: 'text', text: words }];
    const say = (words) => phone.aap.send({ session_id: sessionId, client_msg_id: `m-${randomUUID()}`, parts: text(words) }, {});
    const now = () => phone.aap.getSnapshot({ session_id: sessionId }, {});
    const settled = (check = () => true) => until(async () => { const seen = seenLast = await now(); return seen.session.status === 'idle' && check(seen) ? seen : undefined; });
    const last = (seen) => seen.turns.at(-1).items;
    const words = (seen) => last(seen).filter((item) => item.type === 'message').flatMap((item) => item.parts.map((part) => part.text)).join('');

    before(() => {
      const gate = new host.Gate([], () => {});
      Object.defineProperty(gate, 'connected', { get: () => ['computer'] });
      phone = new host.PhoneHost({
        engineUrl: address, deviceId: 'd', deviceName: 'iPhone', version: '3.0.0+iPhone-Duo', model: 'iPhone Duo', locale: 'en', home: path.join(data, 'home'), inbox: path.join(data, 'inbox'),
        team: { sessionIds: [] }, teamRoute: '/api/ios-phone-host/team', gate, log: (_level, line) => lines.push(line),
      });
    });
    after(() => phone.close());

    // Its web client checks the answer: another platform there, and nothing opens at all.
    test('says what it is where the protocol lets it', async () => {
      const info = await new host.DeviceService(phone).info({ signal: new AbortController().signal });
      assert.ok(['macos', 'linux', 'windows'].includes(info.platform));
      assert.equal(info.arch, 'iPhone Duo');
      assert.equal(info.connector_version, '3.0.0+iPhone-Duo');
    });

    test('starts a conversation, reads the answer and sees its own id on the message', async () => {
      const cwd = path.join(data, 'project');
      const made = await phone.aap.createSession({ agent: 'dsh', cwd, initial_send: { client_msg_id: 'first', parts: text('good day') } }, {});
      sessionId = made.session.id;
      assert.equal(made.send_result.outcome, 'started');
      const seen = await settled((value) => words(value) !== '');
      assert.match(words(seen), /heard: .*good day/);
      assert.equal(seen.turns.length, 1);
      assert.equal(seen.turns[0].id, made.send_result.turn_id);
      assert.equal(last(seen)[0].client_msg_id, 'first');
      const { sessions } = await phone.aap.getSessions({}, {});
      assert.ok(sessions.some((session) => session.id === sessionId && session.cwd === cwd));
    });

    test('starts one without a folder where the app itself would', async () => {
      const made = await phone.aap.createSession({ agent: 'dsh' }, {});
      const { sessions } = await phone.aap.getSessions({}, {});
      const client = new host.EngineClient(address);
      const { workspace } = await client.call('workspace/initializeDefault') ?? {};
      client.close();
      const row = sessions.find((session) => session.id === made.session.id);
      assert.ok(row?.cwd);
      assert.notEqual(row.cwd, process.cwd());
      if (workspace) assert.equal(row.cwd, workspace.path);
      await phone.aap.deleteSession({ session_id: made.session.id }, {});
    });

    test('sees a conversation that is in no folder too', async () => {
      const client = new host.EngineClient(address);
      const folder = path.join(data, 'gone');
      fs.mkdirSync(folder);
      const { workspace } = await client.call('workspace/create', { request: { path: folder } });
      await until(() => phone.projects().some((project) => project.cwd === folder));
      const made = await phone.aap.createSession({ agent: 'dsh', cwd: folder, initial_send: { client_msg_id: 'loose', parts: text('hello') } }, {});
      await client.call('workspace/delete', { request: { workspaceId: workspace.workspaceId } });
      client.close();
      await until(() => !phone.projects().some((project) => project.cwd === folder));
      const { sessions } = await phone.aap.getSessions({}, {});
      assert.ok(sessions.some((session) => session.id === made.session.id));
      await phone.aap.interrupt({ session_id: made.session.id }, {}).catch(() => {});
    });

    test('stops an answer, and takes back a message that waits', async () => {
      await say('慢慢说');
      await until(async () => last(await now()).some((item) => item.type === 'message'));
      assert.equal((await say('and this')).outcome, 'queued');
      const waiting = await until(async () => { const seen = await now(); return seen.queued.length === 1 ? seen : undefined; });
      await phone.aap.cancelQueued({ session_id: sessionId, queue_id: waiting.queued[0].id }, {});
      await phone.aap.interrupt({ session_id: sessionId }, {});
      const seen = await settled((value) => value.turns.at(-1).status === 'interrupted');
      assert.equal(seen.queued.length, 0);
    });

    test('answers a question', async () => {
      await say('提问');
      const { interactions: [question] } = await until(async () => { const seen = await now(); return seen.interactions.length ? seen : undefined; });
      await phone.aap.interact({ session_id: sessionId, interaction_id: question.id, action_id: 'submit', input: { q: 'Blue' } }, {});
      const seen = await settled((value) => words(value) === 'done');
      assert.match(JSON.stringify(last(seen)), /Blue/);
    });

    test('is asked about a command with the command in it, and its No holds', async () => {
      await phone.aap.setSelections({ session_id: sessionId, values: { permission: 'read-only' } }, {});
      await say('审批');
      const { interactions: [approval] } = await until(async () => { const seen = await now(); return seen.interactions.length ? seen : undefined; });
      assert.equal(approval.role, 'permission');
      assert.match(approval.summary, /echo hello > note\.txt/);
      await phone.aap.interact({ session_id: sessionId, interaction_id: approval.id, action_id: 'reject' }, {});
      await settled((value) => words(value) === 'done');
      assert.equal(fs.existsSync(path.join(data, 'project/note.txt')), false);
    });

    test('approves a plan', async () => {
      await phone.aap.setSelections({ session_id: sessionId, values: { plan_mode: true } }, {});
      await say('计划');
      const { interactions: [plan] } = await until(async () => { const seen = await now(); return seen.interactions.length ? seen : undefined; });
      assert.equal(plan.role, 'plan_review');
      // The plan itself, without the engine's own English for the title above it.
      assert.match(JSON.stringify(plan), /# /);
      assert.equal(String(plan.summary).startsWith('#'), true, plan.summary);
      await phone.aap.interact({ session_id: sessionId, interaction_id: plan.id, action_id: plan.actions[0].id }, {});
      await settled((value) => words(value) === 'done');
    });

    test('offers the app’s own modes by the names the app gives them, and not the one for Bots', async () => {
      const { selections } = await phone.aap.inspectContext({ agent: 'dsh', cwd: path.join(data, 'project') }, {});
      const { options } = selections.find((one) => one.id === 'agent_preset');
      const chat = options.find((option) => option.value === 'chat');
      assert.equal(chat.label, 'Chat mode');
      assert.match(chat.description, /^Chats, searches the web and draws, and reads/);
      assert.equal(options.some((option) => option.value === 'bot'), false);
    });

    test('choosing a model there leaves the phone’s default as it was', async () => {
      const client = new host.EngineClient(address);
      const standard = async () => JSON.stringify((await client.call('session/modelCatalog', {})).default ?? null);
      const earlier = await standard();
      const { selections } = await phone.aap.inspectContext({ session_id: sessionId }, {});
      const models = selections.find((one) => one.id === 'model');
      const other = models.options.find((option) => option.value !== models.value);
      await phone.aap.setSelections({ session_id: sessionId, values: { model: other.value } }, {});
      await pause(300);
      assert.equal(await standard(), earlier);
      client.close();
    });

    test('cannot have the phone send it a file it was not given, nor reach outside its folders', async () => {
      const device = new host.DeviceService(phone);
      const secret = path.join(data, 'credentials.json');
      fs.writeFileSync(secret, '{}');
      await assert.rejects(phone.aap.send({ session_id: sessionId, client_msg_id: 'x', parts: [{ type: 'attachment', path: secret, name: 'x' }] }, {}));
      for (const file of [secret, '/etc/hosts', path.join(data, 'project/../credentials.json')]) {
        await assert.rejects(async () => device.fs_read(file, undefined, undefined, {}), undefined, file);
      }
      fs.symlinkSync(secret, path.join(data, 'project/link'));
      await assert.rejects(async () => device.fs_read(path.join(data, 'project/link'), undefined, undefined, {}));
      fs.writeFileSync(path.join(data, 'project/readme.md'), 'open');
      const file = await device.fs_read(path.join(data, 'project/readme.md'), undefined, undefined, {});
      assert.equal(file.content, 'open');
    });

    test('broken requests are refused one by one and nothing breaks', async () => {
      const wrong = [
        () => phone.aap.getSnapshot({ session_id: 'dsh:not-there' }, {}), () => phone.aap.getSnapshot({ session_id: '../../etc' }, {}),
        () => phone.aap.send({ session_id: sessionId }, {}), () => phone.aap.send({ session_id: sessionId, client_msg_id: 'a', parts: [{ type: 'other' }] }, {}),
        () => phone.aap.interact({ session_id: sessionId, interaction_id: 'gone', action_id: 'allow_once' }, {}),
        () => phone.aap.setSelections({ session_id: sessionId, values: { permission: 'everything', nonsense: 7 } }, {}),
        () => phone.aap.createSession({ agent: 'other', cwd: '/' }, {}), () => phone.aap.createSession({ agent: 'dsh', cwd: '/etc' }, {}),
      ];
      for (const attempt of wrong) await assert.rejects(async () => attempt(), undefined, String(attempt));
      // `nonsense` failed as a whole: the level it came with was not taken either.
      assert.equal((await now()).session.status, 'idle');
      const twice = `m-${randomUUID()}`;
      const send = () => phone.aap.send({ session_id: sessionId, client_msg_id: twice, parts: text('only once') }, {});
      assert.deepEqual(await send(), await send());
      const seen = await settled((value) => words(value) !== '' && last(value)[0].client_msg_id === twice);
      assert.equal(seen.turns.flatMap((turn) => turn.items).filter((item) => item.client_msg_id === twice).length, 1);
    });

    test('sees none of a Bot’s conversations', async () => {
      const client = new host.EngineClient(address);
      const { sessionId: bots } = await client.call('session/create', { request: { workspaceId: workspace, agentPreset: 'bot' } });
      await pause(400);
      const { sessions } = await phone.aap.getSessions({}, {});
      assert.ok(sessions.length > 0);
      assert.ok(!sessions.some((session) => session.id.endsWith(bots)));
      await assert.rejects(phone.aap.getSnapshot({ session_id: host.toRemote(bots) }, {}));
      client.close();
    });

    test('meanwhile the phone itself works as before', async () => { await onThePhone(); });
  });
});
