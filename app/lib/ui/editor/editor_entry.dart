import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show EditorException, RemoteHostSession, RemoteTunnelCarrier;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/editor/editor_controller.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/android_features.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';

RemoteHostSession? _live(RemoteTunnelCarrier? carrier) {
  final session = carrier?.session;
  return carrier?.state?.isConnected == true && session?.isClosed == false ? session : null;
}

// A reconnect may replace the Noise session without replacing the chat client.
final _relayChanges = StreamProvider.autoDispose.family<RemoteHostSession?, RemoteTunnelCarrier>((ref, carrier) {
  final changes = StreamController<RemoteHostSession?>();
  void publish() => changes.add(_live(carrier));
  void observe(RemoteHostSession session) {
    unawaited(
      session.rpc.done.then((_) {
        if (!changes.isClosed && identical(carrier.session, session)) publish();
      }),
    );
    publish();
  }

  final sessions = carrier.sessions.listen(observe);
  final states = carrier.states.listen((_) => publish());
  if (carrier.session case final session?) observe(session);
  ref.onDispose(() {
    unawaited(sessions.cancel());
    unawaited(states.cancel());
    unawaited(changes.close());
  });
  return changes.stream;
});

final _relay = Provider.autoDispose<RemoteTunnelCarrier?>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.kind != HostKind.relay) return null;
  // The remote agent channel uses this connection even on agents-only hosts.
  // Never take the previous client retained by AsyncLoading or AsyncError.
  final active = ref.watch(activeConnectionProvider);
  if (active.isLoading || active.hasError) return null;
  final connection = active.value;
  if (connection == null || connection.kind != host.kind || connection.hostId != host.id) return null;
  final carrier = connection.client.carrier;
  return carrier is RemoteTunnelCarrier && carrier.hostId == host.id ? carrier : null;
});

typedef _Target = ({RemoteHostSession session, String key});

String? _activeKey(AgentChatView view) {
  final session = view.session;
  if (session == null || session.backendId != 'codex' || session.status == 'disposed' || session.key.isEmpty) {
    return null;
  }
  return session.key;
}

String _failure(L10n l10n, Object error) => switch (error is EditorException ? error.code : null) {
  'FEATURE_NOT_SUPPORTED' => l10n.codeEditorUnsupported,
  'CONNECTION_NOT_FOUND' => l10n.codeEditorOffline,
  'EDITOR_CLOSED' => l10n.codeEditorDisconnected,
  'EDITOR_REFUSED' => l10n.codeEditorRefused,
  'EDITOR_VERSION_MISMATCH' => l10n.codeEditorVersion,
  'EDITOR_LOCAL_VERSION_MISMATCH' => l10n.codeEditorLocalVersion,
  'EDITOR_NOT_INSTALLED' => l10n.codeEditorMissing,
  'EDITOR_RUNTIME_MISSING' => l10n.codeEditorRuntime,
  'EDITOR_WINDOW_FAILED' => l10n.codeEditorWindow,
  _ => l10n.codeEditorFailed,
};

class EditorEntry extends ConsumerStatefulWidget {
  const EditorEntry({super.key});

  @override
  ConsumerState<EditorEntry> createState() => _EditorEntryState();
}

class _EditorEntryState extends ConsumerState<EditorEntry> {
  _Target? _opening;

  Future<void> _open(_Target target) async {
    if (_opening == target) return;
    final view = ref.read(agentChatProvider);
    // Recheck synchronously: a click can precede the next stream notification.
    if (view.backendId != 'codex' ||
        !view.connected ||
        _activeKey(view) != target.key ||
        !identical(_live(ref.read(_relay)), target.session)) {
      return;
    }
    final l10n = context.l10n;
    setState(() => _opening = target);
    try {
      await ref
          .read(editorControllerProvider)
          .open(
            target.session,
            sessionKey: target.key,
            title: l10n.codeEditorTitle,
            confirmClose: l10n.codeEditorConfirmClose,
            disconnected: l10n.codeEditorDisconnected,
          );
    } on Object catch (error) {
      if (mounted &&
          identical(ref.read(_relay)?.session, target.session) &&
          ref.read(agentChatProvider).session?.key == target.key) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_failure(context.l10n, error))));
      }
    } finally {
      if (mounted && _opening == target) setState(() => _opening = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(operatingSystemProvider) != 'windows') return const SizedBox.shrink();
    final view = ref.watch(agentChatProvider);
    if (view.backendId != 'codex' || view.conversationKey == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    final host = ref.watch(activeHostProvider);
    final carrier = ref.watch(_relay);
    if (carrier != null) ref.watch(_relayChanges(carrier));
    final session = _live(carrier);
    final key = _activeKey(view);
    VoidCallback? open;
    String? hint;
    if (host.kind != HostKind.relay) {
      hint = l10n.codeEditorRelay;
    } else if (!view.connected || session == null) {
      hint = l10n.codeEditorOffline;
    } else if (session.transport != 'relay' && session.transport != 'lan') {
      hint = l10n.codeEditorRelay;
    } else if (!session.capabilities.contains('dshgo.editor.v1')) {
      hint = l10n.codeEditorUnsupported;
    } else if (key == null) {
      hint = l10n.codeEditorInactive;
    } else if (_opening == (session: session, key: key)) {
      hint = l10n.codeEditorOpening;
    } else {
      open = () => unawaited(_open((session: session, key: key)));
    }
    return ListPageRow(
      key: const ValueKey('agent-overview-editor'),
      icon: AppIcons.code,
      title: l10n.codeEditorTitle,
      subtitle: hint,
      subtitleMaxLines: 5,
      onTap: open,
    );
  }
}
