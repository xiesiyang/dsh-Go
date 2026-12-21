import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../common/fluid_bits.dart';
import '../../pets/pet_perch.dart';
import '../../theme/app_icons.dart';

/// A saved conversation keeps its draft off screen until the Host has attached it.
class AgentWakeButton extends StatelessWidget {
  const AgentWakeButton({super.key, required this.view, required this.onWake, required this.onRetry});

  final AgentChatView view;
  final VoidCallback onWake;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (view.openFailure == AgentOpenFailure.gone) {
      return view.error == null ? Text(l10n.agentOpenGone, textAlign: TextAlign.center) : const SizedBox.shrink();
    }
    final busy = view.opening || !view.connected;
    final retryAttach = view.openFailure == AgentOpenFailure.attach;
    final label = switch (view) {
      AgentChatView(connected: false) => l10n.chatReconnecting,
      AgentChatView(waking: true) => l10n.agentWaking,
      AgentChatView(opening: true) => l10n.agentOpeningSession,
      AgentChatView(openFailure: AgentOpenFailure.attach) => l10n.commonRetry,
      AgentChatView(openFailure: AgentOpenFailure.wake) => l10n.agentWakeRetry,
      _ => l10n.agentWakeAndSync,
    };
    return PetPerch(
      kind: PerchKind.composer,
      child: FluidFadeIn(
        child: FilledButton.icon(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 48),
            shape: const StadiumBorder(),
            disabledForegroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          onPressed: busy ? null : (retryAttach ? onRetry : onWake),
          icon: busy
              ? QuietArc(size: 16, color: Theme.of(context).colorScheme.primary)
              : const Icon(AppIcons.refresh, size: 18),
          label: Text(label, textAlign: TextAlign.center),
        ),
      ),
    );
  }
}
