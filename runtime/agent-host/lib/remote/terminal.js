// Remote splits DSH Web's duplex terminal/attach into a follow stream and
// one input RPC at a time. Only that stream's local socket may carry input.
const unavailable = () => ({
  ok: false, error: { code: 'terminal/unavailable', message: 'Terminal attachment is unavailable', details: {} },
});
const refused = reason => ({
  ok: false, error: { code: 'terminal/control-unavailable', message: 'Terminal input refused', details: { reason } },
});

export function findTerminal(streams, { agentId, id, attachmentId }) {
  for (const { terminal } of streams.values()) {
    if (terminal && terminal.agentId === agentId && terminal.id === id && terminal.attachmentId === attachmentId) {
      return terminal;
    }
  }
}

export function terminalInput(streams, endpoint, args) {
  const terminal = findTerminal(streams, args);
  if (!terminal) return unavailable();
  return terminal.input(endpoint === 'terminal/write'
    ? { type: 'write', data: args.data }
    : { type: 'resize', cols: args.cols, rows: args.rows });
}

export function attachTerminal(ws, streamId, { agentId, id, attachmentId }, emitFrame) {
  let writable = false, sequence = 0, pending;
  return {
    agentId, id, attachmentId,
    input(command) {
      if (!writable) return refused('read-only');
      if (pending || ws.readyState !== WebSocket.OPEN) return unavailable();
      const value = { ...command, sequence: ++sequence };
      ws.send(JSON.stringify({ type: 'item', streamId, value }));
      pending = Promise.withResolvers();
      return pending.promise;
    },
    frame(value) {
      if (value.type === 'ack') {
        if (value.sequence !== sequence) return;
        if (value.refusal) writable = false;
        pending?.resolve(value.refusal ? refused(value.refusal) : { ok: true });
        pending = undefined;
        return;
      }
      if (value.type === 'snapshot' || value.type === 'state') {
        writable = value.writable === true;
        const info = { ...value.info, controllerId: writable ? attachmentId : undefined };
        value = { ...value, info };
      }
      return emitFrame(value);
    },
    close() {
      pending?.resolve(unavailable());
      pending = undefined;
    },
  };
}
