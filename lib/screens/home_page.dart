import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' show Random, cos, pi, sin;
import 'dart:ui' show ImageFilter;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';

import '../widgets/option_tile.dart' show SwitchOption;
import '../widgets/kumo_mark.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';

import 'package:window_manager/window_manager.dart';

import '../core/qr_decode.dart';
import '../core/tv.dart';
import '../core/sources.dart' show SubInfo, cleanUserAgent, headerLines, parseHeaderLines;
import '../core/config_decryptor.dart';
import '../core/error_hint.dart';
import '../core/proxy_config.dart';
import '../core/sub_formats.dart';
import '../core/usage/crash_hub.dart' show isPickedFileUnreadable;
import '../core/vpn_channel.dart';
import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../widgets/flag_name.dart';
import 'chain_sheet.dart';
import 'free_connections_page.dart';
import 'safety_sheet.dart';
import '../widgets/core_crash_notice.dart';
import '../widgets/ovpn_login.dart';
import '../widgets/prompt_dialog.dart';
import 'warp_page.dart';
import 'mozilla_page.dart';
import 'edit_config_page.dart';
import '../core/platform.dart';
import 'scan_page.dart';
import 'settings_page.dart';
import 'region_picker.dart';
import 'share_sheet.dart';
import 'tools_page.dart';
import 'tv_pair_page.dart';
import 'collector_info_page.dart';
import 'subscription_info_page.dart';

String _bytes(int b) {
  if (b >= 1 << 40) return '${(b / (1 << 40)).toStringAsFixed(2)} TB';
  if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(2)} GB';
  if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
  if (b >= 1 << 10) return '${(b / (1 << 10)).toStringAsFixed(0)} KB';
  return '$b B';
}

/// Live speed with one decimal, e.g. "1.2 MB/s".
String _rate(int b) {
  if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(1)} GB/s';
  if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB/s';
  return '${(b / (1 << 10)).toStringAsFixed(1)} KB/s';
}

Color _latencyColor(int ms) =>
    ms < 300 ? Colors.green : (ms < 800 ? Colors.orange : Colors.red);

class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.state});

  final AppState state;

  // The login of an OpenVPN server is asked for here when a connection needs it.
  @override
  Widget build(BuildContext context) =>
      CoreCrashNotice(child: OvpnLoginHost(state: state, child: PortConflictHost(state: state, child: _page(context))));

  Widget _page(BuildContext context) {
    final t = S.of(context);
    // The first thing to do, when the guide asked for one.
    final first = state.takePendingHomeAction();
    if (first != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        if (first == 'paste') _addFromClipboard(context);
        if (first == 'free') _openFree(context);
      });
    }
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) => Scaffold(
        // The tint of the connection card reaches up behind the title bar, with no seam.
        extendBodyBehindAppBar: Platform.isAndroid && !isTv,
        appBar: AppBar(
          scrolledUnderElevation: 0,
          backgroundColor: Colors.transparent,
          title: Row(mainAxisSize: MainAxisSize.min, children: [
            // The app icon's crystal cloud, in the theme's teal (tools/make_app_icons.py).
            Image.asset('assets/app_icons/mark.png', height: 24, filterQuality: FilterQuality.high),
            const SizedBox(width: 8),
            const Text('Kumo'),
          ]),
          actions: [
            PopupMenuButton<VoidCallback>(
              icon: const Icon(Icons.add),
              tooltip: t.add,
              onSelected: (action) => action(),
              itemBuilder: (menu) => [
                PopupMenuItem(
                  value: () => _addFromClipboard(context),
                  child: _MenuRow(Icons.content_paste, t.addFromClipboard),
                ),
                // A television has no camera and no files to pick: a phone sends the link instead.
                if (isTv)
                  PopupMenuItem(
                    value: () => _openPair(context),
                    child: _MenuRow(Icons.phone_android, tr(context, 'tvPairTitle')),
                  )
                else
                  PopupMenuItem(
                    value: () => _addFromFile(context),
                    child: _MenuRow(Icons.file_open, t.addFromFile),
                  ),
                if (Platform.isAndroid && !isTv)
                  PopupMenuItem(
                    value: () => _scan(context),
                    child: _MenuRow(Icons.qr_code_scanner, t.scanQr),
                  ),
                if (Platform.isWindows) ...[
                  PopupMenuItem(
                    value: () => _qrFrom(context, 'screen'),
                    child: _MenuRow(Icons.screenshot_monitor, tr(context, 'importQrScreen')),
                  ),
                ],
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(settings: const RouteSettings(name: '/FreeConnectionsPage'), builder: (_) => FreeConnectionsPage(state: state)),
                  ),
                  child: _MenuRow(Icons.volunteer_activism_outlined, tr(context, 'freeConnections')),
                ),
              ],
            ),
            PopupMenuButton<VoidCallback>(
              icon: const Icon(Icons.more_vert),
              onSelected: (action) => action(),
              itemBuilder: (menu) => [
                PopupMenuItem(
                  value: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(settings: const RouteSettings(name: '/ToolsPage'), builder: (_) => ToolsPage(state: state)),
                  ),
                  child: _MenuRow(Icons.handyman_outlined, tr(context, 'toolsTitle')),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  enabled: state.connected,
                  value: state.reconnectIfConnected,
                  child: _MenuRow(Icons.restart_alt, tr(context, 'menuRestart')),
                ),
                if (state.anyTesting)
                  PopupMenuItem(
                    value: () async {
                      final remove = await _askUntested(context);
                      if (remove != null) state.cancelAllPings(removeUntested: remove);
                    },
                    child: _MenuRow(Icons.stop_circle_outlined, tr(context, 'cancelTest')),
                  ),
                PopupMenuItem(
                  value: () => state.pingAll(real: false),
                  child: _MenuRow(Icons.network_check, tr(context, 'menuTcpingAll')),
                ),
                PopupMenuItem(
                  value: () {
                    if (state.canTestReal) {
                      state.pingAll(real: true);
                    } else {
                      toast(context, S.of(context).realDelayNeedsDisconnect);
                    }
                  },
                  child: _RealDelayRow(
                      state: state, label: tr(context, 'menuRealDelayAll'), can: () => state.canTestReal),
                ),
                PopupMenuItem(
                  value: state.clearTestResults,
                  child: _MenuRow(Icons.cleaning_services_outlined, tr(context, 'menuClearResults')),
                ),
                PopupMenuItem(
                  enabled: state.subscriptions.isNotEmpty,
                  value: state.updateAllSubscriptions,
                  child: _MenuRow(Icons.sync, tr(context, 'menuUpdateSubs')),
                ),
              ],
            ),
            IconButton(
              tooltip: t.settings,
              icon: const Icon(Icons.settings),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                    settings: const RouteSettings(name: '/SettingsPage'), builder: (_) => SettingsPage(state: state)),
              ),
            ),
            if (Platform.isWindows) const SizedBox(width: 12),
          ],
        ),
        body: _withDrop(context, LayoutBuilder(builder: (context, box) {
          // A wide desktop window puts the controls beside the server list.
          if ((isDesktop || isTv) && box.maxWidth >= 760) {
            final scheme = Theme.of(context).colorScheme;
            final count = state.groups.fold<int>(0, (n, g) => n + g.configs.length);
            return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Container(
                width: 380,
                margin: const EdgeInsets.fromLTRB(12, 4, 6, 12),
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: SingleChildScrollView(child: _ConnectCard(state: state)),
              ),
              Expanded(
                // The list sits on a panel of its own, like the connect card: a soft tint that
                // fades across it and two faint glows in the corners.
                child: Container(
                  margin: const EdgeInsets.fromLTRB(6, 4, 12, 12),
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: scheme.outlineVariant),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color.alphaBlend(scheme.primary.withValues(alpha: 0.07), scheme.surfaceContainerLow),
                        scheme.surfaceContainerLow,
                        Color.alphaBlend(scheme.tertiary.withValues(alpha: 0.06), scheme.surfaceContainerLow),
                      ],
                    ),
                  ),
                  child: CustomPaint(
                    painter: _PanelGlowPainter(primary: scheme.primary, tertiary: scheme.tertiary),
                    child: Column(children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 14, 18, 4),
                        child: Row(children: [
                          Icon(Icons.dns_outlined, size: 20, color: scheme.primary),
                          const SizedBox(width: 8),
                          Text('${tr(context, 'servers')} ($count)',
                              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                        ]),
                      ),
                      Expanded(child: _ServerList(state: state, onPaste: () => _addFromClipboard(context), onScan: Platform.isAndroid && !isTv ? () => _scan(context) : null, onPhone: isTv ? () => _openPair(context) : null, onFree: () => _openFree(context))),
                    ]),
                  ),
                ),
              ),
            ]);
          }
          return Column(children: [
            _ConnectCard(state: state),
            Expanded(child: _ServerList(state: state, onPaste: () => _addFromClipboard(context), onScan: Platform.isAndroid && !isTv ? () => _scan(context) : null, onPhone: isTv ? () => _openPair(context) : null, onFree: () => _openFree(context))),
          ]);
        })),
      ),
    );
  }

  /// Television: the page that takes a link from a phone.
  void _openPair(BuildContext context) => Navigator.push(
        context,
        MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/TvPairPage'),
            builder: (_) => TvPairPage(onText: (c, text) => importTextAndAsk(c, state, text))),
      );

  void _openFree(BuildContext context) => Navigator.push(
        context,
        MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/FreeConnectionsPage'), builder: (_) => FreeConnectionsPage(state: state)),
      );

  /// Windows: files and pictures dropped on the window are added like the Add menu does.
  Widget _withDrop(BuildContext context, Widget child) {
    if (!isDesktop) return child;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): () => _addFromClipboard(context),
      },
      // (With a remote, the page is not itself a place for the focus to rest: the buttons are.)
      child: Focus(autofocus: !isTv, canRequestFocus: !isTv, child: _dropTarget(context, child)),
    );
  }

  Widget _dropTarget(BuildContext context, Widget child) {
    return DropTarget(
      onDragDone: (d) async {
        for (final f in d.files) {
          final bytes = await f.readAsBytes();
          if (!context.mounted) return;
          await _importDropped(context, f.path, bytes);
        }
      },
      child: child,
    );
  }

  Future<void> _importDropped(
      BuildContext context, String path, Uint8List bytes) async {
    final name = path.split(RegExp(r'[\\\\/]')).last;
    final lower = name.toLowerCase();
    const pictures = ['.png', '.jpg', '.jpeg', '.bmp', '.gif', '.webp'];
    if (pictures.any(lower.endsWith)) {
      final text = await decodeQr(bytes);
      if (!context.mounted) return;
      if (text == null) {
        toast(context, tr(context, 'qrNotFound'));
        return;
      }
      await _import(context, text);
      return;
    }
    await _importFile(context, name, bytes);
  }

  /// Adds [text]; a subscription whose provider gave no name gets one from the user.
  Future<void> _import(BuildContext context, String text) => importTextAndAsk(context, state, text);

  /// Windows: reads a QR code from a screenshot of the screen or an image on the clipboard
  /// (an image file goes through Add from file).
  Future<void> _qrFrom(BuildContext context, String source) async {
    Uint8List? bytes;
    if (source == 'screen') {
      // The window steps aside so the QR code on the screen is not covered by it.
      await windowManager.minimize();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      bytes = await captureScreen();
      await windowManager.restore();
      await windowManager.focus();
      if (bytes != null && context.mounted) {
        // The screenshot fills the screen; the user drags over the QR code to pick it.
        await windowManager.setFullScreen(true);
        try {
          if (context.mounted) bytes = await pickRegion(context, bytes);
        } finally {
          // Whatever happened in the picker, the window does not stay full screen.
          await windowManager.setFullScreen(false);
        }
        if (bytes == null) return;
      }
    }
    final text = bytes == null ? null : await decodeQr(bytes);
    if (!context.mounted) return;
    if (text == null) {
      toast(context, tr(context, 'qrNotFound'));
      return;
    }
    await _import(context, text);
  }

  Future<void> _addFromClipboard(BuildContext context) async {
    final t = S.of(context);
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final text = clip?.text?.trim() ?? '';
    final raw = Uint8List.fromList(utf8.encode(text));
    // (A plain slipnet:// link is a server to add, not a protected file.)
    if (text.isNotEmpty && isProtectedFile('clipboard.txt', raw) && !isPlainSlipnetLink(raw)) {
      if (context.mounted) {
        await _importProtected(context, raw, 'clipboard.txt');
      }
      return;
    }
    final usable = text.startsWith('http://') ||
        text.startsWith('https://') ||
        extractSubscriptionLinks(text).isNotEmpty;
    if (!usable) {
      // No usable text: on Windows the clipboard may hold a picture of a QR code.
      if (Platform.isWindows && text.isEmpty) {
        final image = await clipboardImage();
        final qr = image == null ? null : await decodeQr(image);
        if (!context.mounted) return;
        if (qr != null) {
          await _import(context, qr);
          return;
        }
        if (image != null) {
          toast(context, tr(context, 'qrNotFound'));
          return;
        }
      }
      if (context.mounted) toast(context, t.clipboardEmpty);
      return;
    }
    if (!context.mounted) return;
    await _import(context, text);
  }

  /// Reads a text file (share links, a base64 list or a subscription URL) or an image holding a QR
  /// code, and adds it.
  /// Password-protected exports (.slip, .npvs, .zsx ...) ask for the user's password first.
  Future<void> _addFromFile(BuildContext context) async {
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(withData: true);
    } on PlatformException catch (e) {
      // A file of a cloud app that is not on the phone has no path to read.
      if (!isPickedFileUnreadable(e)) rethrow;
      if (context.mounted) toast(context, S.of(context).unsupportedFile);
      return;
    }
    final file = picked?.files.single;
    final bytes = file?.bytes;
    if (file == null || bytes == null || !context.mounted) return;
    await _importDropped(context, file.name, bytes);
  }

  Future<void> _importFile(
      BuildContext context, String name, Uint8List bytes) async {
    if (!isProtectedFile(name, bytes) || isPlainSlipnetLink(bytes)) {
      await _import(context, utf8.decode(bytes, allowMalformed: true));
      return;
    }
    if (!context.mounted) return;
    await _importProtected(context, bytes, name);
  }

  /// Opens an encrypted export (from a file or the clipboard), asking for a password only if needed.
  Future<void> _importProtected(
      BuildContext context, Uint8List bytes, String name) async {
    final t = S.of(context);
    // Only ask for a password when the file really is locked with one.
    final kind = inspectProtected(bytes, name);
    if (kind == ProtectKind.unsupported) {
      toast(context, t.unsupportedFile);
      return;
    }
    String? text;
    var failed = false;
    try {
      final tables = await _loadTables();
      if (kind == ProtectKind.password) {
        if (!context.mounted) return;
        final wrong = tr(context, 'wrongPassword');
        // The password is tried inside the dialog: a wrong one is told under the field and it can be
        // typed again, instead of the dialog closing with an error.
        final entered = await showPrompt(
          context,
          icon: Icons.lock_outline,
          title: t.password,
          message: tr(context, 'lockedFileMsg', {'name': name}),
          label: t.password,
          secret: true,
          confirm: tr(context, 'unlockAction'),
          check: (password) async {
            try {
              text = await compute(_decrypt, (bytes, name, password, tables));
              return null;
            } catch (e) {
              if ('$e'.toLowerCase().contains('wrong pass')) return wrong;
              state.log('Could not open $name: $e');
              failed = true;
              return null;
            }
          },
        );
        if (entered == null) return;
      } else {
        text = await compute(_decrypt, (bytes, name, '', tables));
      }
    } catch (e) {
      // The raw error is for the log; the screen gets a plain sentence.
      state.log('Could not open $name: $e');
      failed = true;
    }
    if (!context.mounted) return;
    if (failed || text == null) {
      toast(context, tr(context, 'decryptFailed'));
      return;
    }
    await _import(context, text!);
  }

  Future<NpvTables> _loadTables() async {
    Future<Uint8List> load(String n) async =>
        (await rootBundle.load('assets/npvs/$n')).buffer.asUint8List();
    return NpvTables(
        await load('tyboxes.bin'),
        await load('mbl.bin'),
        await load('tboxes_last.bin'),
        await load('tboxes_last_v2.bin'),
        await load('xor.bin'),
        gen2Z: await load('gen2_tables.bin.z'),
        crypt5Json: await load('crypt5-keys.json'));
  }

  Future<void> _scan(BuildContext context) async {
    final value = await Navigator.push<String>(
      context,
      MaterialPageRoute(settings: const RouteSettings(name: '/ScanPage'), builder: (_) => const ScanPage()),
    );
    if (value != null && context.mounted) await _import(context, value);
  }
}

