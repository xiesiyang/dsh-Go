import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../l10n/l10n.dart';
import '../../runtime/local_footprint.dart';
import '../../runtime/runtime_state.dart';
import '../../state/computers_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/slim_mode_state.dart';
import '../../state/unified_hosts.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../companion/companion_page.dart';
import '../hive/hive_entry.dart';
import '../onboarding/local_install.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_backend_section.dart';
import 'host_key_dialog.dart';
import 'host_status.dart';

/// Drawer-header chip: `● 本机 · 运行中 ⌄` / `● 电脑 · 已连接 ⌄`. Opens the
/// host sheet.
class HostChip extends ConsumerWidget {
  const HostChip({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final host = ref.watch(activeHostProvider);
    final name = ref.watch(hostNameProvider(host)) ?? (host.isLocal ? l10n.commonThisPhone : l10n.commonRemoteHost);
    final view = watchHostStatus(ref, host);
    return Semantics(
      button: true,
      onTap: onTap,
      label: l10n.remoteHostSwitcherSemantics(name, view.label),
      child: ExcludeSemantics(
        child: GlassSurface(
          tier: GlassTier.pill,
          stadium: true,
          onTap: onTap,
          padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedStatusDot(tone: view.tone, size: 7),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  '$name · ${view.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.tabular(theme.textTheme.labelMedium!.copyWith(color: scheme.onSurfaceVariant)),
                ),
              ),
              const SizedBox(width: 2),
              Icon(AppIcons.dropdown, size: 16, color: DshColors.of(context).textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

/// "切换主机": 本机, saved SSH hosts and the DSH Remote account's hosts, each
/// with its state; picking one makes it active. [onManage] opens the remote
/// page.
Future<void> showHostSheet(BuildContext context, {required VoidCallback onManage}) {
  unawaited(ProviderScope.containerOf(context, listen: false).read(hostsProvider.notifier).ready);
  return showAppSheet<void>(context, isScrollControlled: true, builder: (sheet) => HostSheet(onManage: onManage));
}

class HostSheet extends ConsumerWidget {
  const HostSheet({super.key, required this.onManage});

  final VoidCallback onManage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final active = ref.watch(activeHostProvider);
    final onThisComputer = ref.watch(thisHostPlaceProvider) != null;
    final companion = ref.watch(slimModeProvider.select((s) => s.shows(SlimFeature.companion)));

    Future<void> pick(HostRef host) async {
      if (host == active) {
        Navigator.of(context).pop();
        return;
      }
      final navigator = Navigator.of(context);
      final ok = await activateHost(context, ref, host);
      if (ok && navigator.mounted) navigator.pop();
    }

    final remotes = watchRemoteHostRows(context, ref, onPick: pick);

    // 本机 without its runtime: the row installs it, and switches to it once
    // installed (leaving the install page keeps the current host). A build
    // without the runtime has no 本机 row at all.
    final localMissing = ref.watch(localRuntimeProvider.select((s) => s.status.runtimeMissing));
    final localAvailable = ref.watch(localRuntimeProvider.select((s) => s.available));
    void installLocal() {
      final navigator = Navigator.of(context);
      navigator.pop();
      unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const LocalInstallPage(useWhenDone: true))));
    }

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(l10n.remoteSwitchHost),
              SheetGroup(
                margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                children: [
                  if (localAvailable)
                    HostSwitchRow(
                      host: HostRef.local,
                      title: l10n.commonThisPhone,
                      subtitle: l10n.remoteThisPhoneDsh,
                      active: active.isLocal,
                      status: watchHostStatus(ref, HostRef.local),
                      onTap: localMissing ? installLocal : () => pick(HostRef.local),
                    ),
                  if (onThisComputer)
                    HostSwitchRow(
                      host: HostRef.thisComputer,
                      title: l10n.computerThisComputer,
                      subtitle: '',
                      active: active.isThisComputer,
                      status: active.isThisComputer ? watchHostStatus(ref, active) : null,
                      onTap: () => pick(HostRef.thisComputer),
                    ),
                  ...remotes,
                ],
              ),
              const AgentBackendSection(),
              SheetGroup(
                margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                children: [
                  // The hive is a tap from the drawer: all the agents of all Hosts, and their rooms.
                  if (!isDesktop) const HiveEntryTile(),
                  if (companion)
                    SettingsTile(
                      icon: AppIcons.pet,
                      tinted: false,
                      title: l10n.companionTitle,
                      subtitle: l10n.companionEntrySubtitle,
                      onTap: () {
                        final navigator = Navigator.of(context);
                        navigator.pop();
                        unawaited(
                          navigator.push(MaterialPageRoute<void>(builder: (_) => const CompanionPage(sections: true))),
                        );
                      },
                    ),
                  SettingsTile(
                    icon: remotes.isEmpty ? AppIcons.add : AppIcons.configure,
                    tinted: false,
                    title: remotes.isEmpty ? l10n.remoteConnectComputer : l10n.remoteManageHosts,
                    subtitle: remotes.isEmpty ? l10n.remoteConnectionMethods : null,
                    onTap: () {
                      Navigator.of(context).pop();
                      onManage();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared by the phone sheet and desktop menu so paired computers and
/// their matching Relay entries stay a single choice.
List<Widget> watchRemoteHostRows(BuildContext context, WidgetRef ref, {required ValueChanged<HostRef> onPick}) {
  final l10n = context.l10n;
  final active = ref.watch(activeHostProvider);
  final ssh = ref.watch(hostsProvider.select((s) => s.ssh));
  final computers = ref.watch(computersProvider.select((s) => s.computers));
  final account = ref.watch(relayAccountProvider).value;
  final relayHosts = account?.signedIn == true ? account!.hosts : const <RelayHost>[];
  final unmergedRelays = unmergedRelayHosts(relayHosts, computers);
  Widget row(HostRef host, String title, String subtitle, {RelayHost? relay}) {
    // Idle SSH hosts would need a login just to show a status dot.
    final selected = active == host;
    return HostSwitchRow(
      host: host,
      title: title,
      subtitle: subtitle,
      active: selected,
      status: selected
          ? watchHostStatus(ref, host)
          : relay == null
          ? null
          : HostStatusView.ofRelayHost(relay),
      onTap: () => onPick(host),
    );
  }

  final rows = <Widget>[];
  for (final c in computers) {
    final matched = matchingRelayHost(c, relayHosts);
    rows.add(
      row(
        HostRef.computer(c.id),
        c.name,
        unifiedComputerSubtitle(c, matchingRelay: matched, l10n: l10n),
        relay: matched != null && matched.online ? matched : null,
      ),
    );
  }
  return [
    ...rows,
    for (final h in ssh) row(HostRef.ssh(h.id), h.name, 'SSH · ${h.address}'),
    for (final h in unmergedRelays)
      row(
        HostRef.relay(h.id, name: h.name),
        h.name,
        h.platform == null ? l10n.remoteRemoteLabel : l10n.remoteRemotePlatform(RelayHost.platformLabel(h.platform!)),
        relay: h,
      ),
  ];
}

class HostSwitchRow extends StatelessWidget {
  const HostSwitchRow({
    super.key,
    required this.host,
    required this.title,
    required this.subtitle,
    required this.active,
    required this.onTap,
    required this.status,
  });

  final HostRef host;
  final String title;
  final String? subtitle;
  final bool active;
  final VoidCallback onTap;
  final HostStatusView? status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final view = status;
    return Semantics(
      key: ValueKey('host-row-${host.kind.name}-${host.id}'),
      selected: active,
      inMutuallyExclusiveGroup: true,
      child: SettingsTile(
        icon: hostKindIcon(host.kind),
        tinted: false,
        title: title,
        subtitle: subtitle,
        onTap: onTap,
        value: view == null
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedStatusDot(tone: view.tone, size: 7),
                  const SizedBox(width: 6),
                  Text(view.label),
                ],
              ),
        trailing: active ? Icon(AppIcons.selected, size: 20, color: scheme.primary) : const SizedBox(width: 20),
      ),
    );
  }
}
