import { isUtf8 } from 'node:buffer';

const CHUNK = 128 * 1024;
const MAX_BATCH = 32;
const MAX_MESSAGE = 4 * 1024 * 1024;
const HIGH_WATER = 2 * 1024 * 1024;
const MAX_WAIT = 15_000;
// Pausing the socket does not stop messages already in the WS decoder. Bound
// those too, including bursts of empty messages that cost no byte credit.
const HIGH_COUNT = 256;
const TOKEN = /^reconnectionToken=[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;

function checkPath(path, prefix, protocols) {
  if (typeof path !== 'string' || path.length > 256 || !path.startsWith(prefix)
    || (protocols !== undefined && (!Array.isArray(protocols) || protocols.length))) throw new Error('invalid path');
  const fields = path.slice(prefix.length).split('&');
  if (fields.length !== 3 || !fields.some(s => TOKEN.test(s)) || !fields.includes('skipWebSocketFrames=false')
    || !fields.some(s => s === 'reconnection=true' || s === 'reconnection=false')) throw new Error('invalid query');
}

/** One authorized REH instance. Its trusted installation provides the ws constructor. */
export class HostEditor {
  streams = new Map();
  disposed = false;
  stats = {
    calls: 0, readCalls: 0, sendCalls: 0, sentBytes: 0, receivedBytes: 0,
    largestInboundMessage: 0, largestOutboundMessage: 0, paused: 0, resume: 0,
  };

  constructor(port, commit, WebSocketImpl) {
    if (!Number.isInteger(port) || port < 1 || port > 65535 || typeof commit !== 'string'
      || !/^[a-f0-9]{40}$/.test(commit) || typeof WebSocketImpl !== 'function') throw new Error('invalid REH');
    this.origin = `ws://127.0.0.1:${port}`;
    this.prefix = `/oss-${commit}?`;
    this.WebSocket = WebSocketImpl;
  }

  async call(value) {
    if (this.disposed) throw new Error('closed');
    const id = value?.streamId;
    if (typeof id !== 'string' || !/^[a-f0-9-]{20,64}$/.test(id)) throw new Error('invalid stream');
    this.stats.calls++;
    const stream = this.streams.get(id);
    if (value.op === 'open') {
      if (stream || this.streams.size >= 8) throw new Error('stream limit');
      checkPath(value.path, this.prefix, value.protocols);
      const ws = new this.WebSocket(this.origin + value.path, [], {
        perMessageDeflate: false, followRedirects: false, maxPayload: MAX_MESSAGE, handshakeTimeout: MAX_WAIT,
      });
      const next = new HostStream(ws, this.stats, () => this.streams.delete(id));
      this.streams.set(id, next);
      await next.open();
      if (next.closed) throw new Error('open failed');
      return { open: true };
    }
    if (!stream) throw new Error('missing stream');
    if (value.op === 'close') { stream.close(); return { closed: true }; }
    if (!stream.opened) throw new Error('not open');
    if (value.op === 'send') {
      if (stream.closed || stream.sending) throw new Error('closed or concurrent send');
      const batch = decodeBatch(value.fragments, stream.partial);
      if (batch.partial && !stream.partial && [...this.streams.values()].filter(s => s.partial).length >= 4) {
        throw new Error('assembly limit');
      }
      stream.sending = true;
      try { return await stream.send(batch); }
      finally { stream.sending = false; }
    }
    if (value.op === 'read') {
      if (stream.reading) throw new Error('concurrent read');
      stream.reading = true;
      try { return await stream.read(value.waitMs); }
      finally { stream.reading = false; }
    }
    throw new Error('unknown op');
  }

  dispose() {
    this.disposed = true;
    for (const stream of this.streams.values()) stream.close();
  }
}

const count = size => Math.max(1, Math.ceil(size / CHUNK));

// Validate the entire RPC before any message reaches REH. The client sends
// fragments in order, so only one unfinished message per stream is necessary.
function decodeBatch(fragments, partial) {
  if (!Array.isArray(fragments) || !fragments.length || fragments.length > MAX_BATCH) throw new Error('invalid batch');
  const messages = [];
  let size = 0;
  for (const fragment of fragments) {
    const { m, i, n, total, binary, d } = fragment ?? {};
    if (typeof m !== 'string' || !/^[a-zA-Z0-9_-]{1,64}$/.test(m) || typeof binary !== 'boolean'
      || !Number.isInteger(total) || total < 0 || total > MAX_MESSAGE || n !== count(total)
      || !Number.isInteger(i) || i < 0 || i >= n || typeof d !== 'string') throw new Error('invalid fragment');
    if (i !== (partial?.parts.length ?? 0) || (partial && (partial.m !== m || partial.total !== total
      || partial.binary !== binary))) throw new Error('out of order');
    const expected = Math.min(CHUNK, total - i * CHUNK);
    size += expected;
    if (size > CHUNK || d.length !== Math.ceil(expected / 3) * 4) throw new Error('fragment size');
    const bytes = Buffer.from(d, 'base64');
    if (bytes.length !== expected || bytes.toString('base64') !== d) throw new Error('invalid base64');
    if (i + 1 < n) {
      partial = { m, total, binary, parts: [...(partial?.parts ?? []), bytes] };
    } else {
      const data = partial ? Buffer.concat([...partial.parts, bytes]) : bytes;
      if (!binary && !isUtf8(data)) throw new Error('invalid text');
      messages.push({ data, binary });
      partial = undefined;
    }
  }
  return { messages, partial, size };
}

class HostStream {
  opened = false;
  closed = false;
  queue = [];
  queuedBytes = 0;
  paused = false;
  nextId = 1;

  constructor(ws, stats, release) {
    this.ws = ws;
    this.stats = stats;
    this.release = release;
    ws.on('message', (bytes, binary) => this.enqueue(bytes, binary));
    ws.on('error', () => this.close());
    ws.once('close', code => this.close(code === 1000));
  }

  async open() {
    await new Promise((resolve, reject) => {
      this.rejectWrite = reject;
      this.ws.once('open', resolve);
    });
    this.rejectWrite = undefined;
    this.opened = true;
  }

  close(drain = false) {
    if (!this.release) return;
    this.closed = true;
    this.partial = undefined;
    this.rejectWrite?.(new Error('socket closed'));
    this.wake?.();
    // Deliver a final buffered reply on clean EOF, but never retain a slot
    // indefinitely if the reader has gone away. Revocation bypasses draining.
    if (drain && this.opened && this.queue.length) {
      this.expiry = setTimeout(() => this.close(), MAX_WAIT).unref();
      return;
    }
    clearTimeout(this.expiry);
    this.queue.length = this.queuedBytes = 0;
    this.release();
    this.release = undefined;
    this.ws.terminate();
  }

  async send({ messages, partial, size }) {
    this.partial = partial;
    this.stats.sendCalls++;
    try {
      for (const { data, binary } of messages) {
        await new Promise((resolve, reject) => {
          this.rejectWrite = reject;
          this.ws.send(data, { binary }, error => error ? reject(error) : resolve());
        });
        if (this.closed) throw new Error('socket closed');
        this.stats.largestInboundMessage = Math.max(this.stats.largestInboundMessage, data.length);
      }
      this.stats.sentBytes += size;
      return { accepted: true };
    } catch (error) {
      this.close();
      throw error;
    } finally {
      this.rejectWrite = undefined;
    }
  }

  enqueue(bytes, binary) {
    if (this.closed) return;
    if (bytes.length > MAX_MESSAGE || this.queuedBytes + bytes.length > HIGH_WATER + MAX_MESSAGE
      || this.queue.length >= HIGH_COUNT * 2) return this.close();
    this.stats.largestOutboundMessage = Math.max(this.stats.largestOutboundMessage, bytes.length);
    this.queue.push({ bytes, binary, m: String(this.nextId++), i: 0 });
    this.queuedBytes += bytes.length;
    if (!this.paused && (this.queuedBytes >= HIGH_WATER || this.queue.length >= HIGH_COUNT)) {
      this.paused = true;
      this.stats.paused++;
      this.ws.pause();
    }
    this.wake?.();
  }

  async read(waitMs = 0) {
    if (!Number.isInteger(waitMs) || waitMs < 0 || waitMs > MAX_WAIT) throw new Error('invalid wait');
    this.stats.readCalls++;
    if (!this.closed && !this.queue.length && waitMs) {
      await new Promise(resolve => {
        const timer = setTimeout(resolve, waitMs);
        this.wake = () => { clearTimeout(timer); resolve(); };
      });
      this.wake = undefined;
    }
    const items = [];
    let size = 0;
    while (this.queue.length && items.length < MAX_BATCH) {
      const item = this.queue[0];
      const { m, i, bytes, binary } = item;
      const chunk = bytes.subarray(i * CHUNK, (i + 1) * CHUNK);
      if (size + chunk.length > CHUNK) break;
      const n = count(bytes.length);
      items.push({ m, i, n, total: bytes.length, binary, d: chunk.toString('base64') });
      size += chunk.length;
      if (++item.i === n) this.queue.shift();
    }
    this.stats.receivedBytes += size;
    this.queuedBytes -= size;
    if (this.closed && !this.queue.length) this.close();
    if (!this.closed && this.paused && this.queuedBytes <= HIGH_WATER / 2 && this.queue.length <= HIGH_COUNT / 2) {
      this.paused = false;
      this.stats.resume++;
      this.ws.resume();
    }
    return { items, closed: this.closed && !this.queue.length };
  }
}
