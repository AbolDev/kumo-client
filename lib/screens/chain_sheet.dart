import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../core/chain.dart';
import '../core/proxy_config.dart';
import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../widgets/flag_name.dart';

/// Where a chain is being set: for the whole app, for a group of servers, or for one server.
enum ChainLevel { config, group, global }

class ChainScope {
  ChainScope.global()
      : level = ChainLevel.global,
        group = null,
        config = null;
  ChainScope.group(ServerGroup this.group)
      : level = ChainLevel.group,
        config = null;
  ChainScope.config(ServerGroup this.group, ProxyConfig this.config) : level = ChainLevel.config;

  final ChainLevel level;
  final ServerGroup? group;
  final ProxyConfig? config;
}

/// The name of a hop: WARP, or the name of the server its link is.
String chainHopName(String hop) => isWarpHop(hop)
    ? warpHopName(hop)
    : isMozillaHop(hop)
        ? mozillaHopName(hop)
        : (parseLink(hop)?.name ?? '?');

String _groupTitle(BuildContext context, ServerGroup g) {
  final t = S.of(context);
  return switch (g.kind) {
    GroupKind.collector => t.collectorGroup,
    GroupKind.manual => t.manualGroup,
    GroupKind.warp => 'WARP',
    GroupKind.mozilla => tr(context, 'mozTitle'),
    GroupKind.cleanIp => tr(context, 'cleanGroup'),
    GroupKind.vpnGate => tr(context, 'vpngateTitle'),
    GroupKind.subscription => g.name,
  };
}

/// What the chain of the app, a group or a server is, in a line: "A › ● › WARP" (● is the server itself).
String chainLine(ChainPath p) {
  String names(List<String> hops) => hops.map((h) => _short(chainHopName(h))).join(' › ');
  return [if (p.before.isNotEmpty) names(p.before), '●', if (p.after.isNotEmpty) names(p.after)].join(' › ');
}

String _short(String name) {
  // The flag of a name is two characters of the same kind that the text cannot be cut between.
  final runes = name.runes.toList();
  if (runes.length <= 14) return name;
  return '${String.fromCharCodes(runes.take(13))}…';
}

/// The line under the row of the chain in Settings and on the WARP page.
String chainSummary(BuildContext context, ChainRule rule, {String empty = 'chainDescNew'}) {
  if (rule.isEmpty) return tr(context, empty);
  final p = ChainPath(rule.before ?? const [], rule.after ?? const [], ChainSource.none, ChainSource.none);
  return p.isEmpty ? tr(context, 'chainNoneSet') : chainLine(p);
}

/// [p] without the hops before the server (it has none: a program of its own carries it).
ChainPath _afterOnly(ChainPath p) => ChainPath(const [], p.after, ChainSource.none, p.afterFrom);

/// [line] (the text under the name of a server) with the badge of its chain under it, when it has one.
Widget subtitleWithChain(Widget line, Widget? badge) => badge == null
    ? line
    : Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [line, badge]);

/// The little label of a chain on the card of a server and on the row of a group; tapping it opens the chain.
class ChainBadge extends StatelessWidget {
  const ChainBadge._({required this.path, required this.blocked, required this.onTap});

  final ChainPath path;
  final bool blocked;
  final VoidCallback onTap;

  /// The badge of a server: null when it goes out with no chain at all.
  static Widget? forConfig(BuildContext context, AppState state, ServerGroup group, ProxyConfig config) {
    // (Asked of every card of a long list at each redraw: the usual case, no chain anywhere, is answered first.)
    if (state.chains.isEmpty) return null;
    final resolved = state.chains.resolve(group: group.id, config: state.chainKeyOf(config));
    if (resolved.isEmpty) return null;
    final plan = planChain(config, resolved,
        lookup: state.chainHop, xray: config.useXray(state.net.core), openVpnChains: state.openVpnChains);
    // (Nothing is before a server whose program reaches the network by itself, whatever the app or the group says.)
    final path = state.leadsAloneHere(config) ? _afterOnly(resolved) : resolved;
    if (path.isEmpty) return null;
    return ChainBadge._(
        path: path,
        blocked: plan.blocked,
        onTap: () => showChainSheet(context, state, ChainScope.config(group, config)));
  }