String _decrypt((Uint8List, String, String, NpvTables?) a) =>
    decryptProtected(a.$1, a.$2, a.$3, tables: a.$4);

/// Asks before something is deleted, unless confirmation is turned off in Settings.
Future<bool> confirmDeletion(BuildContext context, AppState state) async {
  if (!state.confirmDelete) return true;
  final t = S.of(context);
  return showConfirm(context,
      title: t.deleteQuestion,
      message: t.deleteWarning,
      icon: Icons.delete_outline,
      confirm: t.delete,
      cancel: t.cancel,
      destructive: true);
}
/// "12 days left · 3.2 GB of 50 GB used"; unlimited parts say so.
String subscriptionLine(S t, SubInfo info) {
  String time;
  if (info.unlimitedTime) {
    time = t.unlimitedTime;
  } else {
    final left = DateTime.fromMillisecondsSinceEpoch(info.expire * 1000)
        .difference(DateTime.now());
    if (left.inMinutes <= 0) {
      time = t.expired;
    } else if (left.inDays >= 1) {
      time = t.daysLeft(left.inDays);
    } else if (left.inHours >= 1) {
      time = t.hoursLeft(left.inHours);
    } else {
      time = t.minutesLeft(left.inMinutes);
    }
  }
  final String data;
  if (info.unlimitedData) {
    data = info.used > 0
        ? '${t.usedUnlimited(_bytes(info.used))} · ${t.unlimitedData}'
        : t.unlimitedData;
  } else {
    data = t.usedOf(_bytes(info.used), _bytes(info.total));
  }
  return '$time · $data';
}

class _MenuRow extends StatelessWidget {
  const _MenuRow(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Row(children: [
        Icon(icon),
        const SizedBox(width: 12),
        Flexible(child: Text(label))
      ]);
}

/// The "Real delay" row of a menu. It is dimmed while the delay cannot be taken (a connection is up) and follows the
/// connection while the menu is open, so it wakes up when a disconnect ends; the item itself is never switched off,
/// because a menu keeps the state it had when it was opened. A tap that cannot be served says why.
class _RealDelayRow extends StatelessWidget {
  const _RealDelayRow({required this.state, required this.label, required this.can});

  final AppState state;
  final String label;
  final bool Function() can;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: state,
        builder: (_, __) => Opacity(opacity: can() ? 1 : 0.38, child: _MenuRow(Icons.speed, label)),
      );
}

