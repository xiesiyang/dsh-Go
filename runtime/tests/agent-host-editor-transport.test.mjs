import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { createRequire } from 'node:module';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import { HostEditor } from '../agent-host/lib/editor/transport.js';

const CHUNK = 128 * 1024;
const MAX = CHUNK * 32;
const commit = 'a'.repeat(40);
const path = `/oss-${commit}?reconnectionToken=${randomUUID()}&reconnection=false&skipWebSocketFrames=false`;
const streamId = randomUUID();
const open = { op: 'open', streamId, path };
const close = { op: 'close', streamId };
const read = { op: 'read', streamId, waitMs: 5000 };
const send = (...fragments) => ({ op: 'send', streamId, fragments });
function part(data, index = 0, binary = true) {
  return {
    m: '1', i: index, n: Math.max(1, Math.ceil(data.length / CHUNK)), total: data.length, binary,
    d: data.subarray(index * CHUNK, (index + 1) * CHUNK).toString('base64'),
  };
}

class Socket extends EventEmitter {
  writes = [];
  constructor(url, protocols, options) {
    super();
    this.url = url;
    this.options = options;
    assert.deepEqual(protocols, []);
    queueMicrotask(() => this.emit('open'));
  }
  send(bytes, { binary }, cb) { this.writes.push({ bytes, binary }); this.ack = cb; }
  pause() { this.paused = true; }
  resume() { this.paused = false; }
  terminate() { this.terminated = true; }
}

async function setup(t) {
  const editor = new HostEditor(53123, commit, Socket);
  t.after(() => editor.dispose());
  assert.deepEqual(await editor.call(open), { open: true });
  return { editor, call: value => editor.call(value), socket: editor.streams.get(streamId).ws };
}

test('only the fixed loopback REH, exact build and browser reconnect query are accepted', async t => {
  for (const port of [0, -1, 65536, 1.5, '123@localhost']) assert.throws(() => new HostEditor(port, commit, Socket));
  assert.throws(() => new HostEditor(123, 'short', Socket));
  const { editor, socket, call } = await setup(t);
  assert.equal(socket.url, `ws://127.0.0.1:53123${path}`);
  assert.equal(socket.options.maxPayload, MAX);
  assert.equal(socket.options.perMessageDeflate, false);
  assert.equal(socket.options.followRedirects, false);
  await call(close);
  for (const invalid of [null, {}, { ...open, streamId: [streamId] }, { ...open, protocols: ['foo'] }]) {
    await assert.rejects(call(invalid));
  }
  for (const bad of [undefined, `ws://example.test${path}`, path.replace(commit, 'b'.repeat(40)),
    path.replace('?', '/..?'), path.split('?')[0], `${path}&url=foo`, path + '#', path + '\r\n',
    path.replace('skipWebSocketFrames=false', 'skipWebSocketFrames=true'), path.replace('reconnectionToken=', 'reconnectionToken=0'),
    path.replace('reconnection=false', 'skipWebSocketFrames=false'), path.replace('reconnection=false', 'reconnection=1')]) {
    await assert.rejects(call({ ...open, path: bad }));
  }
  assert.equal(editor.streams.size, 0);
  await call({ ...open, path: path.replace('reconnection=false', 'reconnection=true') });
});

test('pending opens reserve slots; abort, delayed close, peer errors and disposal release exactly once', async t => {
  const editor = new HostEditor(123, commit, Socket);
  t.after(() => editor.dispose());
  const pending = editor.call(open);
  const old = editor.streams.get(streamId).ws;
  const early = editor.call(read);
  const closed = editor.call(close);
  const replacement = editor.call(open);
  old.emit('close', 1000);
  await assert.rejects(pending);
  await assert.rejects(early, /not open/);
  await closed;
  await replacement;
  assert.equal(old.terminated, true);
  assert.equal(editor.streams.size, 1);
  await assert.rejects(editor.call(open), /limit/);
  const attempts = Array.from({ length: 7 }, () => editor.call({ ...open, streamId: randomUUID() }));
  await assert.rejects(editor.call({ ...open, streamId: randomUUID() }), /limit/);
  await Promise.all(attempts);
  const ws = editor.streams.get(streamId).ws;
  ws.emit('error', new Error('offline'));
  assert.equal(editor.streams.size, 7);
  await editor.call(open);
  const reader = editor.call(read);
  const writer = editor.call(send(part(Buffer.from('flush'))));
  editor.dispose();
  editor.dispose();
  assert.deepEqual(await reader, { items: [], closed: true });
  await assert.rejects(writer, /closed/);
  assert.equal(editor.streams.size, 0);
  await assert.rejects(editor.call(open), /closed/);
});

test('single in-flight read and send, timeout and write failures', async t => {
  const { editor, socket, call } = await setup(t);
  for (const waitMs of [-1, '1', 15001, 1.1]) await assert.rejects(call({ ...read, waitMs }), /invalid wait/);
  assert.deepEqual(await call({ ...read, waitMs: 1 }), { items: [], closed: false });
  const reader = call(read);
  await assert.rejects(call(read), /concurrent/);
  const request = send(part(Buffer.from('hello'), 0, false));
  const write = call(request);
  await assert.rejects(call(request), /concurrent/);
  socket.ack();
  assert.deepEqual(await write, { accepted: true });
  assert.deepEqual(socket.writes, [{ bytes: Buffer.from('hello'), binary: false }]);
  socket.emit('message', Buffer.alloc(0), true);
  assert.deepEqual(await reader, { items: [part(Buffer.alloc(0))], closed: false });
  const failed = call(request);
  socket.ack(new Error('write failed'));
  await assert.rejects(failed, /write failed/);
  assert.equal(editor.streams.size, 0);
  assert.equal(socket.terminated, true);
});

