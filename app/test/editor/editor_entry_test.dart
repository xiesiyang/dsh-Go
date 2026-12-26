import 'dart:async';

import 'package:dsh_app/desktop/editor/editor_controller.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/editor/editor_entry.dart';
import 'package:dsh_client/dsh_client.dart' show AgentLiveSession;
import 'package:dsh_remote/dsh_remote.dart' show EditorException, RemoteHostSession;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../remote_web/support.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.relay('host');

  @override
  void select(HostRef host) => state = host;
}

AgentChatView _live(String key) => AgentChatView(
  backendId: 'codex',
  session: AgentLiveSession(
    key: key,
    backendId: 'codex',
    sessionId: 'not-the-key',
    cwd: '/private/worktree',
    title: 'private',
    status: 'idle',
  ),
);

class _Chat extends AgentChatController {
  @override
  AgentChatView build() => _live('codex/one');

  void show(AgentChatView view) => state = view;
}

class _Editor extends Fake implements EditorController {
  final opened = <(RemoteHostSession, String)>[];
  List<String>? labels;
  Completer<void>? pending;
  Object? error;

  @override
  Future<void> open(
    RemoteHostSession session, {
    required String sessionKey,
    required String title,
    required String confirmClose,
    required String disconnected,
  }) async {
    opened.add((session, sessionKey));
    labels = [title, confirmClose, disconnected];
    await pending?.future;
    if (error case final failure?) throw failure;
  }
}

RemoteHostSession _session({String transport = 'relay', bool supported = true}) => RemoteHostSession(
  rpc: WebRpc(),
  hasDsh: false,
  capabilities: [if (supported) 'dshgo.editor.v1'],
  transport: transport,
);

void main() {
  final row = find.byKey(const ValueKey('agent-overview-editor'));
  late WebCarrier carrier;
  late _Editor editor;
  late _Host host;
  late _Chat chat;

  Future<void> pump(WidgetTester tester, {String os = 'windows'}) async {
    carrier = WebCarrier(_session());
    addTearDown(carrier.close);
    editor = _Editor();
    host = _Host();
    chat = _Chat();
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: EditorEntry()),
        overrides: [
          operatingSystemProvider.overrideWithValue(os),
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWithValue(AsyncData(webConnection(carrier))),
          agentChatProvider.overrideWith(() => chat),
          editorControllerProvider.overrideWithValue(editor),
        ],
      ),
    );
    await tester.pumpAndSettle();
  }

  void disabled(WidgetTester tester, String hint) {
    expect(tester.widget<ListPageRow>(row).onTap, isNull);
    expect(find.text(hint), findsOneWidget);
  }

  testWidgets('no editor entry outside Windows', (tester) async {
    await pump(tester, os: 'android');
    expect(row, findsNothing);
    expect(carrier.sessionEvents.hasListener, isFalse);
  });

  testWidgets('only Codex conversations, and only live ones can open', (tester) async {
    await pump(tester);
    chat.show(AgentChatView(backendId: 'claude', session: _live('codex/one').session));
    await tester.pump();
    expect(row, findsNothing);
    chat.show(AgentChatView(backendId: 'codex'));
    await tester.pump();
    expect(row, findsNothing);
    chat.show(AgentChatView(backendId: 'codex', saved: (sessionId: 'one', cwd: '/private', title: 'saved')));
    await tester.pump();
    disabled(tester, appL10n.codeEditorInactive);
  });

  testWidgets('reuses the live Relay and exact session key; suppresses duplicate opens', (tester) async {
    await pump(tester);
    final session = carrier.session!;
    editor.pending = Completer<void>();
    await tester.tap(row);
    await tester.tap(row);
    await tester.pump();
    disabled(tester, appL10n.codeEditorOpening);
    expect(editor.opened, [(session, 'codex/one')]);
    expect(editor.labels, [appL10n.codeEditorTitle, appL10n.codeEditorConfirmClose, appL10n.codeEditorDisconnected]);
    editor.pending!.complete();
    await tester.pumpAndSettle();
    chat.show(_live('codex/two'));
    await tester.pump();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(editor.opened.last, (session, 'codex/two'));
    expect((session.rpc as WebRpc).calls, isEmpty);
  });

  testWidgets('rejects stale taps after host or connection changes', (tester) async {
    await pump(tester);
    final stale = tester.widget<ListPageRow>(row).onTap!;
    host.select(const HostRef.relay('another'));
    stale();
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorOffline);
    host.select(const HostRef.ssh('host'));
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorRelay);
    host.select(const HostRef.relay('host'));
    await tester.pumpAndSettle();
    carrier.replace(_session());
    stale();
    expect(editor.opened, isEmpty);
    await tester.pumpAndSettle();
    await tester.tap(row);
    expect(editor.opened.single.$1, same(carrier.session));
  });

  testWidgets('tracks transport, capabilities, RPC closure and link state', (tester) async {
    await pump(tester);
    carrier.replace(_session(transport: 'lan'));
    await tester.pumpAndSettle();
    expect(tester.widget<ListPageRow>(row).onTap, isNotNull);
    carrier.replace(_session(transport: 'p2p'));
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorRelay);
    carrier.replace(_session(supported: false));
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorUnsupported);
    await carrier.session!.close();
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorOffline);
    carrier.replace(_session());
    await tester.pumpAndSettle();
    expect(tester.widget<ListPageRow>(row).onTap, isNotNull);
    carrier.disconnect();
    await tester.pumpAndSettle();
    disabled(tester, appL10n.codeEditorOffline);
  });

  testWidgets('shows localized failures without exposing exception text', (tester) async {
    await pump(tester);
    for (final (failure, message) in [
      (const EditorException('EDITOR_REFUSED'), appL10n.codeEditorRefused),
      (const EditorException('EDITOR_VERSION_MISMATCH'), appL10n.codeEditorVersion),
      (const EditorException('EDITOR_LOCAL_VERSION_MISMATCH'), appL10n.codeEditorLocalVersion),
      (const EditorException('EDITOR_NOT_INSTALLED'), appL10n.codeEditorMissing),
      (const EditorException('EDITOR_RUNTIME_MISSING'), appL10n.codeEditorRuntime),
      (const EditorException('EDITOR_WINDOW_FAILED'), appL10n.codeEditorWindow),
      (StateError('private-error'), appL10n.codeEditorFailed),
    ]) {
      editor.error = failure;
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(find.textContaining('private-error'), findsNothing);
      ScaffoldMessenger.of(tester.element(row)).removeCurrentSnackBar();
      await tester.pumpAndSettle();
    }
  });
}