class _ConnectCard extends StatelessWidget {
  const _ConnectCard({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final status = state.vpn.status;
    final (label, color) = switch (status) {
      VpnStatus.started => (t.connected, Colors.green),
      VpnStatus.starting => (t.connecting, Colors.orange),
      VpnStatus.stopping => (t.disconnecting, Colors.orange),
      VpnStatus.error => (t.connectionError, scheme.error),
      VpnStatus.stopped => (t.disconnected, scheme.outline),
    };
    final selected = state.selected;
    // A picked server shows its own ping; automatic mode shows the one it would use.
    final shown = selected ?? state.autoPick;
    final serverLabel = shown?.name ?? t.autoFastest;
    final ping = state.connected && state.liveDelay != null
        ? state.liveDelay
        : shown?.latencyMs;

    // No server at all (and none being fetched): the page shows the ways to add one, so the card keeps
    // to the button and the status; the server and the traffic have nothing to say yet.
    final empty = state.noServers;
    // Idle is not grey: the app's own colour tints the card, as the green does when connected.
    final accent = status == VpnStatus.stopped ? scheme.primary : color;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 400),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [accent.withValues(alpha: 0.16), accent.withValues(alpha: 0)],
        ),
      ),
      child: Padding(
      padding: EdgeInsets.fromLTRB(16,
          isDesktop ? 100 : (isTv ? 24 : MediaQuery.paddingOf(context).top + kToolbarHeight + 8), 16, 12),
      child: Column(
        children: [
          _PowerButton(
              color: accent,
              busy: state.transitioning,
              on: status == VpnStatus.started,
              onTap: status == VpnStatus.stopping ? null : state.toggle),
          SizedBox(height: isDesktop || isTv ? 10 : 22),
          // The status sits on a frosted-glass pill: what is behind it (the rings) is blurred.
          ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 3, sigmaY: 3),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 400),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  color: color.withValues(alpha: 0.06),
                  border: Border.all(color: color.withValues(alpha: 0.28)),
                ),
                // A screen reader says it again whenever the state changes (connecting, connected ...).
                child: Semantics(
                  container: true,
                  liveRegion: true,
                  label: tr(context, 'a11yStatusLine', {'status': label}),
                  excludeSemantics: true,
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 250),
                    child: Text(label,
                        key: ValueKey(label),
                        style: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(color: color, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
          ),
          // A connection that failed: the reason in a few words, right under the status.
          if (status == VpnStatus.error && (state.vpn.error ?? '').isNotEmpty && state.vpn.error != 'revoked')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Semantics(
                liveRegion: true,
                child: Text(
                    errorHintKey(state.vpn.error) == null ? shortReason(state.vpn.error) : tr(context, errorHintKey(state.vpn.error)!),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: scheme.error, fontSize: 13)),
              ),
            ),
          if (!state.connected && state.standbyUp)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(tr(context, 'keepProxyUp', {'port': state.net.proxyPort}),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
            ),
          // Windows: a warning about a subscription that is running out (the phone uses a
          // notification instead).
          if (state.alertText != null)
            Semantics(
              liveRegion: true,
              child: Card(
                // As far from the status above as from the server card below (8 here and 8 under it).
                margin: const EdgeInsets.only(top: 16, bottom: 8),
                color: scheme.tertiaryContainer,
                child: ListTile(
                  dense: true,
                  leading: const ExcludeSemantics(child: Icon(Icons.warning_amber)),
                  title: Text(state.alertText!),
                  trailing: IconButton(
                    tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                    icon: const Icon(Icons.close),
                    onPressed: state.dismissAlert,
                  ),
                ),
              ),
            ),
          if (!empty) ...[
          const SizedBox(height: 8),
          Semantics(
            button: shown != null,
            hint: shown == null ? null : tr(context, 'a11yLocate'),
            child: GestureDetector(
            onTap: shown == null ? null : () => state.locate(shown),
            child: MouseRegion(
            cursor: shown == null ? MouseCursor.defer : SystemMouseCursors.click,
            child: AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                  color: state.connected
                      ? color.withValues(alpha: 0.6)
                      : accent.withValues(alpha: 0.35)),
            ),
            child: Column(children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 200),
                      child: FlagName(
                        serverLabel,
                        key: ValueKey(serverLabel),
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                  if (ping != null) ...[
                    const SizedBox(width: 8),
                    _PingChip(ping: ping, t: t),
                  ],
                ],
              ),
              if (shown != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '${selected == null ? '${t.autoFastest} · ' : ''}'
                    '${ltr('${shown.label} · ${shown.maskedAddress}')}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
                  ),
                ),
            ]),
          )))),
          ],
          if (!empty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: ValueListenableBuilder<Traffic>(
              valueListenable: state.traffic,
              builder: (context, tr, _) {
                // The numbers are shown while the proxy that is kept up with no connection (always-on) carries traffic too.
                final on = state.connected || state.standbyUp;
                return Row(
                  children: [
                    Expanded(
                        child: _TrafficBox(
                            icon: Icons.arrow_downward,
                            color: Colors.green,
                            label: t.downloadLabel,
                            active: on,
                            speed: on ? _rate(tr.down) : '-',
                            total: on ? _bytes(tr.downTotal) : '-',
                            history: on && state.showSpeedGraph ? List.of(state.downHistory) : const [])),
                    const SizedBox(width: 12),
                    Expanded(
                        child: _TrafficBox(
                            icon: Icons.arrow_upward,
                            color: Colors.blue,
                            label: t.uploadLabel,
                            active: on,
                            speed: on ? _rate(tr.up) : '-',
                            total: on ? _bytes(tr.upTotal) : '-',
                            history: on && state.showSpeedGraph ? List.of(state.upHistory) : const [])),
                  ],
                );
              },
            ),
          ),
          // On the desktop the tunnel switch sits here; on the phone it is in Settings.
          if (isDesktop)
            SwitchOption(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              value: state.net.tun,
              onChanged: state.transitioning
                  ? null
                  : (v) => state.updateNet((o) => o.tun = v),
              title: Text(tr(context, 'tunShort')),
              subtitle: Text(state.net.tun
                  ? tr(context, Platform.isWindows ? 'tunOnNote' : 'tunPasswordNote')
                  : tr(context, 'proxyNote', {'port': state.net.proxyPort})),
            ),
        ],
      ),
    ));
  }
}

/// The big round connect button: glows while connected and gives a little on press.
class _PowerButton extends StatefulWidget {
  const _PowerButton(
      {required this.color,
      required this.busy,
      required this.on,
      required this.onTap});

  final Color color;
  final bool busy;
  final bool on;
  final VoidCallback? onTap;

  @override
  State<_PowerButton> createState() => _PowerButtonState();
}

class _PowerButtonState extends State<_PowerButton> with SingleTickerProviderStateMixin {
  bool _down = false;
  bool _focused = false;

  /// The focus of this button. On a television it is asked for once the page is drawn: the page's own
  /// focus can take it first when only "autofocus" is used, and then the arrows start from the whole page.
  final _node = FocusNode(debugLabel: 'power');

  // The time that moves the rings around the button, in seconds. It only runs while connected
  // (and only ticks when the app is in front); it carries on from where it stopped.
  final _time = ValueNotifier<double>(0);
  late final Ticker _ticker;
  double _base = 0;

  @override
  void initState() {
    super.initState();
    // The rings drift slowly, so thirty updates a second look the same as sixty and cost half.
    _ticker = createTicker((elapsed) {
      final t = _base + elapsed.inMicroseconds / 1e6;
      if (t - _time.value >= 1 / 31) _time.value = t;
    });
    if (isTv) WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _node.requestFocus() : null);
  }

  /// The system setting "remove animations" (also used by people who get dizzy from motion).
  bool get _still => MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_PowerButton old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    final move = widget.on && !_still;
    if (move && !_ticker.isActive) {
      _ticker.start();
    } else if (!move && _ticker.isActive) {
      _ticker.stop();
      _base = _time.value;
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _time.dispose();
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    // A remote control (Android TV) or the keyboard moves focus here and presses with OK / Enter.
    return Focus(
      // On a television the remote starts here: OK connects, and the arrows go on to the list.
      focusNode: _node,
      onFocusChange: (v) => setState(() => _focused = v),
      onKeyEvent: (_, event) {
        final key = event.logicalKey;
        if (event is KeyDownEvent &&
            (key == LogicalKeyboardKey.select ||
                key == LogicalKeyboardKey.enter ||
                key == LogicalKeyboardKey.numpadEnter ||
                key == LogicalKeyboardKey.space ||
                key == LogicalKeyboardKey.gameButtonA)) {
          widget.onTap?.call();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      // The rings are painted around the button without taking any room.
      child: SizedBox(
        width: 128,
        height: 128,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            Positioned(
              left: -176,
              top: -176,
              width: 480,
              height: 480,
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                      painter: _RingsPainter(
                          color: color, on: widget.on, time: _time, gap: isDesktop ? 14.3 : 27)),
                ),
              ),
            ),
            _button(color),
          ],
        ),
      ),
    );
  }

  Widget _button(Color color) {
    // A screen reader says what the button does, not only that it is a button.
    return Semantics(
      button: true,
      enabled: widget.onTap != null,
      label: tr(context, widget.on ? 'a11yDisconnect' : 'a11yConnect'),
      onTap: widget.onTap,
      excludeSemantics: true,
      child: _buttonBody(color),
    );
  }

  Widget _buttonBody(Color color) {
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapCancel: () => setState(() => _down = false),
      onTapUp: (_) => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.94 : 1,
        duration: const Duration(milliseconds: 120),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOutCubic,
          width: 128,
          height: 128,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color.withValues(alpha: widget.on ? 0.22 : 0.12),
            border: Border.all(
                color: _focused ? Theme.of(context).colorScheme.onSurface : color,
                width: _focused ? 8 : 4),
            boxShadow: [
              BoxShadow(
                color: color.withValues(alpha: widget.on ? 0.35 : 0.18),
                blurRadius: widget.on ? 28 : 18,
                spreadRadius: widget.on ? 4 : 1,
              ),
            ]
          ),
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 250),
            transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: ScaleTransition(scale: anim, child: child)),
            child: widget.busy
                ? Padding(
                    key: const ValueKey('busy'),
                    padding: const EdgeInsets.all(44),
                    child: CircularProgressIndicator(color: color))
                : Icon(Icons.power_settings_new,
                    key: const ValueKey('icon'), size: 60, color: color),
          ),
        ),
      ),
    );
  }
}

/// Two large, very faint glows in opposite corners of the desktop server panel.
class _PanelGlowPainter extends CustomPainter {
  const _PanelGlowPainter({required this.primary, required this.tertiary});

  final Color primary;
  final Color tertiary;

  @override
  void paint(Canvas canvas, Size size) {
    void glow(Offset center, double radius, Color color, double alpha) {
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(colors: [color.withValues(alpha: alpha), color.withValues(alpha: 0)])
              .createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }

    glow(Offset(size.width * 0.92, size.height * 0.04), size.shortestSide * 0.7, primary, 0.10);
    glow(Offset(size.width * 0.05, size.height * 0.98), size.shortestSide * 0.6, tertiary, 0.09);
  }

  @override
  bool shouldRepaint(_PanelGlowPainter old) => old.primary != primary || old.tertiary != tertiary;
}

/// Thin contour lines around the connect button, like ripples on water: the inner one is nearly
/// round and crisp, and each one further out is fainter and more wobbly. While connected the shapes
/// drift very slowly and unevenly (every wave of every line has its own random speed), so they
/// never repeat and never stand still. Disconnected, they rest, fainter.
class _RingsPainter extends CustomPainter {
  _RingsPainter(
      {required this.color, required this.on, required ValueListenable<double> time, required this.gap})
      : _time = time,
        super(repaint: time);

  final Color color;
  final bool on;
  final ValueListenable<double> _time;

  /// Pixels between two lines: the phone has the room for more than the desktop card.
  final double gap;

  static const _rings = 6;
  static const _waves = 4; // wobbles with 2, 3, 4 and 5 bumps around the circle

  // Random, but the same every time: where each wave starts and how slowly it drifts.
  static List<List<double>> _table(int seed, double lo, double hi) {
    final r = Random(seed);
    return [
      for (var i = 0; i < _rings; i++) [for (var j = 0; j < _waves; j++) lo + r.nextDouble() * (hi - lo)],
    ];
  }

  static final _phase = _table(11, 0, 2 * pi);
  static final _speed = _table(23, -0.55, 0.55); // radians per second, both directions

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final t = _time.value;
    final k = on ? 1.0 : 0.55;

    // a soft halo behind the lines
    canvas.drawCircle(
      c,
      180,
      Paint()
        ..shader = RadialGradient(colors: [
          color.withValues(alpha: 0.09 * k),
          color.withValues(alpha: 0),
        ]).createShader(Rect.fromCircle(center: c, radius: 180)),
    );

