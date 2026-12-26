import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/app_dialog.dart';
import '../../theme/app_icons.dart';

Future<bool> showAgentArchiveDialog(BuildContext context, String title, Future<void> Function() archive) async {
  final l10n = context.l10n;
  var pending = false;
  String? failure;
  Future<void> confirm(BuildContext dialog, StateSetter setState) async {
    setState(() => pending = true);
    try {
      await archive();
      if (dialog.mounted) Navigator.pop(dialog, true);
    } on Exception catch (error) {
      if (!dialog.mounted) return;
      setState(() {
        pending = false;
        failure = error is DshRemoteException && error.code == 'agent-backends/session-busy'
            ? l10n.agentArchiveBusy
            : l10n.shellArchiveFailed;
      });
    }
  }

  final archived = await showAppDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => StatefulBuilder(
      builder: (dialog, setState) => PopScope(
        canPop: !pending,
        child: AlertDialog(
          icon: const Icon(AppIcons.archive),
          title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
          content: Text(failure ?? l10n.agentArchiveBody),
          actions: [
            TextButton(
              onPressed: pending ? null : () => Navigator.pop(dialog, false),
              child: Text(l10n.commonCancel),
            ),
            FilledButton(
              onPressed: pending ? null : () => confirm(dialog, setState),
              child: pending
                  ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(l10n.shellArchive),
            ),
          ],
        ),
      ),
    ),
  );
  return archived ?? false;
}
