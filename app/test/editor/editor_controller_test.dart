import 'dart:async';
import 'dart:io';

import 'package:dsh_app/desktop/editor/editor_controller.dart';
import 'package:dsh_app/desktop/editor/editor_workbench.dart';
import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../remote_web/support.dart';

class _Editor extends Fake implements EditorSession {
  _Editor(this.profileId);
  @override
  final String profileId;
  final _closed = Completer<void>();
  @override
  Future<void> get closed => _closed.future;
  @override
  bool get isClosed => _closed.isCompleted;
  void revoke() => _closed.complete();
}

class _Page extends Fake implements EditorWorkbench {
  _Page(String id) : editor = _Editor(id);
  @override
  final _Editor editor;
  @override
  String get url => 'http://127.0.0.1:4000/#test';
  bool disposed = false;
  @override
  Future<void> close() async {
    disposed = true;
    if (!editor.isClosed) editor.revoke();
  }
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('dsh/editor');
  late EditorController controller;
  late RemoteHostSession parent;
  late List<_Page> pages;
  late List<MethodCall> calls;
  String? failure;

  RemoteHostSession connection() => RemoteHostSession(rpc: WebRpc(), capabilities: ['dshgo.editor.v1']);
  Future<void> open(String key, [RemoteHostSession? session]) => controller.open(
    session ?? parent,
    sessionKey: key,
    title: 'Editor',
    confirmClose: 'Discard?',
    disconnected: 'Disconnected',
  );

  setUp(() {
    calls = [];
    pages = [];
    failure = null;
    parent = connection();
    controller = EditorController((session, {required sessionKey}) async {
      final page = _Page('editor-${pages.length}');
      pages.add(page);
      return page;
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (failure != null) throw PlatformException(code: failure!);
      if (call.method == 'closeAll') return false;
      return null;
    });
  });
  tearDown(() {
    controller.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('concurrent taps coalesce; another worktree or replacement connection gets a separate window', () async {
    await Future.wait([open('one'), open('one')]);
    await open('two');
    await open('one');
    await open('one', connection());
    expect(calls.map((c) => c.method), ['open', 'open', 'focus', 'open']);
    expect(calls.map((c) => c.arguments['profileId']), ['editor-0', 'editor-1', 'editor-0', 'editor-2']);
    expect(await controller.confirmExit(), isFalse);
    expect(pages.every((p) => !p.disposed), isTrue);
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('closed', 'editor-0')),
      (_) {},
    );
    expect(pages.first.disposed, isTrue);
    expect(parent.isClosed, isFalse);
    expect(pages.last.disposed, isFalse);
    await open('one');
    expect(pages, hasLength(4));
  });

  test('revocation preserves the browser but fences it off from future opens', () async {
    await open('one');
    pages.single.editor.revoke();
    await pumpEventQueue();
    expect(calls.last.method, 'disconnected');
    expect(pages.single.disposed, isFalse);
    await open('one');
    expect(pages, hasLength(2));
    failure = 'channel_unavailable';
    expect(await controller.confirmExit(), isFalse);
  });

  test('runtime failure releases the lease and a manual retry opens a new one', () async {
    failure = 'EDITOR_RUNTIME_MISSING';
    await expectLater(open('one'), throwsA(isA<EditorException>().having((e) => e.code, 'code', failure)));
    expect(pages.single.disposed, isTrue);
    expect(await controller.confirmExit(), isTrue);
    failure = null;
    await open('one');
    expect(calls.map((c) => c.method), ['open', 'open']);
  });

  test('missing local installation is rejected before acquiring a Host lease', () async {
    await expectLater(
      EditorWorkbench.start(parent, sessionKey: 'one', dataRoot: Directory('absent-editor-data')),
      throwsA(isA<EditorException>().having((e) => e.code, 'code', 'EDITOR_NOT_INSTALLED')),
    );
    expect((parent.rpc as WebRpc).calls, isEmpty);
  });

  test('mismatched local workbench is rejected before acquiring a Host lease', () async {
    final root = await Directory.systemTemp.createTemp('dsh-editor-assets-');
    addTearDown(() => root.delete(recursive: true));
    for (final path in const [
      'editor/index.html',
      'editor/boot.js',
      'editor/guard/package.json',
      'editor/guard/extension.js',
      'vscode-web/out/vs/workbench/services/extensions/worker/webWorkerExtensionHostIframe.html',
      'vscode-web/out/nls.messages.js',
      'vscode-web/out/vs/workbench/workbench.web.main.internal.css',
      'vscode-web/out/vs/editor/common/services/editorWebWorkerMain.js',
      'vscode-web/out/vs/workbench/api/worker/extensionHostWorkerMain.js',
      'vscode-web/out/vs/workbench/workbench.web.main.internal.js',
    ]) {
      final file = File('${root.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString('invalid editor asset');
    }
    await expectLater(
      EditorWorkbench.start(parent, sessionKey: 'one', dataRoot: root),
      throwsA(isA<EditorException>().having((e) => e.code, 'code', 'EDITOR_LOCAL_VERSION_MISMATCH')),
    );
    expect((parent.rpc as WebRpc).calls, isEmpty);
  });
}