    final line = Paint()..style = PaintingStyle.stroke;
    for (var i = 0; i < _rings; i++) {
      final f = i / (_rings - 1); // 0 = the line next to the button, 1 = the outermost
      final base = 74.0 + gap * i;
      // the further out, the more it wobbles; the wobble itself swells and eases slowly
      // how far the line strays from a circle, in pixels: a little for the first, more further out
      final stray = (1.5 + 2.4 * i) * (0.75 + 0.25 * sin(t * 0.45 + i * 2.1));
      final breath = 1 + 0.014 * sin(t * 0.8 + i * 1.3);
      final path = Path();
      const steps = 96;
      for (var s = 0; s <= steps; s++) {
        final a = 2 * pi * s / steps;
        var n = 0.0;
        for (var j = 0; j < _waves; j++) {
          n += sin((j + 2) * a + _phase[i][j] + _speed[i][j] * t) / (j + 1.5);
        }
        final r = base * breath + stray * n;
        final x = c.dx + r * cos(a);
        final y = c.dy + r * sin(a);
        s == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
      }
      path.close();
      line
        ..strokeWidth = i == 0 ? 1.5 : 0.9
        ..color = color.withValues(alpha: (i == 0 ? 0.44 : 0.34 * (1 - 0.8 * f) + 0.05) * k);
      canvas.drawPath(path, line);
    }
  }

  @override
  bool shouldRepaint(_RingsPainter old) => old.color != color || old.on != on;
}
class _PingChip extends StatelessWidget {
  const _PingChip({required this.ping, required this.t});

  final int ping;
  final S t;

  @override
  Widget build(BuildContext context) {
    final color = ping < 0 ? Colors.red : _latencyColor(ping);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(ping < 0 ? t.timeout : '$ping ms',
          style: TextStyle(
              color: color, fontWeight: FontWeight.w600, fontSize: 12)),
    );
  }
}

class _TrafficBox extends StatelessWidget {
  const _TrafficBox(
      {required this.icon,
      required this.color,
      required this.label,
      required this.active,
      required this.speed,
      required this.total,
      this.history = const []});

  final IconData icon;
  final Color color;
  final String label;
  final bool active;
  final String speed;
  final String total;

  /// The last seconds of this direction's speed, drawn as a small line in the corner (empty: nothing).
  final List<int> history;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = S.of(context);
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: tr(context, 'a11yTraffic', {'label': label, 'speed': speed, 'total': total}),
      child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Stack(fit: StackFit.passthrough, children: [
      if (history.length > 1)
        PositionedDirectional(
          // Its foot is near the line of the totals, and it keeps a little apart from the words on the left.
          top: 8,
          end: 2,
          width: 54,
          height: 38,
          child: ExcludeSemantics(
            child: IgnorePointer(
              child: CustomPaint(key: ValueKey('spark-$label'), painter: _SparkPainter(history, color)),
            ),
          ),
        ),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon,
                size: 16, color: active ? color : scheme.onSurfaceVariant),
            const SizedBox(width: 4),
            Text(label,
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
          ]),
          const SizedBox(height: 2),
          Text(speed,
              textDirection: TextDirection.ltr,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: active ? null : scheme.onSurfaceVariant)),
          Text('${t.sessionLabel}: ${ltr(total)}',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11)),
        ],
      ),
      ]),
    ));
  }
}

/// The last seconds of a speed as a thin line with a faint fill under it, scaled to its own highest point (at least 1 KB/s, so
/// a quiet line stays low instead of filling the box).
class _SparkPainter extends CustomPainter {
  const _SparkPainter(this.values, this.color);

  final List<int> values;
  final Color color;

  static const _most = 40;

  @override
  void paint(Canvas canvas, Size size) {
    final v = values.length > _most ? values.sublist(values.length - _most) : values;
    if (v.length < 2) return;
    var top = 1024;
    for (final x in v) {
      if (x > top) top = x;
    }
    final dx = size.width / (_most - 1);
    final x0 = size.width - dx * (v.length - 1);
    final line = Path();
    for (var i = 0; i < v.length; i++) {
      final p = Offset(x0 + dx * i, size.height - 2 - (size.height - 4) * (v[i] / top));
      i == 0 ? line.moveTo(p.dx, p.dy) : line.lineTo(p.dx, p.dy);
    }
    final fill = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(x0, size.height)
      ..close();
    canvas.drawPath(fill, Paint()..color = color.withValues(alpha: 0.14));
    canvas.drawPath(
        line,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round
          ..color = color.withValues(alpha: 0.85));
  }

  @override
  bool shouldRepaint(_SparkPainter old) => old.color != color || !listEquals(old.values, values);
}

/// One row of the flat server list: a group header, one of its configs, or its empty note.
/// Rows are worked out per index from the group sizes, so even a list of thousands of
/// configs costs nothing until a row scrolls into view.
class _Row {
  const _Row(this.group, {this.config, this.empty = false, this.last = false});

  final ServerGroup group;
  final ProxyConfig? config;
  final bool empty;
  final bool last;
}

class _ServerList extends StatefulWidget {
  const _ServerList({required this.state, required this.onPaste, required this.onScan, this.onPhone, required this.onFree});

  final AppState state;

  /// The ways to add a first server, offered when there is none: paste, scan a code (the phone), free ones.
  final VoidCallback onPaste;
  final VoidCallback? onScan;

  /// Television: add from a phone (there is no camera to scan with).
  final VoidCallback? onPhone;
  final VoidCallback onFree;

  @override
  State<_ServerList> createState() => _ServerListState();
}

class _ServerListState extends State<_ServerList> {
  final _open = <String>{};
  final _scroll = ScrollController();
  final _flashKey = GlobalKey();
  ProxyConfig? _flash;
  Timer? _flashTimer;
  var _scrollTo = false;

  /// The servers picked for an action on several (long press starts it).
  final _picked = Set<ProxyConfig>.identity();
  bool get _selecting => _picked.isNotEmpty;

  AppState get state => widget.state;

  /// How far (in pixels) the list has been pulled past its top in the drag that is going on.
  var _pulled = 0.0;

  /// The pull to update is not felt until the list has been pulled a good way: a short pull at the top (the end of a scroll back up)
  /// does nothing, and a long one starts it.
  bool _deliberatePull(ScrollNotification n) {
    if (n.depth != 0) return false;
    if (n is ScrollStartNotification) _pulled = 0;
    if (n is OverscrollNotification) {
      if (n.overscroll < 0) _pulled -= n.overscroll;
      return _pulled >= 110;
    }
    return true;
  }

  void _pick(ProxyConfig c) => setState(() {
        if (!_picked.remove(c)) _picked.add(c);
      });

  /// Every server of the groups that are open, or none when they all are picked already.
  void _pickAll(List<ServerGroup> groups) => setState(() {
        final all = [
          for (final g in groups)
            if (_open.contains(g.id)) ...g.configs
        ];
        if (all.every(_picked.contains)) {
          _picked.clear();
        } else {
          _picked.addAll(all);
        }
      });

  /// The picked servers with the group each is in.
  List<({ServerGroup group, ProxyConfig config})> _pickedItems() => [
        for (final g in state.groups)
          for (final c in g.configs)
            if (_picked.contains(c)) (group: g, config: c)
      ];

  /// The tile of a server, that can be swiped: to the end deletes it (with Undo), to the start shares it.
  Widget _swipeable(ServerGroup g, ProxyConfig c, bool locked) {
    final tile = _ConfigTile(
        state: state,
        group: g,
        config: c,
        locked: locked,
        flash: identical(c, _flash),
        selecting: _selecting,
        checked: _picked.contains(c),
        onPick: () => _pick(c));
    // The server in use cannot be deleted while connected, and a screen reader has the menu.
    if (_selecting || (locked && identical(state.selected, c))) return tile;
    final scheme = Theme.of(context).colorScheme;
    Widget back(IconData icon, Color color, Color on, AlignmentGeometry align) => Container(
        color: color, alignment: align, padding: const EdgeInsets.symmetric(horizontal: 20), child: Icon(icon, color: on));
    return Dismissible(
      key: ValueKey('swipe-${g.id}-${c.link}'),
      background: back(Icons.share, scheme.secondaryContainer, scheme.onSecondaryContainer, AlignmentDirectional.centerStart),
      secondaryBackground:
          back(Icons.delete_outline, scheme.errorContainer, scheme.onErrorContainer, AlignmentDirectional.centerEnd),
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.startToEnd) {
          showShareSheet(context, text: c.link, copyLabel: S.of(context).copyConfig);
          return false;
        }
        return true;
      },
      onDismissed: (_) => _removeWithUndo(context, state, [(group: g, config: c)]),
      child: tile,
    );
  }

  @override
  void initState() {
    super.initState();
    state.locateTick.addListener(_locate);
  }

  @override
  void dispose() {
    state.locateTick.removeListener(_locate);
    _flashTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Opens the dropdown that holds the server, scrolls to it and tints it for a few seconds.
  void _locate() {
    final target = state.locateTarget;
    if (target == null) return;
    final group =
        state.groups.where((g) => g.configs.any((c) => identical(c, target))).firstOrNull;
    if (group == null) return;
    _flashTimer?.cancel();
    setState(() {
      _open.add(group.id);
      _flash = target;
      _scrollTo = true;
    });
    _flashTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _flash = null);
    });
  }

  void _toggle(ServerGroup g) => setState(() {
        if (!_open.remove(g.id)) _open.add(g.id);
      });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final locked = state.vpn.status != VpnStatus.stopped &&
        state.vpn.status != VpnStatus.error;
    // No server at all (and none being fetched): the ways to add one, not an empty list.
    if (state.noServers) {
      return _EmptyServers(onPaste: widget.onPaste, onScan: widget.onScan, onPhone: widget.onPhone, onFree: widget.onFree);
    }
    // What was picked and is gone (deleted, or the list was updated) is not picked any more.
    if (_picked.isNotEmpty) {
      final present = Set<ProxyConfig>.identity()..addAll(state.all);
      _picked.removeWhere((c) => !present.contains(c));
    }
    // Each visible group takes its header row plus, when open, its configs (or one note).
    final groups = [
      for (final g in state.groups)
        if (g.kind != GroupKind.manual || g.configs.isNotEmpty) g
    ];
    final starts = <int>[];
    var count = 0;
    for (final g in groups) {
      starts.add(count);
      count += 1 +
          (_open.contains(g.id)
              ? (g.configs.isEmpty ? 1 : g.configs.length)
              : 0);
    }
    _Row rowAt(int i) {
      var s = starts.length - 1;
      while (starts[s] > i) {
        s--;
      }
      final g = groups[s];
      final local = i - starts[s];
      if (local == 0) return _Row(g);
      if (g.configs.isEmpty) return _Row(g, empty: true, last: true);
      return _Row(g,
          config: g.configs[local - 1], last: local == g.configs.length);
    }

    if (_scrollTo && _flash != null) {
      _scrollTo = false;
      var index = -1;
      for (var s = 0; s < groups.length && index < 0; s++) {
        final at = groups[s].configs.indexWhere((c) => identical(c, _flash));
        if (at >= 0) index = starts[s] + 1 + at;
      }
      if (index >= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted || !_scroll.hasClients) return;
          // Rows are about this tall; the exact position is fixed once the row exists.
          await _scroll.animateTo(
              (index * 72.0 - 120).clamp(0, _scroll.position.maxScrollExtent),
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeOut);
          final box = _flashKey.currentContext;
          if (!mounted) return;
          if (box != null && box.mounted) {
            await Scrollable.ensureVisible(box,
                alignment: 0.3, duration: const Duration(milliseconds: 250));
          }
        });
      }
    }

    const radius = Radius.circular(18);
    // No hover hints in the rows (a screen reader still gets their text): a hint that opens while its row
    // is being taken out of the list (the list changes under the pointer after a test or an update) makes
    // the framework fail with a null check in the tooltip's overlay.
    final reorderable = TooltipVisibility(visible: false, child: ReorderableListView.builder(
      scrollController: _scroll,
      // So that a list that fits the screen can still be pulled down (to update the subscriptions).
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.only(top: 4, bottom: 24),
      buildDefaultDragHandles: false,
      itemCount: count,
      // Only a group title can be picked up; it lands before or after the group it is dropped on.
      onReorder: (from, to) {
        if (to > from) to--;
        final moved = rowAt(from);
        if (moved.config != null || moved.empty || to == from) return;
        final target = rowAt(to).group;
        if (identical(target, moved.group)) return;
        state.moveGroup(moved.group, target, after: to > from);
      },
      itemBuilder: (context, i) {
        final row = rowAt(i);
        final g = row.group;
        final open = _open.contains(g.id);
        final header = row.config == null && !row.empty;
        final Widget child;
        if (header) {
          final at = groups.indexOf(g);
          child = Column(mainAxisSize: MainAxisSize.min, children: [
            _GroupHeader(
                state: state,
                group: g,
                open: open,
                onToggle: () => _toggle(g),
                onMoveUp: at > 0 ? () => state.moveGroup(g, groups[at - 1], after: false) : null,
                onMoveDown: at < groups.length - 1
                    ? () => state.moveGroup(g, groups[at + 1], after: true)
                    : null),
          ]);
        } else {
          child = Column(mainAxisSize: MainAxisSize.min, children: [
            Divider(height: 1, color: scheme.outlineVariant),
            if (row.config != null)
              KeyedSubtree(
                  key: identical(row.config, _flash) ? _flashKey : null,
                  child: _swipeable(g, row.config!, locked))
            else
              Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(S.of(context).emptyGroup)),
          ]);
        }
        final key = ValueKey(header
            ? 'h-${g.id}'
            : row.config != null
                ? 'c-${g.id}-${row.config!.link}'
                : 'e-${g.id}');
        final item = Padding(
          key: key,
          padding: EdgeInsets.fromLTRB(
              12, header ? 6 : 0, 12, (header && !open) || row.last ? 6 : 0),
          child: ClipRRect(
            borderRadius: BorderRadius.vertical(
              top: header ? radius : Radius.zero,
              bottom: (header && !open) || row.last ? radius : Radius.zero,
            ),
            // On the pure black theme the usual tile colour (almost black) cannot be told from the background, so the tiles
            // take the colour of the speed cards under the connect button, which stands out well.
            child: ColoredBox(
                color: scheme.surface == Colors.black ? scheme.surfaceContainerHigh : scheme.surfaceContainerLow,
                child: child),
          ),
        );
        return header
            ? ReorderableDelayedDragStartListener(
                key: key, index: i, child: item)
            : item;
      },
    ));
    // Pulling the list down updates the subscriptions (when there are any), as in most lists that come from a server.
    final list = state.subscriptions.isEmpty
        ? reorderable
        : RefreshIndicator(
            key: const ValueKey('pull-to-update'),
            notificationPredicate: _deliberatePull,
            onRefresh: state.updateAllSubscriptions,
            child: reorderable);
    // Above the list only while servers are picked: what can be done with them.
    return Column(children: [
      if (_selecting)
        _SelectionBar(
            state: state,
            count: _picked.length,
            onClose: () => setState(_picked.clear),
            onAll: () => _pickAll(groups),
            items: _pickedItems,
            after: () => setState(_picked.clear)),
      Expanded(child: list),
    ]);
  }
}

