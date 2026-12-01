import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'api.dart';
import 'pairing_dialogs.dart';

/// Renames a device from the operator's side.
///
/// The server refuses a name another device on the same library already
/// answers to, and that refusal is the one worth showing rather than
/// swallowing — it is the whole reason somebody is renaming.
Future<void> askRename(
  BuildContext context,
  PairedDevice device, {
  required Future<String?> Function(String label) rename,
  required Future<void> Function() done,
}) async {
  final controller = TextEditingController(text: device.label);
  String? problem;
  await showConsoleDialog(
    context,
    'Rename this device',
    StatefulBuilder(
      builder: (context, setInner) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'What the other devices will see this one called.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.7)),
          ),
          const SizedBox(height: 12),
          ArField(controller: controller, background: Ar.neutral100),
          if (problem != null) ...[
            const SizedBox(height: 10),
            Text(problem!, style: Ar.bodyStyle(13)),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Rename',
                onTap: () async {
                  final route = ModalRoute.of(context);
                  final failed = await rename(controller.text.trim());
                  if (failed == null) {
                    // Only while still on top: the web page closes every
                    // dialog itself when a 401 signs it out, and a second
                    // pop would take the page away.
                    if (context.mounted && (route?.isCurrent ?? false)) {
                      Navigator.of(context).pop();
                    }
                    await done();
                    return;
                  }
                  if (context.mounted) setInner(() => problem = failed);
                },
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

/// Stops a device syncing, after saying what that does and does not do.
Future<void> askRevoke(
  BuildContext context,
  PairedDevice device, {
  required Future<String?> Function() revoke,
  required Future<void> Function() done,
}) async {
  final name = device.label.isEmpty ? device.id : device.label;
  await showConsoleDialog(
    context,
    'Stop $name syncing?',
    Builder(
      builder: (dialogContext) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'It will not be able to sync again without being paired afresh.\n\n'
            'What it already downloaded stays on it. It holds its own copy of '
            'the key, and nothing here can reach that — stopping a device is '
            'about this server, not about the device.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.7), height: 1.55),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Stop it',
                onTap: () async {
                  final route = ModalRoute.of(dialogContext);
                  await revoke();
                  // Only while still on top: the web page closes every
                  // dialog itself when a 401 signs it out, and a second
                  // pop would take the page away.
                  if (dialogContext.mounted && (route?.isCurrent ?? false)) {
                    Navigator.of(dialogContext).pop();
                  }
                  await done();
                },
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

/// Forgets a device. Asked first, because this one cannot be undone.
Future<void> askRemove(
  BuildContext context,
  PairedDevice device, {
  required Future<String?> Function() remove,
  required Future<void> Function() done,
}) async {
  final name = device.label.isEmpty ? device.id : device.label;
  await showConsoleDialog(
    context,
    'Forget $name?',
    Builder(
      builder: (dialogContext) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Its token goes with it, so it cannot be resumed — it would '
            'have to pair again from another device.\n\n'
            'Stopping keeps the row and can be undone, and is the better '
            'answer for a device somebody still has. This is for one that '
            'is gone.\n\n'
            'What it already downloaded stays on it either way. It holds '
            'its own copy of the key, and nothing here can reach that.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.7), height: 1.55),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Forget it',
                onTap: () async {
                  final route = ModalRoute.of(dialogContext);
                  await remove();
                  // Only while still on top: the web page closes every
                  // dialog itself when a 401 signs it out, and a second
                  // pop would take the page away.
                  if (dialogContext.mounted && (route?.isCurrent ?? false)) {
                    Navigator.of(dialogContext).pop();
                  }
                  await done();
                },
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