test('reject malformed or oversized batches before allocating an assembly or writing a partial batch', async t => {
  const { socket, call } = await setup(t);
  const first = part(Buffer.alloc(CHUNK + 1));
  const empty = part(Buffer.alloc(0));
  const one = part(Buffer.from('a'));
  for (const request of [send(), send(...Array(33).fill(empty)), send(null), send(one, first),
    send({ ...first, n: 2 ** 32 }), send({ ...first, total: MAX + 1, n: 33 }), send({ ...first, d: one.d }),
    send({ ...one, i: 0.5 }), send({ ...one, m: '' }), send({ ...one, binary: 0 }), send({ ...one, total: -1 }),
    send({ ...one, d: 'YR==' }), send(one, { ...one, d: '!!!!' }), send({ ...one, d: 'YWJj' }),
    send(part(Buffer.from([255]), 0, false)), send(part(Buffer.alloc(CHUNK + 1), 1))]) {
    await assert.rejects(call(request));
  }
  assert.equal(socket.writes.length, 0);
  await call(send(first));
  const last = part(Buffer.alloc(CHUNK + 1), 1);
  for (const invalid of [first, { ...last, m: '2' }, { ...last, binary: false }, one]) {
    await assert.rejects(call(send(invalid)), /order/);
  }
  const finished = call(send(last));
  socket.ack();
  await finished;
  assert.deepEqual(socket.writes[0].bytes, Buffer.alloc(CHUNK + 1));
});

test('assembly quota is shared across streams and reclaimed on close', async t => {
  const { call } = await setup(t);
  const first = send(part(Buffer.alloc(MAX)));
  const writing = call(first);
  const duplicate = call(first);
  await writing;
  await assert.rejects(duplicate, /concurrent/);
  for (let i = 0; i < 3; i++) {
    const other = randomUUID();
    await call({ ...open, streamId: other });
    await call({ ...first, streamId: other });
  }
  const fifth = randomUUID();
  await call({ ...open, streamId: fifth });
  await assert.rejects(call({ ...first, streamId: fifth }), /assembly limit/);
  await call(close);
  await call({ ...first, streamId: fifth });
});

test('batch counts cover empty messages; overflowing the paused decoder fails closed', async t => {
  const { editor, socket, call } = await setup(t);
  const empty = Buffer.alloc(0);
  for (let i = 0; i < 256; i++) socket.emit('message', empty, false);
  assert.equal(socket.paused, true);
  for (let i = 0; i < 4; i++) assert.equal((await call(read)).items.length, 32);
  assert.equal(socket.paused, false);
  for (let i = 0; i < 512; i++) socket.emit('message', empty, false);
  assert.equal(editor.streams.size, 0);
  assert.equal(socket.terminated, true);
  await call(open);
  const ws = editor.streams.get(streamId).ws;
  ws.emit('message', Buffer.alloc(MAX), true);
  assert.equal(ws.paused, true);
  ws.emit('message', Buffer.alloc(MAX), true);
  assert.equal(editor.streams.size, 0);
});

test('drain a clean final message but discard buffered output on revocation', async t => {
  const { editor, socket, call } = await setup(t);
  const last = Buffer.alloc(CHUNK + 8, 42);
  socket.emit('message', last, true);
  socket.emit('close', 1000);
  assert.deepEqual(await call(read), { items: [part(last)], closed: false });
  assert.deepEqual(await call(read), { items: [part(last, 1)], closed: true });
  assert.equal(editor.streams.size, 0);
  await call(open);
  const ws = editor.streams.get(streamId).ws;
  const pending = call(read);
  ws.emit('message', last, true);
  editor.dispose();
  assert.deepEqual(await pending, { items: [], closed: true });
});

// The dependency-free Host suite also runs without an REH install. For real
// framing and TCP backpressure set NODE_PATH to the REH node_modules directory.
const require = createRequire(import.meta.url);
let ws;
try { ws = require('ws'); } catch (error) { if (error.code !== 'MODULE_NOT_FOUND') throw error; }

test('loopback ws: 4 MiB roundtrip, real backpressure and peer close', {
  skip: !ws && 'requires REH ws', timeout: 10000,
}, async t => {
  const server = new ws.WebSocketServer({ host: '127.0.0.1', port: 0, perMessageDeflate: false });
  await once(server, 'listening');
  const editor = new HostEditor(server.address().port, commit, ws.WebSocket);
  t.after(async () => {
    editor.dispose();
    for (const socket of server.clients) socket.terminate();
    await new Promise(resolve => server.close(resolve));
  });
  const peer = once(server, 'connection');
  await editor.call(open);
  const [socket, request] = await peer;
  assert.equal(request.url, path);
  const inbound = once(socket, 'message');
  const data = Buffer.alloc(MAX);
  for (let i = 0; i < 32; i++) {
    data.fill(i, i * CHUNK, (i + 1) * CHUNK);
    await editor.call(send(part(data, i)));
  }
  assert.deepEqual(await inbound, [data, true]);
  const arrived = once(editor.streams.get(streamId).ws, 'message');
  socket.send(data);
  await arrived;
  assert.equal(editor.stats.paused, 1);
  for (let i = 0; i < 32; i++) assert.deepEqual(await editor.call(read), { items: [part(data, i)], closed: false });
  assert.equal(editor.stats.resume, 1);
  assert.equal(editor.stats.receivedBytes, MAX);
  assert.equal(editor.stats.sentBytes, MAX);
  const pending = editor.call(read);
  socket.close(1000);
  assert.deepEqual(await pending, { items: [], closed: true });
  assert.equal(editor.streams.size, 0);
});