/// Takes servers out and says so, with a button that puts them back.
void _removeWithUndo(BuildContext context, AppState state, List<({ServerGroup group, ProxyConfig config})> items) {
  final removed = state.removeConfigs(items);
  if (removed.isEmpty) return;
  toast(context, tr(context, 'removedN', {'n': removed.length}),
      actionLabel: tr(context, 'undoAction'), onAction: () => state.restoreConfigs(removed));
}

/// What to do when there is no server: three ways to get one.
class _EmptyServers extends StatelessWidget {
  const _EmptyServers({required this.onPaste, required this.onScan, this.onPhone, required this.onFree});

  final VoidCallback onPaste;
  final VoidCallback? onScan;
  final VoidCallback? onPhone;
  final VoidCallback onFree;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = S.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.dns_outlined, size: 64, color: scheme.primary),
            const SizedBox(height: 16),
            Text(tr(context, 'emptyTitle'), style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(tr(context, 'emptyBody'), textAlign: TextAlign.center),
            const SizedBox(height: 24),
            // A television: a phone sends the link, which is the way that works there, so it comes first.
            if (onPhone != null) ...[
              FilledButton.icon(
                  autofocus: true,
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
                  onPressed: onPhone,
                  icon: const Icon(Icons.phone_android),
                  label: Text(tr(context, 'tvPairTitle'))),
              const SizedBox(height: 12),
            ],
            FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: onPaste,
                icon: const Icon(Icons.content_paste),
                label: Text(t.addFromClipboard)),
            if (onScan != null) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                  onPressed: onScan,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: Text(t.scanQr)),
            ],
            const SizedBox(height: 12),
            OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: onFree,
                icon: const Icon(Icons.volunteer_activism_outlined),
                label: Text(tr(context, 'freeConnections'))),
          ]),
        ),
      ),
    );
  }
}

/// Above the list while servers are picked: how many, and what can be done with them.
class _SelectionBar extends StatelessWidget {
  const _SelectionBar(
      {required this.state, required this.count, required this.onClose, required this.onAll, required this.items, required this.after});

  final AppState state;
  final int count;
  final VoidCallback onClose;
  final VoidCallback onAll;
  final List<({ServerGroup group, ProxyConfig config})> Function() items;

  /// Called when an action is done (the picking ends).
  final VoidCallback after;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.secondaryContainer,
      child: Row(children: [
        IconButton(tooltip: MaterialLocalizations.of(context).closeButtonTooltip, icon: const Icon(Icons.close), onPressed: onClose),
        Expanded(
          child: Text(tr(context, 'selectedN', {'n': count}),
              style: Theme.of(context).textTheme.titleSmall?.copyWith(color: scheme.onSecondaryContainer)),
        ),
        IconButton(tooltip: tr(context, 'selectAllRows'), icon: const Icon(Icons.select_all), onPressed: onAll),
        IconButton(
          tooltip: S.of(context).tcping,
          icon: const Icon(Icons.network_check),
          onPressed: () {
            for (final it in items()) {
              if (!it.config.isOpenVpn) state.testOne(it.config, real: false);
            }
            after();
          },
        ),
        IconButton(
          tooltip: tr(context, 'selectCopyLinks'),
          icon: const Icon(Icons.copy),
          onPressed: () async {
            final done = await copyToClipboard(items().map((e) => e.config.link).join('\n'));
            if (context.mounted) {
              toast(context, done ? S.of(context).copied : tr(context, 'copyTooBig'),
                  kind: done ? ToastKind.ok : ToastKind.error);
            }
            after();
          },
        ),
        IconButton(
          tooltip: tr(context, 'selectSave'),
          icon: const Icon(Icons.playlist_add),
          onPressed: () async {
            final links = items().map((e) => e.config.link).join('\n');
            await state.importText(links);
            if (context.mounted) toast(context, tr(context, 'savedN', {'n': count}), kind: ToastKind.ok);
            after();
          },
        ),
        IconButton(
          tooltip: S.of(context).delete,
          icon: const Icon(Icons.delete_outline),
          onPressed: () {
            // The server in use is not deleted while connected.
            final locked = state.vpn.status != VpnStatus.stopped && state.vpn.status != VpnStatus.error;
            _removeWithUndo(context, state, [
              for (final it in items())
                if (!(locked && identical(state.selected, it.config))) it
            ]);
            after();
          },
        ),
      ]),
    );
  }
}

/// Under the title of a group while it is being tested: how far (a bar split by what the tests found: green for the
/// servers that answered, red for the ones that did not, the rest still to do), the counts, and a way to stop.
class _TestProgress extends StatelessWidget {
  const _TestProgress({required this.state, required this.group});

  final AppState state;
  final ServerGroup group;

  @override
  Widget build(BuildContext context) {
    final test = state.tests[group.id];
    if (test == null || !test.running) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ok = dark ? const Color(0xFF7FD38A) : const Color(0xFF1F7A3A);
    final bad = dark ? const Color(0xFFFFB4AB) : const Color(0xFFBA1A1A);
    final total = test.total;
    final answered = test.alive.clamp(0, total);
    final failed = (test.done - test.alive).clamp(0, total - answered);
    final left = (total - answered - failed).clamp(0, total);
    final small = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);
    // Inside the tile of the group, under its name and what it shows there.
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 8, end: 4),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Semantics(
          label: tr(context, 'listTesting', {'done': test.done, 'total': total}),
          excludeSemantics: true,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: SizedBox(
              height: 6,
              child: total <= 0
                  ? LinearProgressIndicator(minHeight: 6, backgroundColor: scheme.surfaceContainerHighest)
                  : ColoredBox(
                      color: scheme.surfaceContainerHighest,
                      child: Row(children: [
                        if (answered > 0) Expanded(flex: answered, child: ColoredBox(key: const ValueKey('test-bar-ok'), color: ok)),
                        if (failed > 0) Expanded(flex: failed, child: ColoredBox(key: const ValueKey('test-bar-bad'), color: bad)),
                        if (left > 0) Expanded(flex: left, child: const SizedBox.shrink()),
                      ]),
                    ),
            ),
          ),
        ),
        Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text.rich(
                TextSpan(style: small, children: [
                  TextSpan(text: tr(context, 'listTestOk', {'n': answered}), style: TextStyle(color: ok)),
                  const TextSpan(text: ' · '),
                  TextSpan(text: tr(context, 'listTestBad', {'n': failed}), style: TextStyle(color: bad)),
                  const TextSpan(text: ' · '),
                  TextSpan(text: tr(context, 'listTestLeft', {'n': left})),
                ]),
              ),
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).cancelButtonLabel,
            icon: const Icon(Icons.stop_circle_outlined),
            color: scheme.primary,
            iconSize: 22,
            visualDensity: VisualDensity.compact,
            onPressed: () async {
              final remove = await _askUntested(context);
              if (remove != null) state.cancelPing(group, removeUntested: remove);
            },
          ),
        ]),
      ]),
    );
  }
}
/// Real delay can drop the configs that do not answer; null = cancelled. Asked in a sheet at the bottom, where the
/// thumb is. It is asked every time; with "Remember my choice" the next one starts with the answer given now.
Future<bool?> _askRemoveDead(BuildContext context, AppState state) async {
  var remove = state.removeDeadChoice, remember = false;
  final answer = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (sheet) => StatefulBuilder(builder: (sheet, setState) {
      final t = S.of(sheet);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(t.removeDeadTitle, style: Theme.of(sheet).textTheme.titleLarge),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: remove,
              onChanged: (v) => setState(() => remove = v ?? false),
              title: Text(t.removeDeadOption),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: remember,
              onChanged: (v) => setState(() => remember = v ?? false),
              title: Text(tr(sheet, 'rememberChoice')),
              subtitle: Text(tr(sheet, 'rememberChoiceDesc')),
            ),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: OutlinedButton(
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: () => Navigator.pop(sheet),
                    child: Text(t.cancel)),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: () => Navigator.pop(sheet, remove),
                    child: Text(t.start)),
              ),
            ]),
          ]),
        ),
      );
    }),
  );
  if (answer == null) return null;
  if (remember) state.rememberRealDelay(answer);
  return answer;
}

