import 'dart:async';

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../core/platform.dart';
import '../core/proxy_config.dart';
import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import 'prompt_dialog.dart' show showConfirm, showForm, showPrompt, PromptField;

/// Asks for the user name and password of an OpenVPN server (and the passphrase of its private key
/// when it has one) and gives them to [state]. With [connect], the connection is tried again after.
Future<void> showOvpnLogin(BuildContext context, AppState state, ProxyConfig config,
    {bool connect = false}) async {
  final server = config.ovpn;
  if (server == null) return;
  // A server may want a login its file does not mention (it answers AUTH_FAILED): the user and password fields are
  // shown whenever there is nothing else to ask.
  final askLogin = server.profile.needsLogin || !server.profile.needsKeyPassword;
  final askKey = server.profile.needsKeyPassword;
  final values = await showForm(
    context,
    title: tr(context, 'ovpnLoginTitle'),
    icon: Icons.lock_person_outlined,
    confirm: S.of(context).save,
    fields: [
      if (askLogin) PromptField(label: tr(context, 'ovpnUser'), initial: server.username ?? ''),
      if (askLogin) PromptField(label: tr(context, 'ovpnPass'), initial: server.password ?? '', secret: true),
      if (askKey) PromptField(label: tr(context, 'ovpnKeyPass'), initial: server.keyPassword ?? '', secret: true),
    ],
  );
  if (values == null) return;
  var at = 0;
  final u = askLogin ? values[at++] : (server.username ?? '');
  final p = askLogin ? values[at++] : (server.password ?? '');
  final k = askKey ? values[at++] : (server.keyPassword ?? '');
  await state.setOvpnLogin(config, username: u, password: p, keyPassword: k.isEmpty ? null : k);
  if (connect) await state.toggle();
}

/// Asks for a new name for an OpenVPN server (its link is no text to edit by hand, so it has no edit page).
Future<void> showOvpnRename(BuildContext context, AppState state, ProxyConfig config) async {
  final name = await showPrompt(
    context,
    title: tr(context, 'ovpnRename'),
    label: S.of(context).subscriptionName,
    icon: Icons.edit_outlined,
    initial: config.name,
    confirm: S.of(context).save,
  );
  if (name != null) await state.renameOvpn(config, name);
}

/// Asks whether the program that holds the proxy port may be closed ([AppState.portConflict]).
class PortConflictHost extends StatefulWidget {
  const PortConflictHost({super.key, required this.state, required this.child});

  final AppState state;
  final Widget child;

  @override
  State<PortConflictHost> createState() => _PortConflictHostState();
}

class _PortConflictHostState extends State<PortConflictHost> {
  @override
  void initState() {
    super.initState();
    widget.state.portConflict.addListener(_asked);
  }

  @override
  void dispose() {
    widget.state.portConflict.removeListener(_asked);
    super.dispose();
  }

  void _asked() {
    final ask = widget.state.portConflict.value;
    if (ask == null || ask.answer.isCompleted) return;
    // A connection started from the tray, or by itself, while the window is hidden: the question would be seen by nobody, and the
    // connection would wait for its answer.
    if (isDesktop) unawaited(_bringWindow());
    WidgetsBinding.instance.ensureVisualUpdate();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        if (!ask.answer.isCompleted) ask.answer.complete(false);
        return;
      }
      final ok = await showConfirm(
        context,
        title: tr(context, 'portConflictTitle', {'port': ask.port}),
        message: tr(context, 'portConflictBody', {'name': ask.name, 'pid': ask.pid, 'port': ask.port}),
        icon: Icons.settings_ethernet,
        confirm: tr(context, 'portConflictClose'),
        cancel: tr(context, 'portConflictOther'),
        destructive: true,
      );
      if (!ask.answer.isCompleted) ask.answer.complete(ok);
    });
  }

  static Future<void> _bringWindow() async {
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {
      // The window cannot be brought up: the question still ends by itself.
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Shows the login dialog by itself when a connection needs one ([AppState.ovpnLoginRequest]).
class OvpnLoginHost extends StatefulWidget {
  const OvpnLoginHost({super.key, required this.state, required this.child});

  final AppState state;
  final Widget child;

  @override
  State<OvpnLoginHost> createState() => _OvpnLoginHostState();
}

class _OvpnLoginHostState extends State<OvpnLoginHost> {
  @override
  void initState() {
    super.initState();
    widget.state.ovpnLoginRequest.addListener(_asked);
  }

  @override
  void dispose() {
    widget.state.ovpnLoginRequest.removeListener(_asked);
    super.dispose();
  }

  void _asked() {
    final config = widget.state.ovpnLoginRequest.value;
    if (config == null) return;
    widget.state.ovpnLoginRequest.value = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) showOvpnLogin(context, widget.state, config, connect: true);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
