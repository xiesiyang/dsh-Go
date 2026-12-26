import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../carrier/tunnel_carrier.dart' show RemoteHostSession;
import '../channel/rpc_client.dart' show RemoteEvent, RemoteRpcException;
import '../util/bytes.dart';

part 'editor_stream.dart';

const _method = 'dshgo.editor.call';
const _timeout = Duration(seconds: 40);
const _maxStreams = 8;
final _uuid = RegExp(r'^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$');

// Dart 3.11 can still compile the package, but must not buffer unbounded
// WebSocket messages before the editor can check their size.
typedef _LimitedUpgrade =
    Future<WebSocket> Function(HttpRequest, {required CompressionOptions compression, required int maxPayloadLength});
final Function _upgradeSocket = WebSocketTransformer.upgrade;

/// Payload-free errors. Never include the browser URL or Host's response.
class EditorException implements Exception {
  const EditorException(this.code);
  final String code;

  @override
  String toString() => 'EditorException($code)';
}

/// One editor lease on an already authenticated Relay or LAN connection. A replacement Host
/// connection requires a new lease; no socket or pending write is replayed.
class EditorSession {
  EditorSession._(this._session, this._instanceId, this.folder, this._token, this._origin, this._path, this._server)
    : authority = '127.0.0.1:${_server.port}';

  final RemoteHostSession _session;
  final String _instanceId, _origin, _path;
  final HttpServer _server;
  late final StreamSubscription<RemoteEvent> _events;
  final String authority, folder;
  String _token;

  /// Give each WebView its own data directory. This random name is not a
  /// credential and never contains an account, Host ID, lease or token.
  final String profileId = 'editor-${uuidV7()}';

  /// Only for the local workbench's REH handshake. Do not log or persist it.
  String get connectionToken => _token;

  final _clock = Stopwatch()..start();
  final _tickets = <String, int>{};
  final _streams = <_EditorStream>{};
  final _upgrades = <Future<void>>{};
  int _windowStart = 0, _issued = 0;
  int _opened = 0, _rejected = 0, _read = 0, _sent = 0, _paused = 0;
  int _sentBytes = 0, _receivedBytes = 0, _largestIn = 0, _largestOut = 0;
  Completer<void>? _closing;
  final _closed = Completer<void>();
  /// Access is fenced, even if releasing the Host process is still pending.
  Future<void> get closed => _closed.future;
  bool get isClosed => _closing != null || _session.isClosed;

  static Future<EditorSession> open(
    RemoteHostSession session, {
    required String sessionKey,
    required String origin,
    required String commit,
  }) async {
    if (session.isClosed) throw const EditorException('CONNECTION_NOT_FOUND');
    if ((session.transport != 'relay' && session.transport != 'lan') ||
        !session.capabilities.contains('dshgo.editor.v1') ||
        _upgradeSocket is! _LimitedUpgrade) {
      throw const EditorException('FEATURE_NOT_SUPPORTED');
    }
    final uri = Uri.tryParse(origin);
    if (uri == null ||
        uri.scheme != 'http' ||
        !const {'127.0.0.1', '::1'}.contains(uri.host) ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.origin != origin ||
        sessionKey.trim().isEmpty ||
        !RegExp(r'^[0-9a-f]{40}$').hasMatch(commit)) {
      throw const EditorException('INVALID_EDITOR_REQUEST');
    }
    // RPC events may arrive synchronously before the start continuation or
    // while the loopback port is binding. Do not publish a revoked lease.
    final revoked = <String>{};
    EditorSession? active;
    final events = session.rpc.events.listen((event) {
      final data = event.data;
      if (event.event != 'dshgo.editor.closed' || data is! JsonMap) return;
      final key = data['instanceId'];
      if (key is! String || !_uuid.hasMatch(key)) return;
      final lease = active;
      if (lease == null) {
        revoked.add(key);
      } else if (key == lease._instanceId) {
        lease._shutdown(notify: false).ignore();
      }
    });
    String? id;
    HttpServer? server;
    try {
      final result = await session.rpc.call(_method, {
        'op': 'start',
        'sessionKey': sessionKey,
        'commit': commit,
      }, timeout: _timeout);
      const invalid = EditorException('INVALID_EDITOR_RESPONSE');
      if (result is! JsonMap) throw invalid;
      final key = result['instanceId'];
      if (key is! String || !_uuid.hasMatch(key)) throw invalid;
      id = key;
      final folder = result['folder'], token = result['connectionToken'];
      if (result['commit'] != commit ||
          folder is! String ||
          !folder.startsWith('/') ||
          folder.contains('\x00') ||
          token is! String ||
          token.length != 43 ||
          !isCanonicalBase64Url(token)) {
        throw invalid;
      }
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (session.isClosed) throw const EditorException('CONNECTION_NOT_FOUND');
      if (revoked.contains(id)) throw const EditorException('EDITOR_CLOSED');
      revoked.clear();
      final editor = EditorSession._(session, id, folder, token, origin, '/oss-$commit', server);
      active = editor;
      editor._events = events;
      server.listen(editor._accept, onError: (Object _) => editor._abort());
      _watchDisconnect(session, WeakReference(editor));
      return editor;
    } on Object {
      await events.cancel();
      await server?.close(force: true);
      if (id != null && !revoked.contains(id)) await _stop(session, id).catchError((Object _) {});
      rethrow;
    }
  }

