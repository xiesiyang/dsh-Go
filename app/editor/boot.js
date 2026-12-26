const launch = location.hash.slice(1);
history.replaceState(null, '', '/');
globalThis._VSCODE_FILE_ROOT = location.origin + '/out/';

async function post(path, secret) {
  const result = await fetch(path, {
    method: 'POST', headers: { Authorization: `Bearer ${secret}` },
    credentials: 'omit', redirect: 'error', mode: 'same-origin',
  });
  if (!result.ok) throw new Error('Editor access denied');
  return result.json();
}

// Implement the embedding API's IWebSocket rather than patching WebSocket
// globally. Each new connection (including retries) needs a fresh ticket.
function socketFactory(authority, access) {
  return { create(url) {
    const target = new URL(url);
    if (target.protocol !== 'ws:' || target.host !== authority || target.username || target.password) {
      throw new Error('Invalid editor endpoint');
    }
    const events = new EventTarget();
    const listen = type => listener => {
      const handle = event => listener(event.detail);
      events.addEventListener(type, handle);
      return { dispose: () => events.removeEventListener(type, handle) };
    };
    const emit = (type, detail) => events.dispatchEvent(new CustomEvent(type, { detail }));
    let socket, closed = false;
    post('/ticket', access).then(({ ticket }) => {
      if (closed) return;
      target.searchParams.append('dshTicket', ticket);
      socket = new WebSocket(target);
      socket.binaryType = 'arraybuffer';
      socket.onopen = () => emit('open');
      socket.onmessage = event => emit('data', event.data);
      socket.onerror = () => emit('error', new Error('Editor connection failed'));
      socket.onclose = event => emit('close', { code: event.code, reason: '', wasClean: event.wasClean });
    }).catch(() => emit('error', new Error('Editor connection unavailable')));
    return {
      onData: listen('data'), onOpen: listen('open'), onClose: listen('close'), onError: listen('error'),
      send(data) { if (socket?.readyState === WebSocket.OPEN) socket.send(data); },
      close() { closed = true; socket?.close(); },
    };
  } };
}

async function start() {
  const { authority, token, access, folder } = await post('/bootstrap', launch);
  const api = await import('/out/vs/workbench/workbench.web.main.internal.js');
  api.create(document.querySelector('main'), {
    remoteAuthority: authority,
    connectionToken: token,
    webSocketFactory: socketFactory(authority, access),
    workspaceProvider: {
      workspace: { folderUri: api.URI.from({ scheme: 'vscode-remote', authority, path: folder }) },
      trusted: true, open: async () => false,
    },
    additionalBuiltinExtensions: [api.URI.parse(location.origin + '/guard')],
    configurationDefaults: {
      'workbench.startupEditor': 'none', 'workbench.tips.enabled': false,
      'workbench.colorTheme': 'Visual Studio Dark',
      'telemetry.telemetryLevel': 'off', 'chat.disableAIFeatures': true,
      'extensions.autoCheckUpdates': false, 'extensions.autoUpdate': false,
      'remote.autoForwardPorts': false, 'terminal.integrated.gpuAcceleration': 'off',
    },
  });
  await api.workspace.didResolveRemoteAuthority();
  globalThis.dshEditorDirty = async requestId => {
    let dirty = true;
    try { dirty = await api.commands.executeCommand('dshGo.hasUnsavedChanges') !== false; }
    catch { /* A worker that did not answer cannot certify a clean workspace. */ }
    globalThis.chrome?.webview?.postMessage(`${dirty ? 'dirty' : 'clean'}:${requestId}`);
    return dirty;
  };
  document.getElementById('status').remove();
}

start().catch(error => {
  console.error('[dsh-editor] boot failed', error);
  document.getElementById('status').textContent = navigator.language.startsWith('zh')
    ? '工作台启动失败。请检查离线安装和主机连接，然后重新打开。'
    : 'Could not start the editor. Check the offline installation and Host connection, then reopen.';
  throw error;
});
