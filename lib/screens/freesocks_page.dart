import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../core/usage_stats.dart' show formatBytes;
import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../widgets/option_tile.dart' show SettingsCard, SettingsHeading, SettingsScaffold, TonalCard;
import '../widgets/prompt_dialog.dart' show showConfirm, showPrompt;
import 'freesocks_web_page.dart' show runFreeSocks;
import 'share_sheet.dart' show ToastKind, toast;
import 'update_dialog.dart' show openLink;

/// The FreeSocks accounts: which one is in use (only one at a time), and adding or removing accounts. On Android a new account
/// is made in a WebView (see FreeSocksActivity.kt); on a computer the site is opened in the browser and the link is pasted.
class FreeSocksPage extends StatefulWidget {
  const FreeSocksPage({super.key, required this.state});

  final AppState state;

  @override
  State<FreeSocksPage> createState() => _FreeSocksPageState();
}

class _FreeSocksPageState extends State<FreeSocksPage> {
  final _controller = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// The way of connecting chosen for a new account (the site's default for the places that are filtered is not always the same,
  /// so the app asks for WebSocket unless another one is picked).
  String _method = 'websocket';

  static const _methods = ['websocket', 'reality', 'xhttp'];

  /// Where the app can make the account itself (a WebView of the system on Android, WebView2 on Windows); elsewhere the site is
  /// opened in the browser and the link is pasted.
  static final _auto = Platform.isAndroid || Platform.isWindows;

  String _methodName(BuildContext context, String m) => switch (m) {
        'reality' => tr(context, 'fsMethodReality'),
        'xhttp' => tr(context, 'fsMethodXhttp'),
        _ => tr(context, 'fsMethodWebsocket'),
      };

  String _methodDesc(BuildContext context, String m) => switch (m) {
        'reality' => tr(context, 'fsMethodRealityDesc'),
        'xhttp' => tr(context, 'fsMethodXhttpDesc'),
        _ => tr(context, 'fsMethodWebsocketDesc'),
      };

  Map<String, String> _pageTexts(BuildContext context) => {
        'title': tr(context, 'freesocksTitle'),
        'human': tr(context, 'fsHuman'),
        'working': tr(context, 'fsWorking'),
        'done': tr(context, 'fsDone'),
        'error': tr(context, 'fsError'),
        'failed': tr(context, 'fsPageFailed'),
      };

  /// Adds the account from a pasted subscription link (a computer, where the page of the site is the browser).
  Future<void> _addFrom(Future<String?> Function() source) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final text = await source();
      if (text == null || text.trim().isEmpty) return;
      if (!text.contains('freesocks.org/api/v1/sub/')) {
        if (mounted) toast(context, tr(context, 'freesocksNotLink'), kind: ToastKind.error);
        return;
      }
      await _finishAdd(text, null, 'websocket');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Android: the site is driven in a WebView until the key is made (see FreeSocksActivity.kt).
  Future<void> _create() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final r = await runFreeSocks(
        context,
        mode: 'create',
        method: _method,
        country: widget.state.homeCountry.toUpperCase(),
        texts: _pageTexts(context),
      );
      if (r == null) return;
      final url = r['url'];
      if (url is! String || url.isEmpty) {
        if (r['account'] is String && mounted) toast(context, tr(context, 'fsNoLink'), kind: ToastKind.error);
        return;
      }
      await _finishAdd(url, r['account'] as String?, _method);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finishAdd(String text, String? number, String method) async {
    final g = await widget.state.addFreeSocks(text, number: number, method: method);
    if (!mounted) return;
    if (g == null) {
      toast(context, tr(context, 'freesocksFailed'), kind: ToastKind.error);
    } else {
      _controller.clear();
      toast(context, tr(context, 'freesocksAdded'), kind: ToastKind.ok);
    }
  }

