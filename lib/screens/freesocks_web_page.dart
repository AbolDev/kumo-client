import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:webview_windows/webview_windows.dart';

import '../core/freesocks_script.dart';
import '../core/vpn_channel.dart';

/// Runs freesocks.org with the script of the app (see freesocks_script.dart): a WebView of the system on Android (see
/// FreeSocksActivity.kt), a page with WebView2 on Windows. Answers a map with `url` (the subscription link), `account` (the number
/// of a new account), `method` and `switched`, or null when nothing was done or there is no such screen (Linux and macOS).
Future<Map<String, dynamic>?> runFreeSocks(
  BuildContext context, {
  required String mode,
  required String method,
  String country = '',
  String account = '',
  Map<String, String> texts = const {},
}) {
  if (Platform.isAndroid) {
    return VpnChannel.freeSocksOpen(mode: mode, method: method, country: country, account: account, texts: texts);
  }
  if (Platform.isWindows) {
    return Navigator.of(context).push<Map<String, dynamic>>(MaterialPageRoute(
      settings: const RouteSettings(name: '/FreeSocksWeb'),
      fullscreenDialog: true,
      builder: (_) => FreeSocksWebPage(mode: mode, method: method, country: country, account: account, texts: texts),
    ));
  }
  return Future.value(null);
}

/// Where the page of the site is shown on Windows. The script of the app does the steps; this page only listens to what it
/// reports and closes when it is done.
class FreeSocksWebPage extends StatefulWidget {
  const FreeSocksWebPage({
    super.key,
    required this.mode,
    required this.method,
    required this.country,
    required this.account,
    required this.texts,
  });

  final String mode;
  final String method;
  final String country;
  final String account;
  final Map<String, String> texts;

  @override
  State<FreeSocksWebPage> createState() => _FreeSocksWebPageState();
}

class _FreeSocksWebPageState extends State<FreeSocksWebPage> {
  final _web = WebviewController();
  final _subs = <StreamSubscription<dynamic>>[];
  bool _ready = false;
  bool _loading = true;
  bool _finished = false;
  String _status = '';
  String? _url;
  String? _number;
  String? _switchedTo;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      await _web.initialize();
      // Every run starts with nothing kept from the one before (a page that remembers an account would show its key, and the
      // app would take it for the new one).
      await _web.clearCookies();
      await _web.clearCache();
      await _web.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      _subs.add(_web.webMessage.listen(_onMessage));
      _subs.add(_web.loadingState.listen((s) {
        if (mounted) setState(() => _loading = s == LoadingState.loading);
      }));
      _subs.add(_web.onLoadError.listen((_) {
        if (mounted) setState(() => _status = widget.texts['failed'] ?? '');
      }));
      final script = freeSocksScriptFor(
        mode: widget.mode,
        method: widget.method,
        country: widget.country,
        account: widget.account,
      );
      await _web.addScriptToExecuteOnDocumentCreated('$freeSocksShim\n$script');
      await _web.loadUrl(widget.mode == 'login' ? 'https://freesocks.org/login' : 'https://freesocks.org/get-account');
      if (mounted) setState(() => _ready = true);
    } catch (_) {
      // No WebView2 on this computer (or it could not start): the page cannot be shown.
      if (mounted) setState(() => _status = widget.texts['failed'] ?? '');
    }
  }

  void _onMessage(dynamic raw) {
    if (_finished) return;
    var m = raw;
    if (m is String) {
      try {
        m = jsonDecode(m);
      } catch (_) {
        return;
      }
    }
    if (m is! Map) return;
    final v = '${m['v']}';
    switch (m['t']) {
      case 'status':
        setState(() => _status = widget.texts[v] ?? '');
      case 'account':
        _number = v.replaceAll(RegExp(r'\D'), '');
      case 'found':
        if (widget.mode == 'create') {
          _url = v;
          _close();
        }
      case 'switched':
        _switchedTo = v;
        _close();
    }
  }

  Map<String, dynamic>? _result() {
    final r = <String, dynamic>{
      if (_url != null) 'url': _url,
      if (_number != null) 'account': _number,
      if (_switchedTo != null) ...{'method': _switchedTo, 'switched': true},
    };
    return r.isEmpty ? null : r;
  }

  void _close() {
    if (_finished) return;
    _finished = true;
    if (mounted) Navigator.of(context).pop(_result());
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _web.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.texts['title'] ?? 'FreeSocks'),
          actions: [
            IconButton(icon: const Icon(Icons.refresh), onPressed: _ready ? () => _web.reload() : null),
            IconButton(icon: const Icon(Icons.close), onPressed: _close),
          ],
        ),
        body: Column(
          children: [
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            if (_status.isNotEmpty)
              Container(
                width: double.infinity,
                color: scheme.secondaryContainer,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Text(_status, style: TextStyle(color: scheme.onSecondaryContainer)),
              ),
            Expanded(child: _ready ? Webview(_web) : const SizedBox.shrink()),
          ],
        ),
      ),
    );
  }
}
