import 'package:flutter/material.dart';

import '../l10n/extra.dart';
import '../state/app_state.dart';
import '../widgets/option_tile.dart' show SettingsScaffold, TonalCard;
import 'share_sheet.dart' show ToastKind, toast;
import 'update_dialog.dart' show openLink;

/// Desktop-only page: guides the user to freesocks.org/get-account in their browser, then
/// accepts the subscription link they paste. On Android the account creation is handled entirely
/// inside [FreeSocksActivity] (a WebView) and this page is never shown.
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

  Future<void> _add() async {
    final url = _controller.text.trim();
    if (url.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      await widget.state.importText(url);
      if (mounted) {
        toast(context, tr(context, 'freesocksAdded'), kind: ToastKind.ok);
        Navigator.pop(context);
      }
    } catch (_) {
      if (mounted) toast(context, tr(context, 'dnsFailed'), kind: ToastKind.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SettingsScaffold(
      title: tr(context, 'freesocksTitle'),
      children: [
        TonalCard(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr(context, 'freesocksHint')),
          ),
        ),
        const SizedBox(height: 8),
        ListTile(
          leading: Icon(Icons.open_in_browser, color: scheme.primary),
          title: Text(tr(context, 'freesocksOpen')),
          onTap: () => openLink('https://freesocks.org/get-account'),
        ),
        const SizedBox(height: 8),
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
            onSubmitted: (_) => _add(),
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: FilledButton.icon(
            onPressed: _busy ? null : _add,
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.add),
            label: Text(tr(context, 'freesocksAdd')),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          ),
        ),
      ],
    );
  }
}
