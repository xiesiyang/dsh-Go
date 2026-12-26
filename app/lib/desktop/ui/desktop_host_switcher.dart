import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/remote/host_key_dialog.dart';
import '../../ui/remote/host_status.dart';
import '../../ui/remote/host_switcher.dart';
import '../../ui/remote/network_details_sheet.dart';
import '../../ui/settings/settings_widgets.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../this_computer.dart';
import 'desktop_bits.dart';

class DesktopHostSwitcher extends ConsumerStatefulWidget {
  const DesktopHostSwitcher({
    super.key,
    required this.words,
    required this.onDevices,
    required this.onManage,
    required this.onChatShown,
  });

  final double words;
  final VoidCallback onDevices;
  final VoidCallback onManage;
  final VoidCallback onChatShown;

  @override
  ConsumerState<DesktopHostSwitcher> createState() => _DesktopHostSwitcherState();
}

class _DesktopHostSwitcherState extends ConsumerState<DesktopHostSwitcher> {
  final _menu = MenuController();

  Future<void> _pick(HostRef host) async {
    _menu.close();
    if (host == ref.read(activeHostProvider)) return;
    if (await activateHost(context, ref, host) && mounted) widget.onChatShown();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context);
    final host = ref.watch(activeHostProvider);
    final (phase, localName) = ref.watch(thisComputerProvider.select((c) => (c.phase, c.gateway?.name ?? '')));
    // Show the local service even when DSH hasn't been started for a chat.
    final localStatus = switch (phase) {
      ThisComputerPhase.starting => HostStatusView(StatusTone.busy, l10n.desktopStarting),
      ThisComputerPhase.failed => HostStatusView(StatusTone.error, l10n.desktopFailed),
      ThisComputerPhase.ready => HostStatusView(StatusTone.ok, l10n.commonRunning),
    };
    final name = host.isThisComputer
        ? (localName.isEmpty ? l10n.desktopThisComputer : localName)
        : ref.watch(hostNameProvider(host)) ?? l10n.commonRemoteHost;
    final view = host.isThisComputer ? localStatus : watchHostStatus(ref, host, showRelayPath: true);
    final folded = widget.words == 0;
    final icon = SizedBox.square(
      dimension: 32,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Icon(hostKindIcon(host.kind), size: 19, color: theme.colorScheme.onSurfaceVariant),
          Positioned(right: 1, bottom: 3, child: StatusDot(tone: view.tone, size: 7)),
        ],
      ),
    );
    final labels = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
        ),
        Text(
          view.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall?.copyWith(color: DshColors.of(context).textTertiary),
        ),
      ],
    );
    final details = host.isThisComputer ? l10n.desktopDevices : l10n.remoteNetworkDetails;
    return MenuAnchor(
      controller: _menu,
      alignmentOffset: const Offset(0, 6),
      style: MenuStyle(
        alignment: Alignment.bottomLeft,
        maximumSize: WidgetStatePropertyAll(Size(360, MediaQuery.sizeOf(context).height * 0.65)),
      ),
      onOpen: () => unawaited(ref.read(hostsProvider.notifier).ready),
      menuChildren: [
        SizedBox(
          width: 360,
          child: Consumer(
            builder: (context, ref, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Focus(
                  // Keep Escape within the menu instead of popping the page behind it.
                  autofocus: true,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(l10n.remoteSwitchHost, style: theme.textTheme.titleSmall),
                  ),
                ),
                HostSwitchRow(
                  host: HostRef.thisComputer,
                  title: l10n.desktopThisComputer,
                  subtitle: localName.isEmpty ? null : localName,
                  status: localStatus,
                  active: host.isThisComputer,
                  onTap: () => _pick(HostRef.thisComputer),
                ),
                ...watchRemoteHostRows(context, ref, onPick: _pick),
                const Divider(height: 1),
                SettingsTile(
                  icon: AppIcons.configure,
                  tinted: false,
                  title: l10n.remoteManageHosts,
                  onTap: () {
                    _menu.close();
                    widget.onManage();
                  },
                ),
              ],
            ),
          ),
        ),
      ],
      child: Row(
        children: [
          if (!folded)
            Tooltip(
              message: details,
              child: DesktopHover(
                key: const ValueKey('desktop-host-details'),
                semanticLabel: details,
                onTap: host.isThisComputer ? widget.onDevices : () => showRemoteNetworkDetails(context, host),
                child: Padding(
                  padding: EdgeInsets.only(left: 8 * widget.words),
                  child: icon,
                ),
              ),
            ),
          Expanded(
            child: Tooltip(
              message: '$name · ${view.label}',
              child: DesktopHover(
                key: const ValueKey('desktop-host-switcher'),
                semanticLabel: l10n.remoteHostSwitcherSemantics(name, view.label),
                onTap: () => _menu.isOpen ? _menu.close() : _menu.open(),
                child: folded
                    ? Center(child: icon)
                    : Opacity(
                        opacity: widget.words,
                        child: Row(
                          children: [
                            const SizedBox(width: 6),
                            Expanded(child: labels),
                            Icon(AppIcons.dropdown, size: 15, color: theme.colorScheme.onSurfaceVariant),
                          ],
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