/// Asks what to do with the servers that were not tested yet when the test is stopped:
/// keep them (the default) or delete them. Null = the user changed their mind.
Future<bool?> _askUntested(BuildContext context) {
  var remove = false;
  return showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(builder: (dialog, setState) {
      final t = S.of(dialog);
      return PromptShell(
        title: tr(dialog, 'cancelTest'),
        icon: Icons.stop_circle_outlined,
        child: CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: remove,
          onChanged: (v) => setState(() => remove = v ?? false),
          title: Text(tr(dialog, 'removeUntested')),
        ),
        actions: PromptButtons(
          cancel: t.cancel,
          confirm: tr(dialog, 'cancelTest'),
          onCancel: () => Navigator.pop(dialog),
          onConfirm: () => Navigator.pop(dialog, remove),
        ),
      );
    }),
  );
}
enum _GroupAction {
  tcping,
  realDelay,
  cancelTest,
  refresh,
  cancelRefresh,
  info,
  edit,
  share,
  shareAll,
  delete,
  deleteAll,
  warpOff,
  mozillaOff,
  vpnGateOff,
  chain,
}

/// Asks before every config added by hand is removed. Always asked, whatever the setting for single
/// deletions says: this removes the whole list at once.
Future<bool> _confirmDeleteAll(BuildContext context, int count) async {
  final t = S.of(context);
  return showConfirm(context,
      title: tr(context, 'deleteAll'),
      message: tr(context, 'deleteAllAsk', {'n': count}),
      icon: Icons.delete_sweep_outlined,
      confirm: t.delete,
      cancel: t.cancel,
      destructive: true);
}
/// The title row of a dropdown: the collector, a subscription, or configs added by hand.
class _GroupHeader extends StatelessWidget {
  const _GroupHeader(
      {required this.state,
      required this.group,
      required this.open,
      required this.onToggle,
      this.onMoveUp,
      this.onMoveDown});

  final AppState state;
  final ServerGroup group;
  final bool open;
  final VoidCallback onToggle;

  /// Moves the group one place up or down (null: it is first or last). Dragging is not possible with
  /// a screen reader, so these are offered as actions of the row.
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;

  Map<CustomSemanticsAction, VoidCallback> _moveActions(BuildContext context) => {
        if (onMoveUp != null) CustomSemanticsAction(label: tr(context, 'a11yMoveUp')): onMoveUp!,
        if (onMoveDown != null) CustomSemanticsAction(label: tr(context, 'a11yMoveDown')): onMoveDown!,
      };

  String _title(BuildContext context, S t) => switch (group.kind) {
        GroupKind.collector => t.collectorGroup,
        GroupKind.manual => t.manualGroup,
        GroupKind.warp => 'WARP',
        GroupKind.mozilla => tr(context, 'mozTitle'),
        GroupKind.cleanIp => tr(context, 'cleanGroup'),
        GroupKind.vpnGate => tr(context, 'vpngateTitle'),
        GroupKind.subscription => group.name,
      };

  /// The group's icon; null for WARP, which shows the app's own cloud.
  IconData? get _icon => switch (group.kind) {
        GroupKind.collector => Icons.public,
        GroupKind.manual => Icons.edit_note,
        GroupKind.warp => null,
        GroupKind.mozilla => Icons.local_fire_department_outlined,
        GroupKind.cleanIp => Icons.travel_explore,
        GroupKind.vpnGate => Icons.vpn_lock_outlined,
        GroupKind.subscription => Icons.rss_feed,
      };

