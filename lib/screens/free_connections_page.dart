import 'dart:io' show Platform;

import 'package:flutter/material.dart';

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
    required VoidCallback? onManage,
    Widget? progress,
    String? manageLabel,
    IconData manageIcon = Icons.tune,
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
              icon: Icon(manageIcon, size: 18, color: onManage == null ? null : scheme.primary),
              label: Text(manageLabel ?? tr(context, 'freeManage')),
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
              _freeSocks(context),
            ],
          );
        },
    );
  }

  /// Fetches the VPN Gate list and says how it went.
  Future<void> _fetchVpnGate(BuildContext context) async {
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
  }

  Widget _vpnGate(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: state.vpnGateBusy,
      builder: (context, busy, _) {
        final have = state.vpnGateCount > 0;
        return _card(
          context: context,
          icon: Icons.vpn_lock_outlined,
          title: tr(context, 'vpngateTitle'),
          description: tr(context, 'vpngateDesc'),
          // What is there already, and when it came.
          status: have
              ? tr(context, 'vpngateStatus', {
                  'n': state.vpnGateCount,
                  'when': state.vpnGateUpdated == 0
                      ? '-'
                      : MaterialLocalizations.of(context).formatShortDate(DateTime.fromMillisecondsSinceEpoch(state.vpnGateUpdated)),
                })
              : null,
          value: state.showVpnGate && have,
          busy: busy,
          // Turned on with no servers yet: they are fetched now.
          onChanged: (v) {
            state.setFlag('showVpnGate', v);
            if (v && !have) _fetchVpnGate(context);
          },
          manageLabel: tr(context, have ? 'vpngateUpdate' : 'vpngateGet'),
          manageIcon: have ? Icons.refresh : Icons.download,
          onManage: busy ? null : () => _fetchVpnGate(context),
        );
      },
    );
  }

  Widget _freeSocks(BuildContext context) {
    final accounts = state.freeSocksAccounts;
    final servers = state.freeSocksActive?.configs.length ?? 0;
    void open() => Navigator.push(
          context,
          MaterialPageRoute<void>(settings: const RouteSettings(name: '/FreeSocksPage'), builder: (_) => FreeSocksPage(state: state)),
        );
    return _card(
      context: context,
      icon: Icons.lock_person_outlined,
      title: tr(context, 'freesocksTitle'),
      description: tr(context, 'freesocksDesc'),
      status: accounts.isNotEmpty ? tr(context, 'freesocksStatus', {'n': '${accounts.length}', 'servers': '$servers'}) : null,
      value: state.showFreeSocks && accounts.isNotEmpty,
      busy: false,
      // Turning it on without an account opens its page, where one is made.
      onChanged: (v) {
        state.setFlag('showFreeSocks', v);
        if (v && accounts.isEmpty) open();
      },
      manageLabel: tr(context, accounts.isNotEmpty ? 'freesocksManage' : 'freesocksGet'),
      manageIcon: accounts.isNotEmpty ? Icons.manage_accounts_outlined : Icons.person_add_outlined,
      onManage: open,
    );
  }
}