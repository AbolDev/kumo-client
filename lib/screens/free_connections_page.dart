import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../core/vpn_channel.dart';
import '../widgets/option_tile.dart' show SettingsScaffold, SwitchOption;
import '../widgets/kumo_mark.dart';

import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../state/mozilla_controller.dart' show mozillaAvailable;
import 'collector_info_page.dart';
import 'freesocks_page.dart';
import 'share_sheet.dart' show ToastKind, toast;
import 'mozilla_page.dart' show MozillaPage;
import 'warp_page.dart';

/// The free ways to connect, each one on or off, with a page to manage it. The public servers are on
/// by default; WARP is off until the user turns it on.
class FreeConnectionsPage extends StatelessWidget {
  const FreeConnectionsPage({super.key, required this.state});

  final AppState state;

  Widget _card({
    required BuildContext context,
    required IconData? icon, // null: the app's own cloud
    required String title,
    required String description,
    required String? status,
    required bool value,
    required bool busy,
    required ValueChanged<bool> onChanged,
    required VoidCallback onManage,
    Widget? progress,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: scheme.surfaceContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      margin: const EdgeInsets.only(bottom: 12),
      child: Column(children: [
        SwitchOption(
          secondary: busy
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
              : icon == null
                  ? const KumoMark(size: 24)
                  : Icon(icon),
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text([description, if (status != null) status].join('\n')),
          value: value,
          onChanged: busy ? null : onChanged,
        ),
        if (progress != null) progress,
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(end: 12, bottom: 8),
            child: TextButton.icon(
              onPressed: onManage,
              icon: Icon(Icons.tune, size: 18, color: scheme.primary),
              label: Text(tr(context, 'freeManage')),
            ),
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    return ListenableBuilder(
        listenable: Listenable.merge([state, state.warp, state.mozilla]),
        builder: (context, _) {
          final warp = state.warp;
          final moz = state.mozilla;
          return SettingsScaffold(
            title: tr(context, 'freeConnections'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Text(tr(context, 'freeConnectionsDesc'),
                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ),
              _card(
                context: context,
                icon: Icons.public,
                title: t.showCollector,
                description: t.showCollectorDesc,
                status: state.showCollector ? '${state.collector.configs.length}' : null,
                value: state.showCollector,
                busy: false,
                onChanged: (v) => state.setFlag('showCollector', v),
                onManage: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(settings: const RouteSettings(name: '/CollectorInfoPage'), builder: (_) => CollectorInfoPage(state: state)),
                ),
              ),
              _card(
                context: context,
                icon: null,
                title: tr(context, 'warpTitle'),
                description: tr(context, 'freeWarpDesc'),
                // The technical error text lives on the WARP page; here it stays quiet.
                status: !warp.enabled && !warp.hasAccount && warp.error == null ? tr(context, 'freeOnWillSetUp') : null,
                value: warp.enabled,
                busy: warp.busy,
                // The first turn-on makes the account, which can take a while.
                progress: warp.setupProgress == null
                    ? null
                    : Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 4),
                        child: WarpSetupProgress(value: warp.setupProgress!),
                      ),
                onChanged: (v) => v ? warp.enable() : warp.disable(),
                onManage: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(settings: const RouteSettings(name: '/WarpPage'), builder: (_) => WarpPage(state: state)),
                ),
              ),
              if (mozillaAvailable)
              _card(
                context: context,
                icon: Icons.local_fire_department_outlined,
                title: tr(context, 'mozTitle'),
                description: tr(context, 'freeMozDesc'),
                // Its errors are shown on its own page only.
                status: !moz.hasAccount ? tr(context, 'mozOnWillSetUp') : null,
                value: moz.enabled,
                busy: moz.busy,
                // Turning it on without an account opens its page, where the sign-in is.
                onChanged: (v) {
                  if (!v) {
                    moz.disable();
                  } else if (moz.hasAccount) {
                    moz.enable();
                  } else {
                    Navigator.push(
                      context,
                      MaterialPageRoute<void>(settings: const RouteSettings(name: '/MozillaPage'), builder: (_) => MozillaPage(state: state)),
                    );
                  }
                },
                onManage: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(settings: const RouteSettings(name: '/MozillaPage'), builder: (_) => MozillaPage(state: state)),
                ),
              ),
              // OpenVPN runs on Windows and Android for now.
              if (Platform.isWindows || Platform.isAndroid) _vpnGate(context),
              _FreeSocksCard(state: state),
            ],
          );
        },
    );
  }

  Widget _vpnGate(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: state.vpnGateBusy,
      // Laid out like the other cards: the text has the whole width, the action is below it (a button
      // beside the text left it a narrow column, one word a line).
      builder: (context, busy, _) => Card(
        elevation: 0,
        color: Theme.of(context).colorScheme.surfaceContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        margin: const EdgeInsets.only(bottom: 12),
        child: Column(children: [
          ListTile(
            leading: busy
                ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.vpn_lock_outlined),
            title: Text(tr(context, 'vpngateTitle'), style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(tr(context, 'vpngateDesc')),
          ),
          // What is there already, and when it came.
          if (state.vpnGateCount > 0)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(72, 0, 16, 8),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  tr(context, 'vpngateStatus', {
                    'n': state.vpnGateCount,
                    'when': state.vpnGateUpdated == 0
                        ? '-'
                        : MaterialLocalizations.of(context).formatShortDate(DateTime.fromMillisecondsSinceEpoch(state.vpnGateUpdated)),
                  }),
                  style: TextStyle(color: Theme.of(context).colorScheme.primary),
                ),
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 12, bottom: 12),
              child: FilledButton.tonalIcon(
                icon: Icon(state.vpnGateCount > 0 ? Icons.refresh : Icons.download, size: 18),
                onPressed: busy
                ? null
                : () async {
                    final failed = tr(context, 'vpngateFailed');
                    String added(int n) => tr(context, 'vpngateAdded', {'n': '$n'});
                    String text;
                    try {
                      final n = await state.addVpnGate();
                      text = n == 0 ? failed : added(n);
                    } catch (_) {
                      text = failed;
                    }
                    if (context.mounted) toast(context, text, kind: text == failed ? ToastKind.error : ToastKind.ok);
                  },
                label: Text(tr(context, state.vpnGateCount > 0 ? 'vpngateUpdate' : 'vpngateGet')),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _FreeSocksCard extends StatefulWidget {
  const _FreeSocksCard({required this.state});
  final AppState state;

  @override
  State<_FreeSocksCard> createState() => _FreeSocksCardState();
}

class _FreeSocksCardState extends State<_FreeSocksCard> {
  bool _busy = false;

  Future<void> _openAndroid() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final url = await VpnChannel.freeSocksOpen();
      if (url != null && mounted) {
        await widget.state.importText(url);
        if (mounted) toast(context, tr(context, 'freesocksAdded'), kind: ToastKind.ok);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.state.subscriptions
        .where((s) => (s.url ?? '').contains('freesocks.org/api/v1/sub/'))
        .fold(0, (acc, s) => acc + s.configs.length);

    return Card(
      elevation: 0,
      color: Theme.of(context).colorScheme.surfaceContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      margin: const EdgeInsets.only(bottom: 12),
      child: Column(children: [
        ListTile(
          leading: _busy
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.lock_person_outlined),
          title: Text(tr(context, 'freesocksTitle'), style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text(tr(context, 'freesocksDesc')),
        ),
        if (count > 0)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(72, 0, 16, 8),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                tr(context, 'freesocksStatus', {'n': '$count'}),
                style: TextStyle(color: Theme.of(context).colorScheme.primary),
              ),
            ),
          ),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(end: 12, bottom: 12),
            child: FilledButton.tonalIcon(
              icon: Icon(count > 0 ? Icons.refresh : Icons.person_add_outlined, size: 18),
              onPressed: _busy
                  ? null
                  : Platform.isAndroid
                      ? _openAndroid
                      : () => Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              settings: const RouteSettings(name: '/FreeSocksPage'),
                              builder: (_) => FreeSocksPage(state: widget.state),
                            ),
                          ),
              label: Text(tr(context, 'freesocksGet')),
            ),
          ),
        ),
      ]),
    );
  }
}
