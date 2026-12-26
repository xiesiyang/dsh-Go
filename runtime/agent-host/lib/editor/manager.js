import { randomUUID } from 'node:crypto';
import { realpathSync, statSync } from 'node:fs';
import { isAbsolute } from 'node:path';
import { launchReh, rehCommit } from './reh.js';
import { HostEditor } from './transport.js';

const refused = () => new Error('Editor operation refused');

/**
 * The synchronous Host policy must match BOTH clientDeviceId and identityKey, then
 * authorize the exact live session and canonical folder when sessionKey is present.
 * Withdraw the grant in the policy before revoke() to deny future connections too.
 */
export function createEditorManager({
  hub, rehRoot, authorize, extensionsDir, maxInstances = 4, maxWindows = 4, launch = launchReh, logger,
}) {
  if (typeof authorize !== 'function' || !Number.isSafeInteger(maxInstances) || maxInstances < 1
    || !Number.isSafeInteger(maxWindows) || maxWindows < 1) throw new Error('Invalid editor settings');
  rehRoot = realpathSync(rehRoot);
  if (extensionsDir !== undefined) extensionsDir = realpathSync(extensionsDir);
  const commit = rehCommit(rehRoot);
  const connections = new Set(), instances = new Set();
  let disposed = false, cleanupFailures = 0;

  function allowed(peer, instance) {
    const { clientDeviceId, identityKey, connectionId } = peer;
    const request = { clientDeviceId, identityKey, connectionId };
    if (instance) Object.assign(request, {
      sessionKey: instance.sessionKey, sessionInstanceId: instance.sessionInstanceId, folder: instance.folder,
    });
    try { return authorize(request) === true; }
    catch { return false; }
  }

  function release(lease) {
    lease.editor?.dispose();
    lease.instance.windows.delete(lease.instanceId);
  }

  // Notification delivery must not postpone revocation or resource cleanup.
  async function notify(send) {
    try { await send(); }
    catch { logger?.warn?.('Editor closure notification failed'); }
  }

  // Fence access synchronously, including pending opens and reads. A late runner
  // still occupies its slot until its process and private directory are gone.
  function retire(instance) {
    if (instance.closing) return instance.closing;
    instance.closing = instance.ready.then(server => server.dispose(), () => {}).finally(() => instances.delete(instance));
    // Abort, Hub close and process exit are notifications, not RPCs. Observe the
    // failure here even when nobody awaits it, without exposing paths or tokens.
    instance.closing.catch(() => {
      cleanupFailures++;
      logger?.warn?.('Editor process cleanup failed');
    });
    instance.abort.abort();
    for (const lease of instance.windows.values()) {
      release(lease);
      if (lease.editor) void notify(() => instance.connection.peer.onEditorClosed?.(lease.instanceId));
    }
    instance.detach();
    return instance.closing;
  }

  function disconnect(connection) {
    connections.delete(connection);
    connection.peer.signal.removeEventListener('abort', connection.onAbort);
    for (const instance of instances) if (instance.connection === connection) retire(instance);
    void notify(() => connection.peer.onEditorRevoked?.());
  }

  function ensureGranted(instance) {
    if (instance.closing || !allowed(instance.connection.peer, instance)) {
      void retire(instance);
      throw refused();
    }
  }

  function acquire(connection, sessionKey) {
    const live = hub.liveSessions().find(session => session.key === sessionKey);
    if (live?.backendId !== 'codex' || !live.instanceId || live.status === 'disposed'
      || typeof live.cwd !== 'string' || !isAbsolute(live.cwd)) throw refused();
    const folder = realpathSync(live.cwd);
    if (!statSync(folder).isDirectory()) throw refused();
    const current = [...instances].find(i => i.connection === connection && i.sessionKey === sessionKey);
    if (current) {
      ensureGranted(current);
      if (current.sessionInstanceId !== live.instanceId || current.folder !== folder) {
        void retire(current);
        throw refused();
      }
      if (current.windows.size >= maxWindows) throw refused();
      return current;
    }
    const instance = {
      connection, sessionKey, sessionInstanceId: live.instanceId, folder, abort: new AbortController(), windows: new Map(),
    };
    if (instances.size >= maxInstances || !allowed(connection.peer, instance)) throw refused();
    const attached = hub.attach(sessionKey, message => {
      if (message.op === 'closed') void retire(instance);
    });
    instance.detach = attached.detach;
    instances.add(instance);
    instance.ready = Promise.resolve().then(() => {
      instance.abort.signal.throwIfAborted();
      return launch({ rehRoot, commit, folder, extensionsDir, signal: instance.abort.signal });
    }).then(server => {
      instance.started = true;
      server.exited.then(() => { void retire(instance); });
      return server;
    });
    return instance;
  }

  async function start(connection, params) {
    if (typeof params.sessionKey !== 'string'
      || Object.keys(params).some(k => !['op', 'sessionKey', 'commit'].includes(k))) throw refused();
    if (params.commit !== commit) throw Object.assign(refused(), { code: 'EDITOR_VERSION_MISMATCH' });
    const instance = acquire(connection, params.sessionKey);
    // Share the REH only, never a stream namespace or the ability to close another window.
    const instanceId = randomUUID();
    const lease = { instanceId, instance };
    instance.windows.set(instanceId, lease);
    try {
      const server = await instance.ready;
      ensureGranted(instance);
      if (!instance.windows.has(instanceId)) throw refused();
      lease.editor = new HostEditor(server.port, commit, server.WebSocketImpl);
      return { instanceId, folder: instance.folder, connectionToken: server.connectionToken, commit };
    } catch (error) {
      release(lease);
      if (!instance.windows.size) await retire(instance);
      throw error;
    }
  }

  async function call(connection, params) {
    if (!connections.has(connection) || !params) throw refused();
    if (params.op === 'start') return start(connection, params);
    const { instanceId } = params;
    if (typeof instanceId !== 'string' || !instanceId) throw refused();
    const instance = [...instances].find(i => i.connection === connection && i.windows.has(instanceId));
    const lease = instance?.windows.get(instanceId);
    if (params.op === 'stop') {
      if (lease) {
        release(lease);
        if (!instance.windows.size) await retire(instance);
      }
      return { closed: true };
    }
    if (!lease?.editor || !['open', 'send', 'read', 'close'].includes(params.op)) throw refused();
    ensureGranted(instance);
    const result = await lease.editor.call(params);
    if (!instance.windows.has(instanceId)) throw refused();
    ensureGranted(instance);
    return result;
  }

  function bindEditor(peer) {
    if (disposed || !peer?.clientDeviceId || !peer.identityKey || !peer.connectionId
      || !peer.signal || peer.signal.aborted || !allowed(peer)) return undefined;
    const connection = { peer, onAbort: () => disconnect(connection) };
    connections.add(connection);
    peer.signal.addEventListener('abort', connection.onAbort, { once: true });
    return params => call(connection, params);
  }

  async function revoke({ clientDeviceId, identityKey }) {
    const matches = ({ peer }) => peer.clientDeviceId === clientDeviceId && peer.identityKey === identityKey;
    for (const connection of connections) if (matches(connection)) disconnect(connection);
    await Promise.all([...instances].filter(i => matches(i.connection)).map(retire));
  }

  async function dispose() {
    disposed = true;
    for (const connection of connections) disconnect(connection);
    await Promise.all([...instances].map(retire));
  }

  function snapshot() {
    const editors = [];
    let streams = 0, starting = 0;
    for (const instance of instances) {
      if (!instance.started && !instance.closing) starting++;
      for (const { instanceId, editor } of instance.windows.values()) {
        streams += editor?.streams.size ?? 0;
        editors.push({ instanceId, sessionKey: instance.sessionKey,
          connectionId: instance.connection.peer.connectionId, stats: { ...editor?.stats } });
      }
    }
    return { connections: connections.size, instances: instances.size, starting, leases: editors.length, streams, editors, cleanupFailures };
  }

  return { bindEditor, revoke, dispose, snapshot };
}