  void _onAction(BuildContext context, _GroupAction action) {
    switch (action) {
      case _GroupAction.tcping:
        state.ping(group, real: false);
      case _GroupAction.cancelTest:
        if (!(state.tests[group.id]?.running ?? false)) return; // it ended while the menu was open
        // The WARP and Firefox VPN servers are made by the app: none is ever taken out of their list.
        if (group.kind == GroupKind.warp || group.kind == GroupKind.mozilla) {
          state.cancelPing(group, removeUntested: false);
          return;
        }
        _askUntested(context).then((remove) {
          if (remove != null) state.cancelPing(group, removeUntested: remove);
        });
      case _GroupAction.realDelay:
        // The menu may have been opened while a connection was up: what can be done is decided now.
        if (!state.canTestReal) {
          toast(context, S.of(context).realDelayNeedsDisconnect);
          return;
        }
        if (group.kind == GroupKind.warp || group.kind == GroupKind.mozilla) {
          state.ping(group, real: true);
          return;
        }
        _askRemoveDead(context, state).then((remove) {
          if (remove != null) state.ping(group, real: true, removeDead: remove);
        });
      case _GroupAction.refresh:
        if (state.refreshing.contains(group.id)) {
          state.cancelRefresh(group);
          return;
        }
        if (group.kind == GroupKind.vpnGate) {
          if (!state.vpnGateBusy.value) {
            state.addVpnGate().then((n) {
              if (context.mounted) {
                final ok = n > 0;
                toast(context, ok ? tr(context, 'vpngateAdded', {'n': '$n'}) : tr(context, 'vpngateFailed'),
                    kind: ok ? ToastKind.ok : ToastKind.error);
              }
            }, onError: (Object _) {
              if (context.mounted) toast(context, tr(context, 'vpngateFailed'), kind: ToastKind.error);
            });
          }
          return;
        }
        group.kind == GroupKind.collector
            ? state.refreshCollector()
            : state.refreshSubscription(group);
      case _GroupAction.cancelRefresh:
        state.cancelRefresh(group);
      case _GroupAction.info:
        Navigator.of(context).push(MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/GroupInfoPage'),
            builder: (_) => switch (group.kind) {
                  GroupKind.collector => CollectorInfoPage(state: state),
                  GroupKind.warp => WarpPage(state: state),
                  GroupKind.mozilla => MozillaPage(state: state),
                  GroupKind.vpnGate => FreeConnectionsPage(state: state),
                  _ => SubscriptionInfoPage(state: state, group: group),
                }));
      case _GroupAction.edit:
        _editSubscription(context, state, group);
      case _GroupAction.share:
        showShareSheet(context,
            text: group.url ?? '',
            copyLabel: S.of(context).copySubscriptionLink);
      case _GroupAction.shareAll:
        // (A test running or an update may have emptied the list since the menu was drawn.)
        if (group.configs.isNotEmpty) {
          showShareAllSheet(context, links: [for (final c in group.configs) c.link], list: _title(context, S.of(context)));
        }
      case _GroupAction.delete:
        confirmDeletion(context, state).then((ok) {
          if (!ok) return;
          final at = state.subscriptions.indexOf(group);
          state.removeSubscription(group);
          if (context.mounted) {
            toast(context, tr(context, 'removedGroup', {'name': group.name}),
                actionLabel: tr(context, 'undoAction'), onAction: () => state.restoreSubscription(group, at));
          }
        });
      case _GroupAction.deleteAll:
        _confirmDeleteAll(context, group.configs.length).then((ok) {
          if (!ok) return;
          final removed = group.kind == GroupKind.cleanIp ? state.clearCleanIps() : state.clearManual();
          if (removed.isNotEmpty && context.mounted) {
            toast(context, tr(context, 'removedN', {'n': removed.length}),
                actionLabel: tr(context, 'undoAction'), onAction: () => state.restoreConfigs(removed));
          }
        });
      case _GroupAction.warpOff:
        state.warp.disable();
      case _GroupAction.mozillaOff:
        state.mozilla.disable();
      case _GroupAction.vpnGateOff:
        state.setFlag('showVpnGate', false);
      case _GroupAction.chain:
        showChainSheet(context, state, ChainScope.group(group));
    }
  }

  /// Once anything went through these free servers (the public ones or WARP), how much (like the usage a
  /// subscription shows, but without a limit). The result of a test is not written here: while it runs its bar
  /// shows the counts under the name, and once it is over the servers show their own delays.
  Widget? _freeSubtitle(BuildContext context, S t, ColorScheme scheme) {
    final isWarp = group.kind == GroupKind.warp;
    final isMozilla = group.kind == GroupKind.mozilla;
    return ListenableBuilder(
      listenable: Listenable.merge([state, state.traffic]),
      builder: (context, _) {
        final usage = isWarp
            ? state.warpUsage
            : isMozilla
                ? state.mozillaUsage
                : state.publicUsage;
        final used = usage[0] + usage[1];
        if (used == 0) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (used > 0)
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 4, end: 8),
                child: Semantics(
                  container: true,
                  excludeSemantics: true,
                  label: tr(context, isWarp ? 'a11yWarpUsage' : (isMozilla ? 'a11yMozUsage' : 'a11yPubUsage'),
                      {'used': _bytes(used)}),
                  child: _UsageBar(
                    fraction: 1,
                    fill: Colors.purple.shade400,
                    track: scheme.surfaceContainerHighest,
                    used: _bytes(used),
                    total: null,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final isSub = group.kind == GroupKind.subscription;
    // What is under the name: the usage of a subscription (nothing when the provider sends none) or the
    // free list's test result and usage, and the progress of a test running on the list. They are one
    // block of the tile, so the tile is as tall as they are and the progress lines up with the name.
    final Widget? info = isSub
        ? (group.info == null
            ? null
            : Padding(
                padding: const EdgeInsetsDirectional.only(top: 4, end: 8),
                child: _SubscriptionInfo(info: group.info!),
              ))
        : (group.kind == GroupKind.collector || group.kind == GroupKind.warp || group.kind == GroupKind.mozilla
            ? _freeSubtitle(context, t, scheme)
            : null);
    final testing = state.tests[group.id]?.running ?? false;
    // The chain this group has of its own (one badge for the group, not one on each of its servers).
    final chainBadge = ChainBadge.forGroup(context, state, group);
    final Widget? under = !testing && chainBadge == null
        ? info
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (info != null) info,
              if (testing) _TestProgress(state: state, group: group),
              if (chainBadge != null) chainBadge,
            ],
          );
    return Semantics(
      expanded: open,
      customSemanticsActions: _moveActions(context),
      child: ListTile(
      onTap: onToggle,
      contentPadding: const EdgeInsetsDirectional.only(start: 16, end: 4),
      leading: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          CircleAvatar(
            radius: 18,
            backgroundColor: scheme.primaryContainer,
            child: _icon == null
                ? const KumoMark(size: 20)
                : Icon(_icon, size: 20, color: scheme.onPrimaryContainer),
          ),
          // The server in use is in this group: a small tick, so that it is found even when the group is closed.
          if (state.selected != null && group.configs.any((c) => identical(c, state.selected)))
            PositionedDirectional(
              end: -2,
              bottom: -2,
              child: Container(
                key: const ValueKey('group-has-selected'),
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: state.connected ? Colors.green : scheme.primary,
                  border: Border.all(color: scheme.surfaceContainerLow, width: 2),
                ),
                child: const Icon(Icons.check, size: 10, color: Colors.white),
              ),
            ),
          if (state.working.contains(group.id))
            const SizedBox(
                width: 42,
                height: 42,
                child: CircularProgressIndicator(strokeWidth: 2.5)),
        ],
      ),
      title: Text('${_title(context, t)} (${group.configs.length})',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: under,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PopupMenuButton<_GroupAction>(
            tooltip: t.more,
            constraints: const BoxConstraints(minWidth: 220),
            icon: const Icon(Icons.more_vert),
            // 48 by 48, the least a finger can be sure to hit (and what screen readers ask for); no padding beyond that, so it
            // takes no more room than it must from the time and the usage under the name.
            style: IconButton.styleFrom(
              minimumSize: const Size(48, 48),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onSelected: (a) => _onAction(context, a),
            itemBuilder: (menu) => group.kind == GroupKind.warp || group.kind == GroupKind.mozilla
                ? [
                    // One server per way of connecting (or per place): they are tested like any list.
                    if (state.tests[group.id]?.running ?? false)
                      PopupMenuItem(
                          value: _GroupAction.cancelTest,
                          child: _MenuRow(Icons.stop_circle_outlined, tr(context, 'cancelTest'))),
                    PopupMenuItem(
                        value: _GroupAction.tcping,
                        child: _MenuRow(Icons.network_check, t.tcping)),
                    PopupMenuItem(
                        value: _GroupAction.realDelay,
                        child: _RealDelayRow(state: state, label: t.realDelay, can: () => state.canTestReal)),
                    PopupMenuItem(
                        value: _GroupAction.info,
                        child: _MenuRow(Icons.info_outline, tr(context, 'subInfo'))),
                    PopupMenuItem(
                        value: _GroupAction.chain,
                        child: _MenuRow(Icons.alt_route, tr(context, 'chainMenuGroup'))),
                    if (group.kind == GroupKind.warp)
                      PopupMenuItem(
                          value: _GroupAction.warpOff,
                          child: _MenuRow(Icons.power_settings_new, tr(context, 'warpTurnOff')))
                    else
                      PopupMenuItem(
                          value: _GroupAction.mozillaOff,
                          child: _MenuRow(Icons.power_settings_new, tr(context, 'mozTurnOff'))),
                  ]
                : [
              if (state.tests[group.id]?.running ?? false)
                // Follows the test while the menu is open: dimmed when it ends (a tap then does nothing).
                PopupMenuItem(
                    value: _GroupAction.cancelTest,
                    child: ListenableBuilder(
                        listenable: state,
                        builder: (_, __) => Opacity(
                            opacity: (state.tests[group.id]?.running ?? false) ? 1 : 0.38,
                            child: _MenuRow(Icons.stop_circle_outlined, tr(context, 'cancelTest'))))),
              PopupMenuItem(
                  value: _GroupAction.tcping,
                  child: _MenuRow(Icons.network_check, t.tcping)),
              PopupMenuItem(
                  value: _GroupAction.realDelay,
                  child: _RealDelayRow(state: state, label: t.realDelay, can: () => state.canTestReal)),
              if (group.kind != GroupKind.manual && group.kind != GroupKind.cleanIp)
                // One item that follows the update while the menu is open: "Cancel update" turns back
                // into "Refresh" when the update ends. What a tap does is decided when it is tapped.
                PopupMenuItem(
                    value: _GroupAction.refresh,
                    child: ListenableBuilder(
                        listenable: state,
                        builder: (_, __) => state.refreshing.contains(group.id)
                            ? _MenuRow(Icons.cancel_outlined, tr(context, 'cancelUpdate'))
                            : _MenuRow(Icons.refresh, t.refreshList))),
              if ((group.kind == GroupKind.manual || group.kind == GroupKind.cleanIp) && group.configs.isNotEmpty)
                PopupMenuItem(
                    value: _GroupAction.deleteAll,
                    child: _MenuRow(Icons.delete_sweep_outlined, tr(context, 'deleteAll'))),
              if (isSub || group.kind == GroupKind.collector || group.kind == GroupKind.vpnGate)
                PopupMenuItem(
                    value: _GroupAction.info,
                    child: _MenuRow(Icons.info_outline, tr(context, 'subInfo'))),
              PopupMenuItem(
                  value: _GroupAction.chain,
                  child: _MenuRow(Icons.alt_route, tr(context, 'chainMenuGroup'))),
              if (group.configs.isNotEmpty)
                PopupMenuItem(
                    value: _GroupAction.shareAll,
                    child: _MenuRow(Icons.ios_share, tr(context, 'shareAll'))),
              if (group.kind == GroupKind.vpnGate)
                PopupMenuItem(
                    value: _GroupAction.vpnGateOff,
                    child: _MenuRow(Icons.power_settings_new, tr(context, 'vpngateTurnOff'))),
              if (isSub) ...[
                PopupMenuItem(
                    value: _GroupAction.edit,
                    child: _MenuRow(Icons.edit, t.edit)),
                PopupMenuItem(
                    value: _GroupAction.share,
                    child: _MenuRow(Icons.share, t.share)),
                PopupMenuItem(
                    value: _GroupAction.delete,
                    child: _MenuRow(Icons.delete_outline, t.delete)),
              ],
            ],
          ),
          AnimatedRotation(
            turns: open ? 0.5 : 0,
            duration: const Duration(milliseconds: 250),
            child: const Icon(Icons.expand_more),
          ),
          const SizedBox(width: 8),
        ],
      ),
    ));
  }
}

/// Time left as a chip, and usage as a bar coloured by how much is used.
class _SubscriptionInfo extends StatefulWidget {
  const _SubscriptionInfo({required this.info});

  final SubInfo info;

  @override
  State<_SubscriptionInfo> createState() => _SubscriptionInfoState();
}

class _SubscriptionInfoState extends State<_SubscriptionInfo> {
  Timer? _timer;

  SubInfo get info => widget.info;

  @override
  void initState() {
    super.initState();
    // The time left is worked out from the clock, so it is redrawn as the minutes pass.
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    final scheme = Theme.of(context).colorScheme;

    // Time chip.
    IconData icon = Icons.schedule;
    String text;
    Color tone = scheme.primary;
    if (info.unlimitedTime) {
      icon = Icons.all_inclusive;
      text = t.timeWord;
    } else {
      // A provider that sends a date far beyond the calendar (or in milliseconds) must not make the row fail to draw.
      final left = DateTime.fromMillisecondsSinceEpoch(info.expire.clamp(0, 8000000000000) * 1000)
          .difference(DateTime.now());
      if (left.inMinutes <= 0) {
        text = t.expired;
        tone = Colors.red;
      } else if (left.inDays >= 1) {
        text = t.daysLeft(left.inDays);
        if (left.inDays <= 3) tone = Colors.orange;
      } else if (left.inHours >= 1) {
        text = t.hoursLeft(left.inHours);
        tone = Colors.orange;
      } else {
        text = t.minutesLeft(left.inMinutes);
        tone = Colors.red;
      }
    }

    // Usage bar.
    final unlimited = info.unlimitedData;
    final fraction = unlimited ? 1.0 : (info.used / info.total).clamp(0.0, 1.0);
    final fill = unlimited
        ? Colors.purple.shade400
        : fraction < 0.6
            ? Colors.green.shade600
            : fraction < 0.85
                ? Colors.orange.shade700
                : Colors.red.shade600;

    // The time and the usage are drawn as a chip and a bar (the bar twice, for the two backgrounds):
    // a screen reader gets one plain sentence instead.
    final usageText = unlimited
        ? tr(context, 'a11yUsageUnlimited', {'used': _bytes(info.used)})
        : tr(context, 'a11yUsage', {'used': _bytes(info.used), 'total': _bytes(info.total)});
    final used = _bytes(info.used);
    final total = unlimited ? null : _bytes(info.total);
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: '$text, $usageText',
      child: LayoutBuilder(builder: (context, box) {
        // When the two do not fit side by side, both get smaller by the same amount (the bar's text alone shrinking would
        // leave the two out of line).
        double width(String s) => (TextPainter(
              text: TextSpan(text: s, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              textDirection: TextDirection.ltr,
              textScaler: MediaQuery.textScalerOf(context),
            )..layout())
            .width;
        final chipWidth = 8 + 14 + 4 + width(text) + 8;
        final barWidth = width('$used / ') + (total == null ? 14 : width(total)) + 16;
        final needed = chipWidth + 8 + barWidth;
        final scale = box.maxWidth.isFinite && needed > box.maxWidth ? (box.maxWidth / needed).clamp(0.6, 1.0) : 1.0;
        return Row(
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * scale, vertical: 3),
              decoration: BoxDecoration(
                color: tone.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 14 * scale, color: tone),
                SizedBox(width: 4 * scale),
                Text(text, style: TextStyle(color: tone, fontSize: 12 * scale, fontWeight: FontWeight.w600)),
              ]),
            ),
            SizedBox(width: 8 * scale),
            Expanded(
              child: _UsageBar(
                fraction: fraction,
                fill: fill,
                track: scheme.surfaceContainerHighest,
                used: used,
                total: total,
                scale: scale,
              ),
            ),
          ],
        );
      }),
    );
  }
}

/// The text is drawn twice, once per background, so it stays readable on both the
/// filled part and the empty part whatever colour the fill has.
class _UsageBar extends StatelessWidget {
  const _UsageBar(
      {required this.fraction,
      required this.fill,
      required this.track,
      required this.used,
      required this.total,
      this.scale = 1});

  final double fraction;
  final Color fill;
  final Color track;
  final String used;
  final String? total;

