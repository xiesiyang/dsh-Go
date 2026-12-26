import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

const _origin = 'http://127.0.0.1:4881';
const _id = 'cb2f7484-f704-4421-a725-378001871f11';
const _query = 'reconnectionToken=ccb72bc3-7151-4aaf-ad7f-32785b068577&reconnection=false&skipWebSocketFrames=false';
const _chunk = 128 * 1024;
final _commit = 'a' * 40;
final _token = 'A' * 43;
typedef _Map = Map<String, Object?>;

class _Rpc implements RemoteRpcClient {
  final calls = <_Map>[];
  final reply = <String, Object?>{
    'instanceId': _id,
    'connectionToken': _token,
    'commit': _commit,
    'folder': '/work/tree',
  };
  final reads = <String, Completer<_Map>>{};
  final _done = Completer<SecureChannelClosed>();
  final feed = StreamController<RemoteEvent>.broadcast(sync: true);
  void Function()? onStart;
  bool revoked = false;
  @override
  Stream<RemoteEvent> get events => feed.stream;
  Future<_Map> Function(_Map)? send;
  Completer<_Map>? opening;

  @override
  Future<SecureChannelClosed> get done => _done.future;
  @override
  bool get isClosed => _done.isCompleted;
  @override
  Future<void> close() async {
    _done.complete(const SecureChannelClosed('TRANSPORT_CLOSED', 'test'));
    finishReads();
  }

  void finishReads() {
    for (final pending in reads.values) {
      if (!pending.isCompleted) pending.complete({'items': [], 'closed': true});
    }
  }