  /// The badge of a group that has a chain of its own.
  static Widget? forGroup(BuildContext context, AppState state, ServerGroup group) {
    if (!state.chains.groups.containsKey(group.id)) return null;
    final path = state.chains.resolve(group: group.id);
    if (path.isEmpty) return null;
    return ChainBadge._(path: path, blocked: false, onTap: () => showChainSheet(context, state, ChainScope.group(group)));
  }

  /// Where the chain comes from, when it is not from the server itself (the nearest place of the two sides).
  String? _from(BuildContext context) {
    final from = [path.beforeFrom, path.afterFrom];
    if (from.contains(ChainSource.config)) return null;
    if (from.contains(ChainSource.group)) return tr(context, 'chainSrcGroup');
    if (from.contains(ChainSource.global)) return tr(context, 'chainSrcApp');
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final own = path.beforeFrom == ChainSource.config || path.afterFrom == ChainSource.config;
    final background = blocked
        ? scheme.errorContainer
        : own
            ? scheme.secondaryContainer
            : scheme.surfaceContainerHighest;
    final color = blocked
        ? scheme.onErrorContainer
        : own
            ? scheme.onSecondaryContainer
            : scheme.onSurfaceVariant;
    final from = _from(context);
    final line = chainLine(path);
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 4, end: 8),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Semantics(
          button: true,
          label: tr(context, blocked ? 'chainA11yBlocked' : 'chainA11y', {'path': line}),
          excludeSemantics: true,
          child: Material(
            color: background,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(blocked ? Icons.warning_amber_rounded : Icons.alt_route, size: 14, color: color),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      line,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (from != null) ...[
                    const SizedBox(width: 6),
                    Text(from, style: TextStyle(fontSize: 11, color: color.withValues(alpha: 0.8))),
                  ],
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showChainSheet(BuildContext context, AppState state, ChainScope scope) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _ChainSheet(state: state, scope: scope),
    );

class _ChainSheet extends StatefulWidget {
  const _ChainSheet({required this.state, required this.scope});

  final AppState state;
  final ChainScope scope;

  @override
  State<_ChainSheet> createState() => _ChainSheetState();
}

class _ChainSheetState extends State<_ChainSheet> {
  AppState get state => widget.state;
  ChainScope get scope => widget.scope;

  /// The places that can be edited here, the nearest first: a server can be edited together with its group and the app.
  late final List<ChainLevel> levels = switch (scope.level) {
    ChainLevel.config => [ChainLevel.config, ChainLevel.group, ChainLevel.global],
    ChainLevel.group => [ChainLevel.group, ChainLevel.global],
    ChainLevel.global => [ChainLevel.global],
  };
  late ChainLevel level = scope.level;
  final draft = <ChainLevel, ChainRule>{};

  @override
  void initState() {
    super.initState();
    for (final l in levels) {
      draft[l] = _stored(l);
    }
  }

  ChainRule _stored(ChainLevel l) => switch (l) {
        ChainLevel.config => state.chains.configs[state.chainKeyOf(scope.config!)] ?? const ChainRule(),
        ChainLevel.group => state.chains.groups[scope.group!.id] ?? const ChainRule(),
        ChainLevel.global => state.chains.global,
      };

  bool get _changed => levels.any((l) => draft[l] != _stored(l));

  ChainRule get rule => draft[level]!;

  /// What the server (or a server of the group) goes through, with what is drafted here.
  ChainPath get effective {
    final book = ChainBook()..load(state.chains.toJson());
    for (final l in levels) {
      final r = draft[l]!;
      switch (l) {
        case ChainLevel.config:
          book.setConfig(state.chainKeyOf(scope.config!), r);
        case ChainLevel.group:
          book.setGroup(scope.group!.id, r);
        case ChainLevel.global:
          book.global = r;
      }
    }
    return book.resolve(
      group: level == ChainLevel.global ? null : scope.group!.id,
      config: level == ChainLevel.config ? state.chainKeyOf(scope.config!) : null,
    );
  }

  /// The rule of the place after [level] (what the side would be without its own), as a path.
  ChainPath get _outer {
    final book = ChainBook()..load(state.chains.toJson());
    for (final l in levels) {
      if (l.index > level.index) {
        final r = draft[l]!;
        if (l == ChainLevel.group) book.setGroup(scope.group!.id, r);
        if (l == ChainLevel.global) book.global = r;
      }
    }
    return book.resolve(group: level == ChainLevel.config ? scope.group!.id : null);
  }

  void _set({List<String>? before, List<String>? after, bool clearBefore = false, bool clearAfter = false}) {
    final r = rule;
    setState(() {
      draft[level] = ChainRule(
        before: clearBefore ? null : (before ?? r.before),
        after: clearAfter ? null : (after ?? r.after),
      );
    });
  }

  String _subject(BuildContext context) => switch (level) {
        ChainLevel.config => scope.config!.name,
        ChainLevel.group => tr(context, 'chainEveryServerGroup'),
        ChainLevel.global => tr(context, 'chainEveryServer'),
      };

  String _levelName(BuildContext context, ChainLevel l) => switch (l) {
        ChainLevel.config => tr(context, 'chainScopeConfig'),
        ChainLevel.group => tr(context, 'chainScopeGroup'),
        ChainLevel.global => tr(context, 'chainScopeGlobal'),
      };

  String _sourceName(BuildContext context, ChainSource s) => switch (s) {
        ChainSource.group => tr(context, 'chainFromGroup'),
        ChainSource.global => tr(context, 'chainFromGlobal'),
        _ => '',
      };

  Future<void> _add(bool before) async {
    final taken = {...effective.before, ...effective.after};
    final hop = await pickChainHop(context, state, taken: taken, subject: level == ChainLevel.config ? scope.config : null);
    if (hop == null || !mounted) return;
    final p = effective;
    final base = before ? (rule.before ?? p.before) : (rule.after ?? p.after);
    if (before) {
      _set(before: [...base, hop]);
    } else {
      _set(after: [...base, hop]);
    }
  }

  Future<void> _save() async {
    await state.updateChains((b) {
      for (final l in levels) {
        final r = draft[l]!;
        switch (l) {
          case ChainLevel.config:
            b.setConfig(state.chainKeyOf(scope.config!), r);
          case ChainLevel.group:
            b.setGroup(scope.group!.id, r);
          case ChainLevel.global:
            b.global = r;
        }
      }
    });
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final effectivePath = effective;
    // A server whose program reaches the network by itself has no hops before it, whatever the app or the group says.
    final alone = level == ChainLevel.config && state.leadsAloneHere(scope.config!);
    final p = alone ? _afterOnly(effectivePath) : effectivePath;
    final title = switch (scope.level) {
      ChainLevel.global => tr(context, 'chainTitleGlobal'),
      ChainLevel.group => tr(context, 'chainTitleGroup', {'name': _groupTitle(context, scope.group!)}),
      ChainLevel.config => tr(context, 'chainTitleConfig', {'name': scope.config!.name}),
    };
    final tooLong = p.hops > chainMaxNodes - 1;
    // For one server the chain is read and checked as a connection would (see planChain).
    final issues = level == ChainLevel.config && !tooLong
        ? planChain(scope.config!, effectivePath,
                lookup: state.chainHop, xray: scope.config!.useXray(state.net.core), openVpnChains: state.openVpnChains)
            .issues
        : const <ChainIssue>[];
    final lastName = p.after.isNotEmpty
        ? chainHopName(p.after.last)
        : (level == ChainLevel.config ? scope.config!.name : null);
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 16 + MediaQuery.of(context).viewInsets.bottom),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          if (levels.length > 1)
            Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              for (var i = 0; i < levels.length; i++) ...[
                ChoiceChip(
                  label: Text(_levelName(context, levels[i])),
                  selected: level == levels[i],
                  onSelected: (_) => setState(() => level = levels[i]),
                ),
                if (i < levels.length - 1) Icon(Icons.chevron_left, size: 16, color: scheme.outline),
              ],
            ]),
          const SizedBox(height: 6),
          Text(
            tr(context, switch (level) {
              ChainLevel.config => 'chainNoteConfig',
              ChainLevel.group => 'chainNoteGroup',
              ChainLevel.global => 'chainNoteGlobal',
            }),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          if (alone) ...[
            const SizedBox(height: 4),
            Text(
              tr(context, 'chainAloneNote'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 16),
          // The path of the traffic, from you to the internet.
          _Step(icon: Icons.smartphone, child: Text(tr(context, 'chainYou'))),
          if (!alone) _side(context, before: true, path: p, tooLong: tooLong) else const _Step(icon: Icons.arrow_downward, iconSize: 14, faint: true, child: SizedBox(height: 4)),
          _Step(
            icon: Icons.circle,
            iconSize: 12,
            highlight: true,
            child: Card.filled(
              margin: EdgeInsets.zero,
              color: scheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(children: [
                  Expanded(
                    child: level == ChainLevel.config
                        ? FlagName(scope.config!.name,
                            style: TextStyle(fontWeight: FontWeight.w600, color: scheme.onPrimaryContainer))
                        : Text(_subject(context),
                            style: TextStyle(fontWeight: FontWeight.w600, color: scheme.onPrimaryContainer)),
                  ),
                ]),
              ),
            ),
          ),
          _side(context, before: false, path: p, tooLong: tooLong),
          _Step(icon: Icons.public, last: true, child: Text(tr(context, 'chainInternet'))),
          const SizedBox(height: 12),
          if (!p.isEmpty)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (lastName != null)
                  _Note(Icons.visibility_outlined, tr(context, 'chainSeenSites', {'name': lastName})),
                if (p.before.isNotEmpty)
                  _Note(Icons.visibility_off_outlined,
                      tr(context, 'chainSeenFirst', {'name': chainHopName(p.before.first)})),
              ]),
            ),
          if (tooLong)
            _Warning(tr(context, 'chainTooLong', {'n': chainMaxNodes})),
          for (final i in issues) _Warning(_issueText(context, i)),
          if (issues.isNotEmpty && level == ChainLevel.config) _Warning(tr(context, 'chainBlockedNote')),
          const SizedBox(height: 16),
          Row(children: [
            if (!rule.isEmpty)
              TextButton(
                onPressed: () => setState(() => draft[level] = const ChainRule()),
                child: Text(tr(context, level == ChainLevel.global ? 'chainRemove' : 'chainResetInherit')),
              ),
            const Spacer(),
            FilledButton(
              onPressed: _changed && !tooLong ? _save : null,
              child: Text(S.of(context).save),
            ),
          ]),
        ]),
      ),
    );
  }

  String _issueText(BuildContext context, ChainIssue i) => switch (i.problem) {
        ChainProblem.tooLong => tr(context, 'chainTooLong', {'n': chainMaxNodes}),
        ChainProblem.loop => tr(context, 'chainIssueLoop', {'name': chainHopName(i.hop)}),
        ChainProblem.unreadable => tr(context, 'chainIssueUnreadable'),
        ChainProblem.cannotChain => tr(context, 'chainIssueCannot', {'name': chainHopName(i.hop)}),
        ChainProblem.aloneEntry => tr(context, 'chainIssueAloneEntry'),
        ChainProblem.noiseEntry => tr(context, 'chainIssueNoiseEntry'),
        ChainProblem.noiseHop => tr(context, 'chainIssueNoiseHop', {'name': chainHopName(i.hop)}),
        ChainProblem.udpHop => tr(context, 'chainIssueUdp', {'name': chainHopName(i.hop)}),
        ChainProblem.otherCore => tr(context, 'chainIssueCore', {'name': chainHopName(i.hop)}),
        ChainProblem.leadOnly => tr(context, 'chainIssueLeadOnly', {'name': chainHopName(i.hop)}),
        ChainProblem.twoPrograms => tr(context, 'chainIssueTwoPrograms', {'name': chainHopName(i.hop)}),
        ChainProblem.aloneOnly => tr(context, 'chainIssueAloneOnly'),
      };

  /// The hops of one side: what is taken from another place (dashed), or what is set here.
  Widget _side(BuildContext context, {required bool before, required ChainPath path, required bool tooLong}) {
    final scheme = Theme.of(context).colorScheme;
    final own = before ? rule.before : rule.after;
    final hops = before ? path.before : path.after;
    final from = before ? path.beforeFrom : path.afterFrom;
    final inherited = own == null;
    // What the side would be without its own rule here: shown on the button that gives it back.
    final outer = _outer;
    final outerFrom = before ? outer.beforeFrom : outer.afterFrom;
    final room = path.hops < chainMaxNodes - 1;
    final label = tr(context, before ? 'chainBeforeDesc' : 'chainAfterDesc');
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Step(
        icon: before ? Icons.arrow_downward : Icons.arrow_downward,
        iconSize: 14,
        faint: true,
        child: Text(label, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
      ),
      for (var i = 0; i < hops.length; i++)
        _Step(
          icon: Icons.dns_outlined,
          child: _HopCard(
            name: chainHopName(hops[i]),
            warp: isWarpHop(hops[i]),
            dashed: inherited,
            tag: inherited ? tr(context, 'chainSetBy', {'from': _sourceName(context, from)}) : null,
            onUp: !inherited && i > 0 ? () => _move(before, i, -1) : null,
            onDown: !inherited && i < hops.length - 1 ? () => _move(before, i, 1) : null,
            onRemove: inherited ? null : () => _remove(before, i),
          ),
        ),
      _Step(
        icon: Icons.add,
        iconSize: 14,
        faint: true,
        child: Wrap(spacing: 4, runSpacing: 0, children: [
          if (room)
            TextButton.icon(
              onPressed: () => _add(before),
              icon: const Icon(Icons.add, size: 18),
              label: Text(tr(context, 'chainAdd')),
            ),
          if (inherited && hops.isNotEmpty)
            TextButton(
              onPressed: () => _set(before: before ? const [] : null, after: before ? null : const []),
              child: Text(tr(context, 'chainNoneSide')),
            ),
          if (!inherited && level != ChainLevel.global)
            TextButton(
              onPressed: () => _set(clearBefore: before, clearAfter: !before),
              child: Text(outerFrom == ChainSource.none
                  ? tr(context, 'chainNoneSide')
                  : tr(context, 'chainUseOuter', {'from': _sourceName(context, outerFrom)})),
            ),
        ]),
      ),
    ]);
  }

  void _move(bool before, int i, int by) {
    final list = List.of((before ? rule.before : rule.after)!);
    final j = i + by;
    if (j < 0 || j >= list.length) return;
    final h = list.removeAt(i);
    list.insert(j, h);
    before ? _set(before: list) : _set(after: list);
  }

  void _remove(bool before, int i) {
    final list = List.of((before ? rule.before : rule.after)!)..removeAt(i);
    before ? _set(before: list) : _set(after: list);
  }
}