  /// Asks which way of connecting the account should use, then signs in to the site with the saved number and switches the key.
  Future<void> _changeMethod(ServerGroup g) async {
    if (_busy) return;
    var number = widget.state.freeSocksNumber(g);
    if (number == null) {
      // An account added by its link: the app has no number to sign in with, so it asks for the one the user saved.
      final typed = await showPrompt(
        context,
        title: tr(context, 'fsNumberTitle'),
        message: tr(context, 'fsNumberAsk'),
        label: tr(context, 'fsNumberLabel'),
        hint: '1234 5678 9012 3456 7890 1234 5678 9012',
        keyboard: TextInputType.number,
        icon: Icons.key_outlined,
        check: (v) async => v.replaceAll(RegExp(r'\D'), '').length == 32 ? null : tr(context, 'fsNumberBad'),
      );
      if (typed == null || !mounted) return;
      number = typed.replaceAll(RegExp(r'\D'), '');
      widget.state.setFreeSocksNumber(g, number);
    }
    final current = widget.state.freeSocksMethod(g);
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(tr(ctx, 'fsMethodChange'), style: Theme.of(ctx).textTheme.titleMedium),
            ),
            for (final m in _methods)
              ListTile(
                leading: Icon(m == current ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                title: Text(_methodName(ctx, m)),
                subtitle: Text(_methodDesc(ctx, m)),
                onTap: () => Navigator.pop(ctx, m),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked == current || !mounted) return;
    setState(() => _busy = true);
    try {
      final r = await runFreeSocks(
        context,
        mode: 'login',
        method: picked,
        account: number,
        texts: _pageTexts(context),
      );
      if (!mounted) return;
      if (r != null && r['switched'] == true) {
        await widget.state.setFreeSocksMethod(g, picked);
        if (mounted) toast(context, tr(context, 'fsMethodSwitched', {'m': _methodName(context, picked)}), kind: ToastKind.ok);
      } else if (r != null) {
        toast(context, tr(context, 'fsMethodFailed'), kind: ToastKind.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(ServerGroup g) async {
    final ok = await showConfirm(
      context,
      title: tr(context, 'freesocksRemoveTitle'),
      message: tr(context, 'freesocksRemoveAsk'),
      confirm: S.of(context).delete,
      cancel: S.of(context).cancel,
      destructive: true,
    );
    if (ok) widget.state.removeSubscription(g);
  }

  Widget _account(BuildContext context, ServerGroup g, int number, bool active) {
    final info = g.info;
    final hasNumber = widget.state.freeSocksNumber(g) != null;
    final parts = [
      tr(context, 'freesocksServers', {'n': '${g.configs.length}'}),
      if (hasNumber && widget.state.freeSocksMethod(g) != 'unknown') _methodName(context, widget.state.freeSocksMethod(g)),
      if (info != null && !info.unlimitedData)
        tr(context, 'freesocksUsage', {'used': ltr(formatBytes(info.used)), 'total': ltr(formatBytes(info.total))}),
      if (active) tr(context, 'freesocksInUse'),
    ];
    return ListTile(
      leading: Icon(active ? Icons.radio_button_checked : Icons.radio_button_unchecked),
      title: Text(tr(context, 'freesocksAccountN', {'n': '$number'}), style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(parts.join(' · ')),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_auto)
            IconButton(
              icon: const Icon(Icons.swap_horiz),
              tooltip: tr(context, 'fsMethodChange'),
              onPressed: _busy ? null : () => _changeMethod(g),
            ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: S.of(context).delete,
            onPressed: () => _remove(g),
          ),
        ],
      ),
      onTap: () => widget.state.setFreeSocksActive(g),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final accounts = widget.state.freeSocksAccounts;
        final active = widget.state.freeSocksActive;
        return SettingsScaffold(
          title: tr(context, 'freesocksTitle'),
          children: [
            if (accounts.isNotEmpty) ...[
              SettingsHeading(tr(context, 'freesocksAccounts')),
              SettingsCard(children: [
                for (final (i, g) in accounts.indexed) _account(context, g, i + 1, identical(g, active)),
              ]),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(tr(context, 'freesocksOne'), style: TextStyle(color: scheme.onSurfaceVariant)),
              ),
            ],
            SettingsHeading(tr(context, 'freesocksGet')),
            if (_auto) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(tr(context, 'fsMethodFor'), style: TextStyle(color: scheme.onSurfaceVariant)),
              ),
              SettingsCard(children: [
                for (final m in _methods)
                  ListTile(
                    leading: Icon(m == _method ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                    title: Text(_methodName(context, m)),
                    subtitle: Text(_methodDesc(context, m)),
                    onTap: () => setState(() => _method = m),
                  ),
              ]),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: FilledButton.icon(
                  onPressed: _busy ? null : _create,
                  icon: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.person_add_outlined),
                  label: Text(tr(context, 'freesocksGet')),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
            ] else ...[
              TonalCard(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(tr(context, 'freesocksHint')),
                ),
              ),
              const SizedBox(height: 8),
              SettingsCard(children: [
                ListTile(
                  leading: const Icon(Icons.open_in_browser),
                  title: Text(tr(context, 'freesocksOpen')),
                  onTap: () => openLink('https://freesocks.org/get-account'),
                ),
              ]),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _controller,
                  decoration: InputDecoration(
                    labelText: tr(context, 'freesocksPasteLabel'),
                    border: const OutlineInputBorder(),
                    hintText: 'https://freesocks.org/api/v1/sub/…',
                  ),
                  textDirection: TextDirection.ltr,
                  keyboardType: TextInputType.url,
                  onSubmitted: (_) => _addFrom(() async => _controller.text),
                ),
              ),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: FilledButton.icon(
                  onPressed: _busy ? null : () => _addFrom(() async => _controller.text),
                  icon: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add),
                  label: Text(tr(context, 'freesocksAdd')),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