  /// How much smaller than usual the text is drawn (the time chip next to it is drawn as small).
  final double scale;

  static Color _on(Color bg) =>
      ThemeData.estimateBrightnessForColor(bg) == Brightness.dark
          ? Colors.white
          : Colors.black87;

  Widget _label(Color color) {
    final style =
        TextStyle(color: color, fontSize: 12 * scale, fontWeight: FontWeight.w600);
    // Shrinks to fit when the bar is narrow (a small window or a large text size) instead of
    // running over its edge.
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text('$used / ', style: style),
          if (total != null)
            Text(total!, style: style)
          else
            Icon(Icons.all_inclusive, size: 14 * scale, color: color),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: fraction),
        duration: const Duration(milliseconds: 500),
        curve: Curves.easeOutCubic,
        builder: (context, f, _) => ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            // taller when the user has chosen larger text
            height: MediaQuery.textScalerOf(context).scale(22),
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(
                    color: track, child: Center(child: _label(_on(track)))),
                ClipRect(
                  clipper: _FractionClipper(f),
                  child: ColoredBox(
                      color: fill, child: Center(child: _label(_on(fill)))),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FractionClipper extends CustomClipper<Rect> {
  const _FractionClipper(this.fraction);

  final double fraction;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * fraction, size.height);

  @override
  bool shouldReclip(_FractionClipper old) => old.fraction != fraction;
}

enum _ConfigAction { edit, share, tcping, realDelay, safety, delete, ovpnLogin, ovpnRename, chain }

class _ConfigTile extends StatelessWidget {
  const _ConfigTile(
      {required this.state,
      required this.group,
      required this.config,
      required this.locked,
      this.flash = false,
      this.selecting = false,
      this.checked = false,
      this.onPick});

  /// Servers are being picked (a long press starts it): a tap picks, and there is a box instead of the menu.
  final bool selecting;
  final bool checked;
  final VoidCallback? onPick;

  final AppState state;
  final ServerGroup group;
  final ProxyConfig config;
  final bool locked;

  /// Tinted for a moment after the user jumped here from the connection card.
  final bool flash;

  Future<void> _onAction(BuildContext context, _ConfigAction a) async {
    final t = S.of(context);
    switch (a) {
      case _ConfigAction.ovpnLogin:
        await showOvpnLogin(context, state, config);
      case _ConfigAction.ovpnRename:
        await showOvpnRename(context, state, config);
      case _ConfigAction.edit:
        final result = await Navigator.push<String>(
          context,
          MaterialPageRoute(settings: const RouteSettings(name: '/EditConfigPage'), builder: (_) => EditConfigPage(config: config)),
        );
        if (result != null) {
          await state.editConfig(group, config, result);
        }
      case _ConfigAction.share:
        showShareSheet(context, text: config.link, copyLabel: t.copyConfig);
      case _ConfigAction.delete:
        _removeWithUndo(context, state, [(group: group, config: config)]);
      case _ConfigAction.tcping:
        if (!state.canTestNow(config, real: false)) {
          toast(context, t.realDelayNeedsDisconnect);
        } else {
          state.testOne(config, real: false);
        }
      case _ConfigAction.realDelay:
        if (!state.canTestNow(config, real: true)) {
          toast(context, t.realDelayNeedsDisconnect);
        } else {
          state.testOne(config, real: true);
        }
      case _ConfigAction.safety:
        await showSafetySheet(context, state, config);
      case _ConfigAction.chain:
        await showChainSheet(context, state, ChainScope.config(group, config));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final selected = identical(state.selected, config);
    final ms = config.latencyMs;
    return AnimatedContainer(
        key: ValueKey(config.link),
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
        color: flash
            ? scheme.tertiaryContainer
            : checked
                ? scheme.secondaryContainer
                : selected ? scheme.primaryContainer : Colors.transparent,
        child: ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: 16, end: 4),
          leading: selecting ? Checkbox(value: checked, onChanged: (_) => onPick?.call()) : null,
          onLongPress: onPick,
          selected: selected,
          selectedColor: flash ? scheme.onTertiaryContainer : scheme.onPrimaryContainer,
          title: Row(children: [
            Flexible(child: FlagName(config.name)),
            // A server the safety check did not like (nothing is shown for one it found nothing on).
            if (safetyIcon(state.safetyOf(config)?.verdict) != null)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 6),
                child: Tooltip(
                  message: tr(context, state.isDangerous(config) ? 'safetyDanger' : 'safetySuspicious'),
                  child: Icon(safetyIcon(state.safetyOf(config)?.verdict),
                      key: ValueKey('safety-mark-${state.safetyOf(config)!.verdict.name}'),
                      size: 18,
                      color: safetyColor(state.safetyOf(config)?.verdict, scheme)),
                ),
              ),
          ]),
          subtitle: subtitleWithChain(
            Text.rich(
              TextSpan(children: [
                if (ms != null)
                  TextSpan(
                    text: ms < 0 ? t.timeout : '$ms ms',
                    style: TextStyle(
                        color: ms < 0 ? Colors.red : _latencyColor(ms),
                        fontWeight: FontWeight.w600),
                  ),
                TextSpan(
                    text:
                        '${ms == null ? '' : ' · '}${ms != null && ms >= 0 && config.domesticOnly ? '${tr(context, 'delayDomestic')} · ' : ''}'
                        '${config.label} · ${config.maskedAddress}'),
              ]),
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.start,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
            ),
            ChainBadge.forConfig(context, state, group, config),
          ),
          onTap: selecting
              ? onPick
              : state.canSelect
                  ? () async {
                      // A server the check found dangerous is not picked by a tap alone.
                      if (!identical(state.selected, config) && state.isDangerous(config) && !await confirmDangerous(context)) return;
                      await state.select(config);
                    }
                  : (state.connected && !state.restartOnChange
                      ? () => toast(context, tr(context, 'selectBlocked'))
                      : null),
          trailing: selecting ? null : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                child: state.testing.contains(config)
                    ? const SizedBox(
                        key: ValueKey('t'),
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const SizedBox.shrink(key: ValueKey('n')),
              ),
              PopupMenuButton<_ConfigAction>(
                tooltip: t.more,
                constraints: const BoxConstraints(minWidth: 200),
                icon: const Icon(Icons.more_vert),
                onSelected: (a) => _onAction(context, a),
                itemBuilder: (menu) => [
                  // An OpenVPN server has a login to change instead of a link to edit, and no tests.
                  if (config.isOpenVpn) ...[
                    PopupMenuItem(
                        key: const ValueKey('menu-ovpn-rename'),
                        enabled: !(locked && selected),
                        value: _ConfigAction.ovpnRename,
                        child: _MenuRow(Icons.edit, tr(context, 'ovpnRename'))),
                    PopupMenuItem(
                        value: _ConfigAction.ovpnLogin,
                        child: _MenuRow(Icons.key, tr(context, 'ovpnLogin'))),
                  ] else
                    PopupMenuItem(
                        enabled: !(locked && selected),
                        value: _ConfigAction.edit,
                        child: _MenuRow(Icons.edit, t.edit)),
                  PopupMenuItem(
                      value: _ConfigAction.share,
                      child: _MenuRow(Icons.share, t.share)),
                  PopupMenuItem(
                      key: const ValueKey('menu-chain'),
                      value: _ConfigAction.chain,
                      child: _MenuRow(Icons.alt_route, tr(context, 'chainMenuConfig'))),
                  if (!config.isOpenVpn) ...[
                    PopupMenuItem(
                        value: _ConfigAction.tcping,
                        child: _MenuRow(Icons.network_check, t.tcping)),
                    PopupMenuItem(
                        value: _ConfigAction.realDelay,
                        child: _RealDelayRow(
                            state: state, label: t.realDelay, can: () => state.canTestNow(config, real: true))),
                    PopupMenuItem(
                        key: const ValueKey('menu-safety'),
                        value: _ConfigAction.safety,
                        child: _MenuRow(Icons.shield_outlined, tr(context, 'safetyCheck'))),
                  ],
                  PopupMenuItem(
                      enabled: !(locked && selected),
                      value: _ConfigAction.delete,
                      child: _MenuRow(Icons.delete_outline, t.delete)),
                ],
              ),
            ],
          ),
        ));
  }
}

/// Adds [text] (links, a subscription address, a file's text); a subscription whose provider gave
/// no name gets one from the user.
Future<void> importTextAndAsk(BuildContext context, AppState state, String text) async {
  final group = await state.importText(text);
  // (Why an AmneziaWG server was refused; how far the series of Amnezia's QR codes has come.)
  final note = state.importNote;
  if (note != null && context.mounted) toast(context, note(S.of(context)));
  if (group == null || !context.mounted) return;
  // The name the provider or the link gave is filled in; with none, the field is empty (the
  // address is not shown as a hint).
  final found = group.name == Uri.tryParse(group.url ?? '')?.host ? '' : group.name;
  final t = S.of(context);
  final values = await showForm(
    context,
    title: t.nameSubscription,
    icon: Icons.rss_feed,
    confirm: t.save,
    cancel: t.later,
    fields: [PromptField(label: t.subscriptionName, initial: found)],
  );
  final name = values?.first;
  if (name != null) state.renameSubscription(group, name);
}

Future<void> _editSubscription(
    BuildContext context, AppState state, ServerGroup group) async {
  final t = S.of(context);
  Map<String, String> parsedHeaders = group.headers;
  final values = await showForm(
    context,
    title: t.editSubscriptionTitle,
    icon: Icons.edit_outlined,
    confirm: t.save,
    cancel: t.cancel,
    fields: [
      PromptField(label: t.subscriptionName, initial: group.name),
      PromptField(label: t.subscriptionUrl, initial: group.url ?? '', ltr: true, lines: 2, maxLines: 4),
      // What this provider needs to be asked with; most never need it.
      PromptField(label: 'User-Agent', helper: tr(context, 'subUserAgentHint'), initial: group.userAgent ?? '', ltr: true),
      PromptField(
          label: tr(context, 'subHeaders'),
          helper: tr(context, 'subHeadersHint'),
          initial: headerLines(group.headers),
          ltr: true,
          lines: 2,
          maxLines: 4),
    ],
    check: (v) async {
      final u = v[1].trim();
      if (!u.startsWith('http://') && !u.startsWith('https://')) return PromptProblem(t.invalidUrl, field: 1);
      try {
        parsedHeaders = parseHeaderLines(v[3]);
      } on FormatException catch (e) {
        return PromptProblem(tr(context, 'subHeadersBad', {'line': '${e.source ?? e.message}'}), field: 3);
      }
      return null;
    },
  );
  if (values != null) {
    final n = values[0].trim();
    await state.editSubscription(group, n.isEmpty ? group.name : n, values[1].trim(),
        userAgent: cleanUserAgent(values[2]), headers: parsedHeaders);
  }
}
