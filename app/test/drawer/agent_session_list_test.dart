import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_history_sheet.dart';
import 'package:dsh_app/ui/features/feature_format.dart' show formatWhen;
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_app/ui/shell/drawer/session_tile.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SessionsCarrier extends DshCarrier {
  _SessionsCarrier(this.sessions);

  final List<Map<String, Object?>> sessions;
  final archives = <Map>[];
  bool busy = false;

  @override
  String get kind => 'remote-test';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == agentBackendsCallEndpoint) {
      final request = args['request'] as Map;
      if (request['op'] == 'archive') {
        archives.add(request);
        if (busy) return const RpcOk({'ok': false, 'error': {'code': 'session-busy', 'message': 'busy'}});
        sessions.removeWhere((row) => row['id'] == request['sessionId']);
        return const RpcOk({'ok': true, 'result': {}});
      }
      return RpcOk({'ok': true, 'result': {'sessions': sessions}});
    }
    return const RpcOk({});
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Future.error(const DshTransportException('no mux'));

  @override
  Future<void> close() async {}
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
}

class _FixedAgentChat extends AgentChatController {
  _FixedAgentChat(this._view);
  final AgentChatView _view;
  @override
  AgentChatView build() => _view;

  @override
  Future<void> newChat() async => state = AgentChatView(backendId: _view.backendId);
}

