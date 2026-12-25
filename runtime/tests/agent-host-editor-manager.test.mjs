import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setImmediate as tick } from 'node:timers/promises';
import { createEditorManager } from '../agent-host/lib/editor/manager.js';

const commit = 'a'.repeat(40);
const start = { op: 'start', sessionKey: 'codex/main', commit };
const stop = ({ instanceId }) => ({ op: 'stop', instanceId });
const open = ({ instanceId }, streamId = randomUUID()) => ({ op: 'open', instanceId, streamId,
  path: `/oss-${commit}?reconnectionToken=${randomUUID()}&reconnection=false&skipWebSocketFrames=false` });
const device = { clientDeviceId: 'device-A', identityKey: 'key-A' };

function peer(controller = new AbortController()) {
  return { ...device, connectionId: randomUUID(), signal: controller.signal };
}

function fixture(t, options = {}) {
  const root = mkdtempSync(join(realpathSync(tmpdir()), 'dsh-go-editor-test-'));
  const main = join(root, 'main'), worktree = join(root, 'other'), extensionsDir = join(root, 'extensions');
  for (const directory of [main, worktree, extensionsDir]) mkdirSync(directory);
  writeFileSync(join(root, 'product.json'), JSON.stringify({ commit }));
  const sessions = [
    { key: 'codex/main', instanceId: 'one', cwd: main, backendId: 'codex' },
    { key: 'codex/worktree', instanceId: 'two', cwd: worktree, backendId: 'codex' },
    { key: 'claude/other', instanceId: 'three', cwd: main, backendId: 'claude' },
  ];
  const listeners = new Map(), runs = [], sockets = [], grants = new Set(['codex/main']);
  const hub = {
    liveSessions: () => sessions,
    attach(key, listener) {
      listeners.set(listener, key);
      return { ...sessions.find(s => s.key === key), detach: () => listeners.delete(listener) };
    },
    close(key) {
      sessions.splice(sessions.findIndex(s => s.key === key), 1);
      for (const [tell, attached] of listeners) if (key === attached) tell({ op: 'closed', key });
    },
  };
  class Socket extends EventEmitter {
    constructor(url) {
      super();
      this.url = url;
      sockets.push(this);
      queueMicrotask(() => this.emit('open'));
    }
    terminate() { this.terminated = true; }
  }
  const manager = createEditorManager({ hub, rehRoot: root, extensionsDir,
    authorize: ({ clientDeviceId, identityKey, sessionKey, sessionInstanceId, folder }) =>
      clientDeviceId === device.clientDeviceId && identityKey === device.identityKey
      && (!sessionKey || (grants.has(sessionKey) && sessions.some(s =>
        s.key === sessionKey && s.instanceId === sessionInstanceId && s.cwd === folder))),
    async launch(request) {
      const exit = Promise.withResolvers();
      const run = { request, exit: exit.resolve, disposed: 0 };
      runs.push(run);
      await options.beforeLaunch?.(run);
      return { port: 29000 + runs.length, WebSocketImpl: Socket, connectionToken: randomUUID(), exited: exit.promise,
        async dispose() { run.disposed++; exit.resolve(); await options.beforeDispose?.(); } };
    },
    ...options.settings,
  });
  t.after(async () => {
    await manager.dispose();
    assert.equal(listeners.size, 0);
    assert.equal(manager.snapshot().instances, 0);
    assert.equal(realpathSync(root), root);
    rmSync(root, { recursive: true, force: true });
  });
  return { manager, hub, sessions, grants, runs, sockets, main, worktree, extensionsDir, listeners };
}

test('editor binds only a granted device/key pair and a live Codex worktree with the installed commit', async t => {
  const { manager, sessions, grants, runs, worktree, extensionsDir } = fixture(t);
  const { bindEditor } = manager;
  assert.equal(bindEditor({ ...peer(), identityKey: 'wrong' }), undefined);
  assert.equal(bindEditor({ ...peer(), clientDeviceId: 'wrong' }), undefined);
  assert.equal(bindEditor({ ...peer(), signal: AbortSignal.abort() }), undefined);
  const call = bindEditor(peer());
  grants.add('claude/other');
  for (const override of [{ sessionKey: 'absent' }, { sessionKey: 'claude/other' }, { sessionKey: 'codex/worktree' },
    { folder: worktree }, { cwd: worktree }, { commit: 'b'.repeat(40) }, { port: 1234 }]) {
    await assert.rejects(call({ ...start, ...override }));
  }
  sessions[0].cwd = 'not-absolute';
  await assert.rejects(call(start));
  assert.equal(runs.length, 0);
  grants.add('codex/worktree');
  const lease = await call({ ...start, sessionKey: 'codex/worktree' });
  assert.equal(lease.folder, worktree);
  assert.equal(lease.commit, commit);
  assert.equal(runs[0].request.folder, worktree);
  assert.equal(runs[0].request.extensionsDir, extensionsDir);
  assert(!JSON.stringify(manager.snapshot()).includes(lease.connectionToken));
  await assert.rejects(call({ op: 'open' }));
  await assert.rejects(call({ op: 'stop' }));
  await assert.rejects(call({ op: 'proxy', instanceId: lease.instanceId }));
});

