import 'package:flutter/material.dart';

import '../l10n/extra.dart';

/// The title of a group of rows in Settings: each one among a section's rows starts a new card under its title.
/// Quiet on purpose: sentence case, the size of a label, in the colour of the app. Without a title it is only
/// a gap between two cards.
class SettingsHeading extends StatelessWidget {
  const SettingsHeading(this.title, {super.key});

  final String? title;

  @override
  Widget build(BuildContext context) {
    final text = title;
    if (text == null) return const SizedBox(height: 12);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 24, 16, 8),
      child: Semantics(
        header: true,
        child: Text(text,
            style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.primary, fontWeight: FontWeight.w700)),
      ),
    );
  }
}

/// Rows of one kind in a single rounded card with thin lines between them. Inside it every row (a [ListTile] as well as
/// the rows of this file) starts its text at the same place, and its icon is in the colour of the app. [dividerIndent] is
/// where the lines begin: under the text, not under the icon (a row with a larger icon, as in the menu, passes 72).
class SettingsCard extends StatelessWidget {
  const SettingsCard({super.key, required this.children, this.dividerIndent = 56});

  final List<Widget> children;
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Theme(
      data: theme.copyWith(
        listTileTheme: theme.listTileTheme.copyWith(
          minLeadingWidth: 24,
          horizontalTitleGap: 16,
          iconColor: scheme.primary,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        ),
      ),
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          for (final (i, c) in children.indexed) ...[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 1,
                indent: dividerIndent,
                color: scheme.outlineVariant.withValues(alpha: 0.6),
              ),
            c,
          ],
        ]),
      ),
    );
  }
}

/// The icon of a row of the Settings menu: a rounded square in a colour of the theme. [index] picks the colour, so that
/// neighbouring rows differ and a row keeps its colour.
class SettingsBadge extends StatelessWidget {
  const SettingsBadge(this.icon, {super.key, this.index = 0});

  final IconData icon;
  final int index;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final (back, front) = switch (index % 6) {
      0 => (s.primary, s.onPrimary),
      1 => (s.tertiary, s.onTertiary),
      2 => (s.secondary, s.onSecondary),
      3 => (s.primaryContainer, s.onPrimaryContainer),
      4 => (s.tertiaryContainer, s.onTertiaryContainer),
      _ => (s.secondaryContainer, s.onSecondaryContainer),
    };
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(color: back, borderRadius: BorderRadius.circular(12)),
      child: Icon(icon, size: 22, color: front),
    );
  }
}

/// A page of Settings: a title that is large at the top and shrinks into the bar as the page is scrolled, and the content
/// kept to a comfortable width on a wide window.
class SettingsScaffold extends StatelessWidget {
  const SettingsScaffold({super.key, required this.title, required this.children, this.large = false});

  final String title;
  final List<Widget> children;

  /// The tall title of the first page; the pages inside have a shorter one.
  final bool large;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          if (large) SliverAppBar.large(title: Text(title)) else SliverAppBar.medium(title: Text(title)),
          SliverToBoxAdapter(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A small label next to the name of an option that most people never need ("Advanced"), or one that can
/// cut the connection when it is wrong ("Careful").
class OptionTag extends StatelessWidget {
  const OptionTag({super.key, this.caution = false});

  /// "Careful" in the colour of a warning, instead of "Advanced".
  final bool caution;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = caution ? scheme.errorContainer : scheme.tertiaryContainer;
    final foreground = caution ? scheme.onErrorContainer : scheme.onTertiaryContainer;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(10)),
      child: Text(tr(context, caution ? 'cautionTag' : 'advancedTag'),
          style: Theme.of(context).textTheme.labelSmall?.copyWith(color: foreground)),
    );
  }
}

/// The title of an option with its [OptionTag] after it.
Widget taggedTitle(String title, {bool caution = false}) => Row(children: [
      Flexible(child: Text(title)),
      const SizedBox(width: 8),
      OptionTag(caution: caution),
    ]);

/// An option with a switch. The switch stands at the end of the title's line only, and the description under
/// them takes the whole width (in a [SwitchListTile] the switch has a column of its own the height of the row,
/// so a description wraps into many more lines). A tap anywhere on the row turns it on or off.
class SwitchOption extends StatelessWidget {
  const SwitchOption({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.secondary,
    this.titleTrailing,
    this.contentPadding,
    this.dense = false,
  });

  final Widget title;
  final Widget? subtitle;
  final bool value;

  /// Null shows the option disabled.
  final ValueChanged<bool>? onChanged;

  /// An icon (or another small widget) before the title. In a list every row has one, so that the texts
  /// start at the same place; it stands in the middle of the row, as in a [ListTile].
  final Widget? secondary;

