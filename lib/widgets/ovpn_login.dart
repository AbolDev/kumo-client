import 'package:flutter/material.dart';

import '../core/proxy_config.dart';
import '../l10n/extra.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import 'prompt_dialog.dart';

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