test('parallel windows share startup, not streams; stopping twice cannot tear down the other lease', async t => {
  const gate = Promise.withResolvers();
  const { manager, runs, sockets } = fixture(t, { beforeLaunch: () => gate.promise, settings: { maxWindows: 2 } });
  const call = manager.bindEditor(peer());
  const first = call(start), second = call(start);
  await tick();
  assert.equal(manager.snapshot().starting, 1);
  assert.equal(runs.length, 1);
  await assert.rejects(call(start));
  gate.resolve();
  const [a, b] = await Promise.all([first, second]);
  assert.notEqual(a.instanceId, b.instanceId);
  assert.equal(a.connectionToken, b.connectionToken);
  const streamId = randomUUID();
  await call(open(a, streamId));
  await call(open(b, streamId));
  assert.equal(manager.snapshot().streams, 2);
  assert.deepEqual(await call(stop(a)), { closed: true });
  assert.deepEqual(await call(stop(a)), { closed: true });
  assert(sockets[0].terminated && !sockets[1].terminated);
  assert.equal(manager.snapshot().leases, 1);
  await assert.rejects(call(open(a)));
  assert.equal(runs[0].disposed, 0);
  await call(stop(b));
  assert.equal(runs[0].disposed, 1);
  assert.equal(manager.snapshot().instances, 0);
});

test('connections and sessions are isolated; abort cancels blocked reads and a closing REH still costs a slot', async t => {
  const gate = Promise.withResolvers();
  const { manager, runs, grants } = fixture(t, { settings: { maxInstances: 2 }, beforeDispose: () => gate.promise });
  const controller = new AbortController();
  const a = manager.bindEditor(peer(controller)), b = manager.bindEditor(peer());
  const first = await a(start), second = await b(start);
  assert.notEqual(first.connectionToken, second.connectionToken);
  await assert.rejects(a(open(second)));
  await a(stop(second));
  const opening = open(first);
  await a(opening);
  const pending = assert.rejects(a({ ...opening, op: 'read', waitMs: 15_000 }));
  controller.abort();
  await pending;
  assert.equal(manager.snapshot().connections, 1);
  await assert.rejects(a(start));
  grants.add('codex/worktree');
  const other = { ...start, sessionKey: 'codex/worktree' };
  await assert.rejects(b(other));
  gate.resolve();
  await tick();
  await b(open(second));
  const third = await b(other);
  assert.notEqual(second.folder, third.folder);
  assert.equal(runs.length, 3);
});

test('revoking the exact peer during startup fences all pending leases and reaps a late process once', async t => {
  const gate = Promise.withResolvers();
  const { manager, runs } = fixture(t, { beforeLaunch: () => gate.promise });
  const call = manager.bindEditor(peer());
  const pending = [assert.rejects(call(start)), assert.rejects(call(start))];
  await tick();
  await manager.revoke({ ...device, identityKey: 'wrong' });
  assert.equal(runs[0].request.signal.aborted, false);
  const closing = manager.revoke(device);
  assert.equal(runs[0].request.signal.aborted, true);
  await assert.rejects(call(start));
  gate.resolve();
  await Promise.all([...pending, closing, manager.dispose()]);
  assert.equal(runs[0].disposed, 1);
  assert.equal(manager.bindEditor(peer()), undefined);
});

test('session closure, process exit, and policy withdrawal invalidate leases without dropping the peer', async t => {
  const { manager, runs, sessions, hub, grants, worktree, listeners } = fixture(t);
  const call = manager.bindEditor(peer());
  const first = await call(start);
  const reopened = { ...sessions[0], instanceId: 'new-instance', cwd: worktree };
  hub.close(start.sessionKey);
  sessions.push(reopened);
  await assert.rejects(call(open(first)));
  await tick();
  const second = await call(start);
  assert.equal(second.folder, worktree);
  runs[1].exit();
  await tick();
  await assert.rejects(call(open(second)));
  const third = await call(start);
  grants.clear();
  await assert.rejects(call(open(third)));
  await tick();
  assert.deepEqual(runs.map(r => r.disposed), [1, 1, 1]);
  assert.equal(listeners.size, 0);
  assert.equal(manager.snapshot().connections, 1);
});

test('startup failures release capacity and attachments; a retry starts cleanly', async t => {
  let fail = true;
  const { manager, listeners } = fixture(t, { settings: { maxInstances: 1 }, beforeLaunch() {
    if (fail) throw new Error('startup failed');
  } });
  const call = manager.bindEditor(peer());
  await Promise.all([assert.rejects(call(start), /startup failed/), assert.rejects(call(start), /startup failed/)]);
  assert.equal(listeners.size, 0);
  assert.equal(manager.snapshot().instances, 0);
  fail = false;
  await call(start);
  assert.equal(manager.snapshot().instances, 1);
});

test('cleanup errors are observed on peer abort and process exit, but still reject an explicit stop', async t => {
  const warnings = [];
  const { manager, runs } = fixture(t, { settings: { logger: { warn: message => warnings.push(message) } },
    beforeDispose() { throw new Error('private path'); } });
  const controller = new AbortController();
  await manager.bindEditor(peer(controller))(start);
  controller.abort();
  await tick();
  const call = manager.bindEditor(peer());
  await call(start);
  runs[1].exit();
  await tick();
  await assert.rejects(call(stop(await call(start))), /private path/);
  assert.equal(manager.snapshot().cleanupFailures, 3);
  assert.deepEqual(warnings, Array(3).fill('Editor process cleanup failed'));
});

test('only involuntary closure notifies live leases; disconnect also withdraws the capability once', async t => {
  const { manager, hub, grants } = fixture(t);
  grants.add('codex/worktree');
  const notices = [];
  const call = manager.bindEditor({ ...peer(),
    onEditorClosed: id => notices.push(id),
    onEditorRevoked: () => notices.push('revoked'),
  });
  const explicit = await call(start), byHub = await call(start);
  const byRevoke = await call({ ...start, sessionKey: 'codex/worktree' });
  await call(stop(explicit));
  assert.deepEqual(notices, []);
  hub.close(start.sessionKey);
  assert.deepEqual(notices, [byHub.instanceId]);
  await manager.revoke(device);
  await manager.dispose();
  assert.deepEqual(notices, [byHub.instanceId, byRevoke.instanceId, 'revoked']);
});