/// A row of the path: a dot on the line on one side and what stands there on the other.
class _Step extends StatelessWidget {
  const _Step(
      {required this.icon,
      required this.child,
      this.iconSize = 18,
      this.faint = false,
      this.highlight = false,
      this.last = false});

  final IconData icon;
  final Widget child;
  final double iconSize;
  final bool faint;
  final bool highlight;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(
          width: 28,
          child: Column(children: [
            Icon(icon,
                size: iconSize,
                color: highlight ? scheme.primary : (faint ? scheme.outline : scheme.onSurfaceVariant)),
            if (!last) Expanded(child: Container(width: 2, color: scheme.outlineVariant)),
          ]),
        ),
        const SizedBox(width: 10),
        Expanded(child: Padding(padding: const EdgeInsets.only(bottom: 8), child: Align(alignment: AlignmentDirectional.centerStart, child: child))),
      ]),
    );
  }
}

/// One hop: dashed when it is taken from another place, with its controls when it is set here.
class _HopCard extends StatelessWidget {
  const _HopCard(
      {required this.name,
      required this.warp,
      required this.dashed,
      this.tag,
      this.onUp,
      this.onDown,
      this.onRemove});

  final String name;
  final bool warp;
  final bool dashed;
  final String? tag;
  final VoidCallback? onUp;
  final VoidCallback? onDown;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsetsDirectional.only(start: 12, end: 4, top: 4, bottom: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: dashed ? scheme.outline : scheme.outlineVariant, width: dashed ? 1 : 1),
        color: dashed ? Colors.transparent : scheme.surfaceContainerHigh,
      ),
      child: Row(children: [
        Expanded(
          // (The height of the buttons makes the row taller than the name: the name stays in the middle of it.)
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            FlagName(name),
            if (tag != null) Text(tag!, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          ]),
        ),
        if (onUp != null)
          IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.arrow_upward, size: 18), onPressed: onUp),
        if (onDown != null)
          IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.arrow_downward, size: 18), onPressed: onDown),
        if (onRemove != null)
          IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: MaterialLocalizations.of(context).deleteButtonTooltip,
              icon: const Icon(Icons.close, size: 18),
              onPressed: onRemove),
      ]),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: Theme.of(context).textTheme.bodyMedium)),
        ]),
      );
}