Widget _tileHost(AgentSessionRow row, {bool folder = true, Locale locale = AppLocale.zhCN}) => MaterialApp(
  theme: buildLightTheme(),
  locale: locale,
  supportedLocales: AppLocale.supported,
  localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: 300,
        child: AgentSessionTile(row: row, folder: folder, onTap: () {}),
      ),
    ),
  ),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppLocale.use(AppLocale.zhCN);
  });
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  for (final history in [false, true]) {
    testWidgets('Codex archive in ${history ? 'history' : 'drawer'} waits for the remote host', (tester) async {
      final carrier = _SessionsCarrier([
        {'id': 'old', 'title': 'Old thread', 'cwd': '/work'},
        {'id': 'keep', 'title': 'Keep this', 'cwd': '/work'},
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final host = HostRef.computer('archive-$history');
      var canArchive = false;
      final current = history ? 'keep' : 'old';
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(host)),
          agentBackendsConnectionProvider.overrideWithValue(
            HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id),
          ),
          activeAgentBackendProvider.overrideWithValue('codex'),
          selectedWorkspaceProvider.overrideWithValue(null),
          agentBackendsProvider.overrideWith(
            (ref) async => AgentBackendsSnapshot(
              backends: [
                AgentBackendInfo(id: 'codex', label: 'Codex', installed: true, acp: false, canArchive: canArchive),
              ],
              live: const [],
            ),
          ),
          agentChatProvider.overrideWith(
            () => _FixedAgentChat(
              AgentChatView(
                backendId: 'codex',
                saved: (sessionId: current, cwd: '/work', title: history ? 'Keep this' : 'Old thread'),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(agentSessionsProvider('/work'), (_, _) {});
      await container.read(agentSessionsProvider('/work').notifier).refresh();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildLightTheme(),
            locale: AppLocale.zhCN,
            supportedLocales: AppLocale.supported,
            localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
            home: Scaffold(
              body: history
                  ? AgentHistorySheet(label: 'Codex', onPick: (_) => fail('unexpected resume'))
                  : AgentSessionDrawerList(onClose: () => fail('unexpected drawer close')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final oldTile = find.ancestor(of: find.text('Old thread'), matching: find.byType(InkWell)).first;
      expect(tester.widget<InkWell>(oldTile).onLongPress, isNull);
      canArchive = true;
      container.invalidate(agentBackendsProvider);
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Old thread'));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.agentArchiveBody), findsOneWidget);
      await tester.tap(find.text(appL10n.commonCancel));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);

      carrier.busy = true;
      await tester.longPress(find.text('Old thread'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.agentArchiveBusy), findsOneWidget);
      expect(container.read(agentChatProvider).sessionId, current);
      expect(carrier.archives.single, {'op': 'archive', 'backend': 'codex', 'sessionId': 'old', 'cwd': '/work'});
      carrier.busy = false;
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(find.text('Old thread'), findsNothing);
      expect(find.text('Keep this'), findsOneWidget);
      expect(container.read(agentChatProvider).sessionId, history ? 'keep' : null);
      expect(container.read(agentSessionRowsProvider('/work')).map((row) => row.session.id), ['keep']);
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString('agent_sessions_v1.computer.${host.id}.codex')!;
      expect(cached, contains('Keep this'));
      expect(cached, isNot(contains('Old thread')));
    });
  }

  group('agentSessionTitle & agentSessionDetail', () {
    final validTime = DateTime(2025, 3, 5, 9, 15);
    final epochZero = DateTime.fromMillisecondsSinceEpoch(0);
    final beforeEpoch = DateTime.fromMillisecondsSinceEpoch(-1000);

    test('localizes default-workspace in title and folder and deduplicates matching subtitle', () {
      const bare = AgentSessionSummary(id: 's1', title: 'default-workspace', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(bare), '默认工作区');
      expect(agentSessionDetail(bare), '');

      final withTime = AgentSessionSummary(
        id: 's2',
        title: 'default-workspace',
        cwd: '/home/dev/.dsh/default-workspace/',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(withTime), '默认工作区');
      expect(agentSessionDetail(withTime), formatWhen(validTime));

      final namedInDefault = AgentSessionSummary(
        id: 's3',
        title: '排查登录问题',
        cwd: '/home/dev/.dsh/default-workspace',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(namedInDefault), '排查登录问题');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · 默认工作区');
      expect(agentSessionDetail(namedInDefault, folder: false), formatWhen(validTime));

      const emptyTitle = AgentSessionSummary(id: 's4', title: '', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(emptyTitle), appL10n.commonNewChat);
      expect(agentSessionDetail(emptyTitle), '默认工作区');

      AppLocale.use(AppLocale.en);
      expect(agentSessionTitle(bare), 'Default workspace');
      expect(agentSessionDetail(bare), '');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · Default workspace');
    });

    test('suppresses non-positive timestamps and deduplicates basename titles', () {
      final zeroDup = AgentSessionSummary(
        id: 's1',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: epochZero,
      );
      expect(agentSessionDetail(zeroDup), '');

      final timedDup = AgentSessionSummary(
        id: 's2',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: validTime,
      );
      expect(agentSessionDetail(timedDup), formatWhen(validTime));

      final negativeTime = AgentSessionSummary(
        id: 's3',
        title: '修复构建',
        cwd: '/work/my-repo',
        updatedAt: beforeEpoch,
      );
      expect(agentSessionDetail(negativeTime), 'my-repo');
      expect(agentSessionDetail(negativeTime, folder: false), '');

      final fullPath = AgentSessionSummary(
        id: 's4',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: epochZero,
      );
      expect(agentSessionDetail(fullPath, path: true), '/work/my-repo');
    });
  });

  group('AgentSessionTile', () {
    testWidgets('hides 1970 timestamp, localizes default-workspace, and compacts to single-line height', (tester) async {
      final row = (
        session: AgentSessionSummary(
          id: 's1',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(find.textContaining('1970'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });

    testWidgets('keeps time-only subtitle when default-workspace title matches folder', (tester) async {
      final validTime = DateTime(2025, 3, 5, 9, 15);
      final row = (
        session: AgentSessionSummary(
          id: 's2',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: validTime,
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.text(formatWhen(validTime)), findsOneWidget);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(AgentSessionTile.height, 0.01));
    });

    testWidgets('localizes default-workspace in English and compacts duplicate folder row', (tester) async {
      AppLocale.use(AppLocale.en);
      final row = (
        session: const AgentSessionSummary(
          id: 's3',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row, locale: AppLocale.en));
      await tester.pumpAndSettle();

      expect(find.text('Default workspace'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });
  });

  group('sorting with null and non-positive timestamps', () {
    test('AgentSessionsController and agentSessionRowsProvider sort cleanly without 1970 persistence', () async {
      final tOld = DateTime(2025, 1, 10, 8, 0).millisecondsSinceEpoch;
      final tNew = DateTime(2025, 6, 20, 12, 0).millisecondsSinceEpoch;
      final carrier = _SessionsCarrier([
        {'id': 'zero', 'title': 'default-workspace', 'cwd': '/w/default-workspace', 'updatedAt': 0},
        {'id': 'older', 'title': 'Old', 'cwd': '/w/proj', 'updatedAt': tOld},
        {'id': 'missing', 'title': 'None', 'cwd': '/w/proj'},
        {'id': 'newer', 'title': 'New', 'cwd': '/w/proj', 'updatedAt': tNew},
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final conn = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: 'sort-test-host');
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('sort-test-host'))),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
          activeAgentBackendProvider.overrideWithValue('acp:dsh'),
          agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
          agentChatProvider.overrideWith(
            () => _FixedAgentChat(
              AgentChatView(
                backendId: 'acp:dsh',
                saved: (sessionId: 'zero', cwd: '/w/default-workspace', title: 'default-workspace'),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.listen(agentSessionsProvider(null), (_, _) {});
      await container.read(agentSessionsProvider(null).notifier).refresh();

      final storedList = container.read(agentSessionsProvider(null)).sessions;
      expect(storedList.take(2).map((s) => s.id), ['newer', 'older']);
      expect(storedList.skip(2).map((s) => s.updatedAt), [null, null]);

      // Untimestamped current session sorts first; valid timestamps follow newest-first; others last.
      final rows = container.read(agentSessionRowsProvider(null));
      expect(rows.map((r) => r.session.id), ['zero', 'newer', 'older', 'missing']);
      expect(rows.first.current, isTrue);
      expect(rows.first.session.updatedAt, isNull);

      // Persisted cache must not store updatedAt: 0.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('agent_sessions_v1.computer.sort-test-host.acp:dsh');
      expect(raw, isNotNull);
      final cachedRows = ((jsonDecode(raw!) as Map)[''] as Map)['rows'] as List;
      final zeroRow = cachedRows.cast<Map>().singleWhere((r) => r['id'] == 'zero');
      expect(zeroRow.containsKey('updatedAt'), isFalse);
    });
  });
}
