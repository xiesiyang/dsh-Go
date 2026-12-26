part of 'editor_session.dart';

const _chunk = 128 * 1024;
const _maxMessage = 4 * 1024 * 1024;
const _batchSize = 32;
const _invalid = EditorException('INVALID_EDITOR_RESPONSE');
int _count(int length) => max(1, (length + _chunk - 1) ~/ _chunk);

class _EditorStream {
  _EditorStream(this.editor, this.socket);
  final EditorSession editor;
  final WebSocket socket;
  final id = uuidV7();
  final _queue = Queue<({Uint8List bytes, bool binary})>();
  late final StreamSubscription<Object?> _input;
  bool _closed = false, _opened = false, _sending = false;
  int _queued = 0, _nextOut = 1, _nextIn = 1;
  BytesBuilder? _assembly;
  int _expected = 0;
  bool _binary = false;

  Future<JsonMap> _call(String op, [JsonMap fields = const {}]) async {
    try {
      final result = await editor._session.rpc.call(_method, {
        'op': op,
        'instanceId': editor._instanceId,
        'streamId': id,
        ...fields,
      }, timeout: _timeout);
      if (result is! JsonMap) throw _invalid;
      return result;
    } on RemoteRpcException catch (error) {
      if (!_closed && error.code == 'EDITOR_REFUSED') editor._abort(refused: true);
      rethrow;
    }
  }

  Future<void> run(String path) async {
    _input = socket.listen(_enqueue, onDone: close, onError: (Object _) => close());
    try {
      final result = await _call('open', {'path': path});
      if (_closed) return;
      if (result['open'] != true) throw _invalid;
      editor._opened++;
      _opened = true;
      unawaited(_drain());
      while (!_closed) {
        editor._read++;
        final read = await _call('read', {'waitMs': 5000});
        if (_closed) return;
        final items = read['items'];
        if (items is! List || items.length > _batchSize || read['closed'] is! bool) throw _invalid;
        var remaining = _chunk;
        final messages = <Object>[];
        for (final item in items) {
          if (item is! JsonMap) throw _invalid;
          remaining -= _consume(item, remaining, messages);
        }
        // addStream observes socket write pressure; do not fetch another batch
        // until the local consumer can make progress.
        if (messages.isNotEmpty) await socket.addStream(Stream.fromIterable(messages));
        if (read['closed'] == true) {
          await close(notify: false);
          break;
        }
      }
    } on Object {
      // A malformed batch, transport failure or failed local sink ends the
      // stream. In particular, never retry an ambiguous write.
      if (!_closed) editor._rejected++;
    } finally {
      await close();
    }
  }

  // The Host numbers whole messages from 1 and serializes each one's slices.
  // Accept a single ordered assembly, not arbitrary in-flight message IDs.
  int _consume(JsonMap item, int remaining, List<Object> messages) {
    final total = item['total'], binary = item['binary'], data = item['d'];
    if (total is! int ||
        total < 0 ||
        total > _maxMessage ||
        binary is! bool ||
        data is! String ||
        item['m'] != '$_nextIn' ||
        item['n'] is! int ||
        item['n'] != _count(total)) {
      throw _invalid;
    }
    final assembly = _assembly ??= BytesBuilder(copy: false);
    if (assembly.isEmpty) {
      _expected = total;
      _binary = binary;
    }
    final size = min(_chunk, total - assembly.length);
    if (total != _expected ||
        binary != _binary ||
        item['i'] is! int ||
        item['i'] != assembly.length ~/ _chunk ||
        size > remaining ||
        !isCanonicalStandardBase64(data, size)) {
      throw _invalid;
    }
    assembly.add(base64Decode(data));
    editor._receivedBytes += size;
    if (assembly.length == total) {
      final bytes = assembly.takeBytes();
      messages.add(binary ? bytes : utf8.decode(bytes));
      editor._largestOut = max(total, editor._largestOut);
      _assembly = null;
      _nextIn++;
    }
    return size;
  }

  void _enqueue(Object? data) {
    if (_closed) return;
    final bytes = data is String ? utf8.encode(data) : data as Uint8List;
    if (bytes.length > _maxMessage) {
      unawaited(close());
      return;
    }
    _queue.add((bytes: bytes, binary: data is! String));
    editor._largestIn = max(bytes.length, editor._largestIn);
    _queued += bytes.length;
    // Also bound the queue by count: text and empty frames may be tiny.
    if (_queued >= 1024 * 1024 || _queue.length >= 128) {
      _input.pause();
      editor._paused++;
    }
    if (_opened) unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_sending) return;
    _sending = true;
    try {
      while (!_closed && _queue.isNotEmpty) {
        var batch = <JsonMap>[];
        var size = 0;
        while (_queue.isNotEmpty && batch.length < _batchSize) {
          final length = _queue.first.bytes.length;
          if (batch.isNotEmpty && size + length > _chunk) break;
          final message = _queue.removeFirst();
          final n = _count(length), mid = '${_nextOut++}';
          for (var i = 0; i < n; i++) {
            final piece = Uint8List.sublistView(message.bytes, i * _chunk, min((i + 1) * _chunk, length));
            batch.add({'m': mid, 'n': n, 'i': i, 'total': length, 'binary': message.binary, 'd': base64Encode(piece)});
            size += piece.length;
            if (i + 1 < n) {
              await _send(batch, size);
              if (_closed) return;
              batch = <JsonMap>[];
              size = 0;
            }
          }
        }
        await _send(batch, size);
      }
    } on Object {
      await close();
    } finally {
      _sending = false;
    }
  }

  Future<void> _send(List<JsonMap> batch, int size) async {
    editor._sent++;
    final ack = await _call('send', {'fragments': batch});
    if (_closed) return;
    if (ack['accepted'] != true) throw _invalid;
    editor._sentBytes += size;
    _queued -= size;
    if (_input.isPaused && _queued <= 512 * 1024 && _queue.length <= 64) _input.resume();
  }

  Future<void> close({bool notify = true}) async {
    if (_closed) return;
    _closed = true;
    editor._streams.remove(this);
    _queue.clear();
    _assembly = null;
    if (notify && !editor.isClosed) _call('close').ignore();
    if (_input.isPaused) _input.resume();
    try {
      await socket.close(WebSocketStatus.normalClosure).timeout(const Duration(seconds: 2));
    } on Object {
      await _input.cancel();
    }
  }
}