class _Warning extends StatelessWidget {
  const _Warning(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(10)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.warning_amber_rounded, size: 18, color: scheme.onErrorContainer),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: TextStyle(color: scheme.onErrorContainer))),
      ]),
    );
  }
}

/// Asks which server to put in a chain: WARP first, then the groups as closed rows that open to their servers, with a box to
/// search them all. The answer is the link of the server, or [chainWarp]; null when nothing was picked. [taken] are the hops
/// already in the path; [subject] is the server the chain is for (the ones that cannot run with it are shown dimmed).
Future<String?> pickChainHop(BuildContext context, AppState state,
        {Set<String> taken = const {}, ProxyConfig? subject}) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _HopPicker(state: state, taken: taken, subject: subject),
    );

class _HopPicker extends StatefulWidget {
  const _HopPicker({required this.state, required this.taken, required this.subject});

  final AppState state;
  final Set<String> taken;
  final ProxyConfig? subject;

  @override
  State<_HopPicker> createState() => _HopPickerState();
}

class _HopPickerState extends State<_HopPicker> {
  static const _page = 50;
  String query = '';
  final open = <String>{};
  final shown = <String, int>{};

  AppState get state => widget.state;

  /// Whether [c] may be a hop of a chain at all (a server of a program of its own too, where it can stand: see helperPlace).
  bool _eligible(ProxyConfig c) =>
      state.chainableHere(c) && !widget.taken.contains(state.chainKeyOf(c)) && c.link != widget.subject?.link;