  // A long-lived chat must not retain each previously closed editor.
  static void _watchDisconnect(RemoteHostSession session, WeakReference<EditorSession> editor) {
    unawaited(session.rpc.done.then((_) => editor.target?._abort()));
  }

  /// Mint immediately before each WS upgrade. Append as `dshTicket` once.
  /// Tickets expire after 15s, with at most 8 outstanding and 32 issued/15s.
  String issueTicket() {
    if (isClosed) throw const EditorException('EDITOR_CLOSED');
    final now = _clock.elapsedMilliseconds;
    _tickets.removeWhere((_, expiry) => expiry <= now);
    if (now - _windowStart >= 15000) {
      _windowStart = now;
      _issued = 0;
    }
    if (_tickets.length >= _maxStreams || _issued >= 32) throw const EditorException('RATE_LIMITED');
    final ticket = toBase64Url(randomBytes(32));
    _tickets[ticket] = now + 15000;
    _issued++;
    return ticket;
  }

  String? _redeem(HttpRequest request) {
    final uri = request.uri;
    if (isClosed ||
        request.headers.value(HttpHeaders.hostHeader) != authority ||
        request.headers.value('origin') != _origin ||
        !WebSocketTransformer.isUpgradeRequest(request) ||
        uri.hasAuthority ||
        uri.hasFragment ||
        uri.path != _path ||
        uri.query.length > 512) {
      return null;
    }

    // Keep the browser query byte-for-byte; never pass through arbitrary REH
    // options, repeated/escaped keys or any local credentials.
    final fields = uri.query.split('&');
    if (fields.length != 4) return null;
    final seen = <String>{};
    String? ticket;
    for (final field in fields) {
      final pair = field.split('=');
      if (pair.length != 2 || !seen.add(pair.first)) return null;
      final value = pair.last;
      switch (pair.first) {
        case 'reconnectionToken':
          if (!_uuid.hasMatch(value)) return null;
        case 'reconnection':
          if (value != 'false' && value != 'true') return null;
        case 'skipWebSocketFrames':
          if (value != 'false') return null;
        case 'dshTicket':
          ticket = value;
        default:
          return null;
      }
    }
    final expiry = _tickets.remove(ticket);
    if (expiry == null || expiry <= _clock.elapsedMilliseconds) return null;
    fields.remove('dshTicket=$ticket');
    return '$_path?${fields.join('&')}';
  }

  Future<void> _accept(HttpRequest request) async {
    try {
      final path = _redeem(request);
      if (path == null || _streams.length + _upgrades.length >= _maxStreams) {
        _rejected++;
        request.response.statusCode = path == null ? HttpStatus.forbidden : HttpStatus.tooManyRequests;
        request.response.persistentConnection = false;
        await request.response.close();
        return;
      }
      final upgrade = _upgrade(request, path);
      _upgrades.add(upgrade);
      try {
        await upgrade;
      } finally {
        _upgrades.remove(upgrade);
      }
    } on Object {
      // Malformed/duplicate headers or a client disappearing during upgrade.
      try {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
      } on Object {
        /* detached */
      }
    }
  }

  Future<void> _upgrade(HttpRequest request, String path) async {
    final socket = await (_upgradeSocket as _LimitedUpgrade)(
      request,
      compression: CompressionOptions.compressionOff,
      maxPayloadLength: _maxMessage,
    );
    if (isClosed) {
      socket.close().ignore();
      return;
    }
    final stream = _EditorStream(this, socket);
    _streams.add(stream);
    unawaited(stream.run(path));
  }

  Map<String, int> stats() => {
    'open': _opened,
    'streams': _streams.length,
    'readCalls': _read,
    'sendCalls': _sent,
    'sentBytes': _sentBytes,
    'receivedBytes': _receivedBytes,
    'largestInbound': _largestIn,
    'largestOutbound': _largestOut,
    'paused': _paused,
    'rejected': _rejected,
  };

  void _abort({bool refused = false}) => _shutdown(notify: true, refused: refused).ignore();

  /// Revokes local access immediately. Never closes the parent chat session.
  Future<void> close() => _shutdown(notify: true);

  Future<void> _shutdown({required bool notify, bool refused = false}) {
    if (_closing != null) return _closing!.future;
    final closing = _closing = Completer<void>();
    _closed.complete();
    closing.complete(_dispose(notify, refused));
    return closing.future;
  }

  Future<void> _dispose(bool notify, bool refused) async {
    _tickets.clear();
    _token = '';
    _clock.stop();
    await Future.wait<void>([
      _server.close(force: true),
      _events.cancel(),
      if (notify) _release(refused),
      for (final upgrade in _upgrades) upgrade.catchError((Object _) {}),
      for (final stream in _streams.toList()) stream.close(notify: false),
    ]);
  }

  Future<void> _release(bool refused) async {
    try {
      await _stop(_session, _instanceId);
    } on RemoteRpcException catch (error) {
      // A refused read can beat the asynchronous revocation event. A Host
      // that already revoked this peer no longer accepts even stop.
      if (!error.isTransportClosed && !(refused && error.code == 'EDITOR_REFUSED')) rethrow;
    }
  }

  static Future<void> _stop(RemoteHostSession session, String id) async {
    if (session.isClosed) return;
    final result = await session.rpc.call(_method, {
      'op': 'stop',
      'instanceId': id,
    }, timeout: const Duration(seconds: 5));
    if (result is! JsonMap || result['closed'] != true) throw const EditorException('INVALID_EDITOR_RESPONSE');
  }
}