  /// A small widget between the title and the switch (the information button of a long description).
  final Widget? titleTrailing;
  final EdgeInsetsGeometry? contentPadding;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = onChanged != null;
    Color faded(Color c) => enabled ? c : c.withValues(alpha: 0.38);
    final titleStyle = (dense ? theme.textTheme.bodyMedium : theme.textTheme.bodyLarge)?.copyWith(color: faded(scheme.onSurface));
    final subtitleStyle = theme.textTheme.bodyMedium?.copyWith(color: faded(scheme.onSurfaceVariant));
    return MergeSemantics(
      child: InkWell(
        onTap: enabled ? () => onChanged!(!value) : null,
        child: Padding(
          padding: (contentPadding ?? const EdgeInsets.symmetric(horizontal: 16))
              .add(EdgeInsets.symmetric(vertical: dense ? 4 : 8)),
          child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            if (secondary != null)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 16),
                child: IconTheme.merge(data: IconThemeData(color: faded(scheme.primary)), child: secondary!),
              ),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(child: DefaultTextStyle.merge(style: titleStyle, child: title)),
                  if (titleTrailing != null) titleTrailing!,
                  const SizedBox(width: 12),
                  Switch(
                    value: value,
                    onChanged: onChanged,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ]),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: DefaultTextStyle.merge(style: subtitleStyle, child: subtitle!),
                  ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// An option that opens a choice or a page and shows its value (or an arrow) at the end of the title's line,
/// laid out like [SwitchOption]: the description under the title takes the whole width (in a [ListTile] the
/// value has a column of its own the height of the row, so a description wraps into many more lines).
class ValueOption extends StatelessWidget {
  const ValueOption({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.value,
    this.trailing,
    required this.onTap,
  });

  /// The icon before the title; it stands in the middle of the row, as in a [ListTile].
  final Widget icon;
  final Widget title;
  final Widget? subtitle;

  /// The current value, in words ("Off", "6 h"); shown before [trailing].
  final String? value;

  /// An arrow or a check mark after the value.
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = onTap != null;
    Color faded(Color c) => enabled ? c : c.withValues(alpha: 0.38);
    return MergeSemantics(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 16),
              child: IconTheme.merge(data: IconThemeData(color: faded(scheme.primary)), child: icon),
            ),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Row(children: [
                    Expanded(
                      child: DefaultTextStyle.merge(
                          style: theme.textTheme.bodyLarge?.copyWith(color: faded(scheme.onSurface)), child: title),
                    ),
                    if (value != null) ...[
                      const SizedBox(width: 12),
                      Text(value!, style: theme.textTheme.bodyMedium?.copyWith(color: faded(scheme.onSurfaceVariant))),
                    ],
                    if (trailing != null) ...[
                      const SizedBox(width: 8),
                      IconTheme.merge(data: IconThemeData(color: faded(scheme.onSurfaceVariant)), child: trailing!),
                    ],
                  ]),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: DefaultTextStyle.merge(
                        style: theme.textTheme.bodyMedium?.copyWith(color: faded(scheme.onSurfaceVariant)),
                        child: subtitle!),
                  ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// A description longer than this is cut to two lines under the option, with the whole text behind an
/// information button.
const longDescription = 90;

/// A switch with a short line under it: a long description is cut to two lines and the rest is behind
/// the information button, so that a page of options does not turn into a wall of text.
class InfoSwitchTile extends StatelessWidget {
  const InfoSwitchTile({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
    required this.value,
    required this.onChanged,
    this.tag = false,
    this.caution = false,
  });

  /// The icon before the title: every option of a list has one, the information button is not in its place.
  final IconData icon;
  final String title;
  final String description;
  final bool value;
  final ValueChanged<bool> onChanged;

  /// Shows the "Advanced" label (or, with [caution], "Careful").
  final bool tag;
  final bool caution;

  @override
  Widget build(BuildContext context) {
    final long = description.length > longDescription;
    return SwitchOption(
      value: value,
      onChanged: onChanged,
      title: tag || caution ? taggedTitle(title, caution: caution) : Text(title),
      subtitle: Text(description, maxLines: long ? 2 : null, overflow: long ? TextOverflow.ellipsis : null),
      secondary: Icon(icon),
      titleTrailing: long
          ? IconButton(
              tooltip: tr(context, 'moreInfo'),
              icon: const Icon(Icons.info_outline, size: 20),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              onPressed: () => showInfo(context, title, description),
            )
          : null,
    );
  }
}

/// A dialog with the whole description of an option.
Future<void> showInfo(BuildContext context, String title, String text) => showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(MaterialLocalizations.of(dialog).okButtonLabel)),
        ],
      ),
    );

/// Asks whether to put a section's options back to their defaults.
Future<bool> confirmReset(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        content: Text(tr(dialog, 'resetSectionAsk')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(MaterialLocalizations.of(dialog).cancelButtonLabel)),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(tr(dialog, 'resetSectionDo'))),
        ],
      ),
    ) ??
    false;