  /// Whether [c] can run together with the server the chain is for (the same core).
  bool _fits(ProxyConfig c) {
    final s = widget.subject;
    // A server of a program of its own: beside a server that sing-box carries (only one such program runs for a connection).
    // (The phone and Windows run several such programs, and a server only Xray carries can be one of them: the sheet says what
    // cannot be.)
    final two = Platform.isAndroid || Platform.isWindows;
    if (carriedAlone(c)) return s == null || two || (!carriedAlone(s) && s.canSingBox);
    if (s == null) return c.canSingBox || c.canXray;
    // (The hops of a server that a program of its own carries are dialled by sing-box, whichever core the server is on.)
    return s.useXray(state.net.core) && !carriedAlone(s) ? c.canXray : c.canSingBox || (two && c.canXray);
  }

  bool _matches(ProxyConfig c, String q) =>
      c.name.toLowerCase().contains(q) || c.host.toLowerCase().contains(q) || c.label.toLowerCase().contains(q);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final q = query.trim().toLowerCase();
    final groups = [
      for (final g in state.groups)
        if (g.kind != GroupKind.warp) g, // (WARP has a group of its own below)
    ];
    var results = 0;
    var resultGroups = 0;
    final rows = <Widget>[];
    // WARP is a group like the others: the way in use (which follows WARP), then each way of it on its own (MASQUE over HTTP/2,
    // over HTTP/3, WireGuard...).
    if (state.warp.enabled && state.warp.config != null) {
      final current = state.warp.config!;
      final followOk = !widget.taken.contains(chainWarp) &&
          current.link != widget.subject?.link &&
          _fits(current) &&
          (q.isEmpty || 'warp'.contains(q) || tr(context, 'chainPickWarp').toLowerCase().contains(q));
      final ways = [
        for (final c in state.warpGroup.configs)
          if (!widget.taken.contains(warpWayHop(c.name)) && c.link != widget.subject?.link && (q.isEmpty || 'warp'.contains(q) || _matches(c, q)))
            c,
      ];
      final n = (followOk ? 1 : 0) + ways.length;
      if (n > 0) {
        if (q.isNotEmpty) {
          results += n;
          resultGroups++;
        }
        final isOpen = q.isNotEmpty || open.contains(state.warpGroup.id);
        rows.add(ListTile(
          key: const ValueKey('chain-group-warp'),
          dense: true,
          leading: Icon(isOpen ? Icons.expand_less : Icons.expand_more),
          title: const Text('WARP', style: TextStyle(fontWeight: FontWeight.w600)),
          trailing: Text(q.isEmpty ? '$n' : tr(context, 'chainPickResultsIn', {'n': n}), style: Theme.of(context).textTheme.bodySmall),
          onTap: q.isNotEmpty
              ? null
              : () => setState(() => isOpen ? open.remove(state.warpGroup.id) : open.add(state.warpGroup.id)),
        ));
        if (isOpen) {
          if (followOk) {
            rows.add(ListTile(
              key: const ValueKey('chain-pick-warp'),
              dense: true,
              contentPadding: const EdgeInsetsDirectional.only(start: 40, end: 16),
              title: Text(tr(context, 'chainPickWarp')),
              subtitle: Text(tr(context, 'chainPickWarpNote'), maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(context, chainWarp),
            ));
          }
          for (final c in ways) {
            final fits = _fits(c);
            rows.add(ListTile(
              key: ValueKey('chain-pick-warp-${c.name}'),
              dense: true,
              enabled: fits,
              contentPadding: const EdgeInsetsDirectional.only(start: 40, end: 16),
              title: FlagName(c.name),
              subtitle: Text(fits ? c.label : tr(context, 'chainPickNoFit'), maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: fits ? () => Navigator.pop(context, warpWayHop(c.name)) : null,
            ));
          }
        }
      }
    }
    for (final g in groups) {
      final list = [
        for (final c in g.configs)
          if (_eligible(c) && (q.isEmpty || _matches(c, q))) c,
      ];
      if (list.isEmpty) continue;
      if (q.isNotEmpty) {
        results += list.length;
        resultGroups++;
      }
      final isOpen = q.isNotEmpty || open.contains(g.id);
      rows.add(ListTile(
        key: ValueKey('chain-group-${g.id}'),
        dense: true,
        leading: Icon(isOpen ? Icons.expand_less : Icons.expand_more),
        title: Text(_groupTitle(context, g), style: const TextStyle(fontWeight: FontWeight.w600)),
        trailing: Text(q.isEmpty ? '${list.length}' : tr(context, 'chainPickResultsIn', {'n': list.length}),
            style: Theme.of(context).textTheme.bodySmall),
        onTap: q.isNotEmpty ? null : () => setState(() => isOpen ? open.remove(g.id) : open.add(g.id)),
      ));
      if (!isOpen) continue;
      final count = shown[g.id] ?? _page;
      for (final c in list.take(count)) {
        final fits = _fits(c);
        rows.add(ListTile(
          dense: true,
          enabled: fits,
          contentPadding: const EdgeInsetsDirectional.only(start: 40, end: 16),
          title: FlagName(c.name),
          subtitle: Text(fits ? '${c.label} · ${c.maskedAddress}' : tr(context, 'chainPickNoFit'),
              textDirection: fits ? TextDirection.ltr : null, maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: fits ? () => Navigator.pop(context, state.chainKeyOf(c)) : null,
        ));
      }
      if (list.length > count) {
        rows.add(ListTile(
          dense: true,
          contentPadding: const EdgeInsetsDirectional.only(start: 40, end: 16),
          title: Text(tr(context, 'chainPickMore', {'n': list.length - count}), style: TextStyle(color: scheme.primary)),
          onTap: () => setState(() => shown[g.id] = count + _page),
        ));
      }
    }
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.8,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(tr(context, 'chainPickTitle'), style: Theme.of(context).textTheme.titleLarge)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                onChanged: (v) => setState(() => query = v),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: tr(context, 'chainPickSearch'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            if (q.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(tr(context, 'chainPickResults', {'n': results, 'g': resultGroups}),
                      style: Theme.of(context).textTheme.bodySmall),
                ),
              ),
            Expanded(
              child: ListView(children: [
                ...rows,
                if (rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Center(child: Text(tr(context, 'chainPickEmpty'))),
                  ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}