  Iterable<_Map> ops(String op) => calls.where((p) => p['op'] == op);

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    expect(method, 'dshgo.editor.call');
    final p = params as _Map;
    calls.add(p);
    if (p['op'] == 'start') {
      onStart?.call();
      return reply;
    }
    expect(p['instanceId'], _id);
    switch (p['op']) {
      case 'open':
        return opening?.future ?? {'open': true};
      case 'send':
        return send?.call(p) ?? {'accepted': true};
      case 'read':
        final id = p['streamId'] as String;
        expect(reads[id]?.isCompleted, isNot(false));
        return (reads[id] = Completer<_Map>()).future;
      case 'close':
        final read = reads[p['streamId']];
        if (read != null && !read.isCompleted) read.complete({'items': [], 'closed': true});
        return {'closed': true};
      case 'stop':
        finishReads();
        if (revoked) throw const RemoteRpcException('EDITOR_REFUSED', 'already revoked');
        return {'closed': true};
      default:
        fail('unexpected op');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _until(bool Function() test) async {
  final deadline = Stopwatch()..start();
  while (!test()) {
    if (deadline.elapsed.inSeconds >= 3) fail('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<WebSocket> _connect(
  EditorSession editor,
  String ticket, {
  String origin = _origin,
  String query = _query,
  String? path,
}) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    return await WebSocket.connect(
      'ws://${editor.authority}${path ?? '/oss-$_commit'}?$query&dshTicket=$ticket',
      headers: {'Origin': origin},
      customClient: client,
    );
  } finally {
    client.close();
  }
}

Matcher _error(String code) => isA<EditorException>().having((e) => e.code, 'code', code);

void main() {
  late _Rpc rpc;
  late RemoteHostSession session;
  setUp(() {
    rpc = _Rpc();
    session = RemoteHostSession(rpc: rpc, capabilities: ['dshgo.editor.v1']);
  });

  Future<EditorSession> open({String origin = _origin, RemoteHostSession? host}) async {
    final editor = await EditorSession.open(host ?? session, sessionKey: 's', origin: origin, commit: _commit);
    addTearDown(editor.close);
    return editor;
  }

  test('accepts LAN and rejects unsupported, closed and unsafe sessions', () async {
    final lan = await open(host: RemoteHostSession(rpc: rpc, capabilities: session.capabilities, transport: 'lan'));
    await lan.close();
    rpc.calls.clear();
    await expectLater(
      open(host: RemoteHostSession(rpc: rpc, capabilities: [])),
      throwsA(_error('FEATURE_NOT_SUPPORTED')),
    );
    for (final origin in [
      'https://127.0.0.1:3000',
      'http://example.org',
      '$_origin/',
      '$_origin?x',
      'http://user@127.0.0.1:4881',
    ]) {
      await expectLater(open(origin: origin), throwsA(_error('INVALID_EDITOR_REQUEST')));
    }
    await session.close();
    await expectLater(open(), throwsA(_error('CONNECTION_NOT_FOUND')));
    expect(rpc.calls, isEmpty);
  });

  test('mismatched REH build retires its lease, not the parent session', () async {
    rpc.reply['commit'] = 'b' * 40;
    await expectLater(open(), throwsA(_error('INVALID_EDITOR_RESPONSE')));
    expect(rpc.ops('stop').single, {'op': 'stop', 'instanceId': _id});
    expect(session.isClosed, isFalse);
  });

  test('revocation arriving before start returns is not lost', () async {
    rpc.onStart = () => rpc.feed.add(const RemoteEvent('dshgo.editor.closed', {'instanceId': _id}));
    await expectLater(open(), throwsA(_error('EDITOR_CLOSED')));
    expect(rpc.ops('stop'), isEmpty);
    expect(rpc.feed.hasListener, isFalse);
  });

  test('a targeted event closes even an idle lease, not another instance or the chat', () async {
    final other = await open();
    const second = '4a6aa70b-2bd2-4cc7-bb4f-2cf136d6ba4e';
    rpc.reply['instanceId'] = second;
    final editor = await open();
    final ticket = editor.issueTicket();
    rpc.feed.add(const RemoteEvent('dshgo.editor.closed', {'instanceId': second}));
    expect(editor.isClosed, isTrue);
    expect(editor.connectionToken, isEmpty);
    expect(editor.issueTicket, throwsA(_error('EDITOR_CLOSED')));
    await editor.close();
    await expectLater(_connect(editor, ticket), throwsA(isA<SocketException>()));
    expect(other.isClosed, isFalse);
    expect(other.issueTicket(), isNotEmpty);
    expect(session.isClosed, isFalse);
    expect(rpc.ops('stop'), isEmpty);
    await other.close();
    expect(rpc.ops('stop').single['instanceId'], _id);
    expect(rpc.feed.hasListener, isFalse);
  });

  test('exact Origin, Host, path and browser handshake; never forwards local credentials', () async {
    final editor = await open();
    expect(rpc.calls.single, {'op': 'start', 'sessionKey': 's', 'commit': _commit});
    expect(editor.authority, startsWith('127.0.0.1:'));
    expect(editor.folder, '/work/tree');
    expect(editor.connectionToken, _token);
    final ticket = editor.issueTicket();
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final request = await client.getUrl(Uri.parse('http://${editor.authority}/oss-$_commit?$_query&dshTicket=$ticket'));
    request.headers
      ..set('Host', 'wrong.example')
      ..set('Origin', _origin)
      ..set('Connection', 'Upgrade')
      ..set('Upgrade', 'websocket')
      ..set('Sec-WebSocket-Version', '13')
      ..set('Sec-WebSocket-Key', base64Encode(Uint8List(16)));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.forbidden);
    await response.drain<void>();
    client.close();
    await expectLater(_connect(editor, ticket, origin: 'http://127.0.0.1:4882'), throwsA(isA<WebSocketException>()));
    await expectLater(_connect(editor, ticket, path: '/oss-${'b' * 40}'), throwsA(isA<WebSocketException>()));
    for (final query in [
      '$_query&dshTicket=x',
      '$_query&other=x',
      _query.replaceFirst('Frames=false', 'Frames=true'),
    ]) {
      await expectLater(_connect(editor, ticket, query: query), throwsA(isA<WebSocketException>()));
    }
    expect(rpc.ops('open'), isEmpty);
    final ws = await _connect(editor, ticket);
    await _until(() => rpc.reads.isNotEmpty);
    await expectLater(_connect(editor, ticket), throwsA(isA<WebSocketException>()));
    expect(rpc.ops('open').single['path'], '/oss-$_commit?$_query');
    for (final secret in [_token, ticket]) {
      expect('${editor.stats()} ${rpc.calls} $editor ${editor.profileId}', isNot(contains(secret)));
    }
    await ws.close();
    await _until(() => rpc.ops('close').length == 1);
  });

  test('profiles and tickets are per lease, eight streams maximum even during simultaneous upgrades', () async {
    final editor = await open();
    final other = await open(
      host: RemoteHostSession(rpc: _Rpc(), capabilities: session.capabilities),
    );
    expect(editor.profileId, isNot(other.profileId));
    final tickets = List.generate(8, (_) => editor.issueTicket());
    expect(editor.issueTicket, throwsA(_error('RATE_LIMITED')));
    await expectLater(_connect(other, tickets.first), throwsA(isA<WebSocketException>()));
    final websockets = await Future.wait(tickets.map((t) => _connect(editor, t)));
    await _until(() => rpc.reads.length == 8);
    await expectLater(_connect(editor, editor.issueTicket()), throwsA(isA<WebSocketException>()));
    final drained = Future.wait(websockets.map((w) => w.drain<void>()));
    await editor.close();
    await drained;
    expect(editor.stats()['streams'], 0);
    expect(rpc.ops('open').length, 8);
    expect(rpc.ops('stop').length, 1);
  });

  test('fragments both ways, pauses and resumes, limits batch size even for empty frames', () async {
    final editor = await open();
    final first = Completer<_Map>();
    rpc.send = (p) async => rpc.ops('send').length == 1 ? first.future : {'accepted': true};
    final ws = await _connect(editor, editor.issueTicket());
    final receive = StreamIterator<Object?>(ws);
    final data = Uint8List(_chunk * 8 + 1)..last = 9;
    ws.add(data);
    for (var i = 0; i < 67; i++) {
      ws.add('');
    }
    ws.add('测试');
    await _until(() => rpc.ops('send').isNotEmpty);
    expect(editor.stats()['paused'], greaterThan(0));
    first.complete({'accepted': true});
    await _until(() => editor.stats()['sentBytes'] == data.length + 6);
    final slices = <_Map>[];
    for (final call in rpc.ops('send')) {
      final batch = call['fragments'] as List<_Map>;
      expect(batch.length, inInclusiveRange(1, 32));
      expect(batch.fold<int>(0, (s, f) => s + base64Decode(f['d'] as String).length), lessThanOrEqualTo(_chunk));
      slices.addAll(batch);
    }
    expect(slices.length, 9 + 67 + 1);
    expect(slices.last['binary'], false);
    final incoming = receive.moveNext();
    for (final (index, fragment) in slices.take(9).indexed) {
      expect(fragment['i'], index);
      await _until(() => !rpc.reads.values.single.isCompleted);
      rpc.reads.values.single.complete({
        'items': [fragment],
        'closed': false,
      });
    }
    expect(await incoming, true);
    expect(receive.current, data);
    await editor.close();
    expect(await receive.moveNext(), false);
  });

  test('malformed and oversized fragments close only their local stream', () async {
    final editor = await open();
    const valid = {'m': '1', 'n': 1, 'i': 0, 'binary': true, 'total': 0, 'd': ''};
    for (final items in [
      [
        {...valid, 'i': 1},
      ],
      [
        {...valid, 'n': 33, 'total': 4194305},
      ],
      [
        {...valid, 'd': 'AA=='},
      ],
      [valid, valid],
      List.filled(33, valid),
    ]) {
      final ws = await _connect(editor, editor.issueTicket());
      await _until(() => rpc.reads.values.any((c) => !c.isCompleted));
      rpc.reads.values.last.complete({'items': items, 'closed': false});
      expect(await ws.toList(), isEmpty);
    }
    expect(editor.isClosed, isFalse);
    expect(editor.stats()['streams'], 0);
  });

  test('closing during open stops lease without waiting for an open or reusing the channel', () async {
    rpc.opening = Completer<_Map>();
    final editor = await open();
    final ws = await _connect(editor, editor.issueTicket());
    await _until(() => rpc.ops('open').isNotEmpty);
    final race = _connect(editor, editor.issueTicket()).then<void>((w) => w.drain<void>(), onError: (Object _) {});
    final closing = editor.close();
    expect(editor.isClosed, isTrue);
    expect(editor.issueTicket, throwsA(_error('EDITOR_CLOSED')));
    expect(editor.connectionToken, isEmpty);
    expect(rpc.ops('stop').length, 1);
    await Future.wait<void>([closing, editor.close(), ws.drain<void>(), race]);
    rpc.opening!.complete({'open': true});
    await Future<void>.delayed(Duration.zero);
    expect(rpc.ops('stop').length, 1);
    expect(rpc.calls.last['op'], 'stop');
    expect(rpc.ops('read'), isEmpty);
    expect(session.isClosed, isFalse);
  });

  test('targeted revocation with a pending read cancels the socket without another stop', () async {
    final editor = await open();
    final ws = await _connect(editor, editor.issueTicket());
    await _until(() => rpc.reads.isNotEmpty);
    rpc.feed.add(const RemoteEvent('dshgo.editor.closed', {'instanceId': _id}));
    await ws.drain<void>();
    await editor.close();
    expect(editor.stats()['streams'], 0);
    expect(rpc.ops('stop'), isEmpty);
    expect(rpc.ops('close'), isEmpty);
    rpc.finishReads();
  });

  for (final revoke in [false, true]) {
    test('disconnect or revocation disposes locally without replay, revoke=$revoke', () async {
      final editor = await open();
      final ws = await _connect(editor, editor.issueTicket());
      final write = Completer<_Map>();
      rpc.send = (_) => write.future;
      ws.add(Uint8List(_chunk + 1));
      await _until(() => rpc.ops('send').isNotEmpty);
      if (revoke) {
        rpc.revoked = true;
        rpc.reads.values.single.completeError(const RemoteRpcException('EDITOR_REFUSED', 'revoked'));
      } else {
        await session.close();
      }
      await ws.drain<void>();
      write.complete({'accepted': true});
      expect(editor.isClosed, isTrue);
      await editor.close();
      expect(rpc.ops('send').length, 1);
      expect(rpc.ops('stop').length, revoke ? 1 : 0);
      expect(editor.stats()['streams'], 0);
    });
  }
}
