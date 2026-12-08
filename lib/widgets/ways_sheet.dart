import 'package:flutter/material.dart';

import 'option_tile.dart' show SettingsCard;

/// One way of doing something, in a [showWays] sheet: what it is, a line about it, and what it does when chosen.
class Way {
  const Way({required this.icon, required this.title, this.description, this.value, required this.onTap});

  final IconData icon;
  final String title;

  /// A short line under the title: what the way is for, or how it stands now ("a key is set").
  final String? description;

  /// A word at the end of the row (the state of the way).
  final String? value;

  /// What happens when the way is chosen; it runs after the sheet has closed (a dialog, a file picker).
  final VoidCallback onTap;
}

/// Several ways side by side behind one button: a bottom sheet with a title, an optional sentence and one row for each
/// way. The sheet closes, then the chosen way runs. Scrolls when the screen is small.
Future<void> showWays(BuildContext context, {required String title, String? message, required List<Way> ways}) async {
  final chosen = await showModalBottomSheet<Way>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (sheet) {
      final theme = Theme.of(sheet);
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
            child: Semantics(
              header: true,
              child: Text(title, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
            ),
          ),
          if (message != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Text(message,
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            ),
          const SizedBox(height: 8),
          SettingsCard(children: [
            for (final way in ways)
              ListTile(
                leading: Icon(way.icon),
                title: Text(way.title),
                subtitle: way.description == null ? null : Text(way.description!),
                trailing: way.value == null
                    ? null
                    : Text(way.value!, style: TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.w600)),
                onTap: () => Navigator.pop(sheet, way),
              ),
          ]),
        ]),
      );
    },
  );
  chosen?.onTap();
}
