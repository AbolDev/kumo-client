import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/mozilla/mozilla_client.dart' show MozillaQuota, mozillaRecommendedCode, mozillaRelayAddress;
import '../core/usage_stats.dart' show formatBytes;
import '../l10n/extra.dart';
import '../state/app_state.dart';
import '../state/mozilla_controller.dart';
import '../widgets/option_tile.dart' show SwitchOption;

/// What went wrong last in the words of the app (null for nothing), with no technical detail after it: for the places that are
/// short. The detail is shown small on the page of the Firefox VPN.
String? mozillaErrorShort(BuildContext context, MozillaController moz) {
  final key = moz.errorKey;
  return key == null ? null : tr(context, key);
}

/// The Firefox VPN: signs in to a Firefox account, shows its quota, and lets the user pick the place of the server
/// (the servers themselves are a group of the main screen, tested and picked there).
class MozillaPage extends StatefulWidget {
  const MozillaPage({super.key, required this.state});

  final AppState state;

  @override
  State<MozillaPage> createState() => _MozillaPageState();
}

class _MozillaPageState extends State<MozillaPage> {
  MozillaController get moz => widget.state.mozilla;

  final _email = TextEditingController();
  final _password = TextEditingController();
  var _showPassword = false;

  @override
  void initState() {
    super.initState();
    moz.load();
    moz.captchaPrompt = _askCaptcha;
  }

  /// Shows the picture of the CAPTCHA that Mozilla's edge asks for and returns what the user types (null when they give up).
  Future<String?> _askCaptcha(String image) async {
    if (!mounted) return null;
    final input = TextEditingController();
    Uint8List? bytes;
    try {
      bytes = base64Decode(image.substring(image.indexOf(',') + 1));
    } catch (_) {
      bytes = null;
    }
    final answer = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(tr(c, 'mozCaptchaTitle')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr(c, 'mozCaptchaHelp'), style: Theme.of(c).textTheme.bodySmall),
            const SizedBox(height: 12),
            if (bytes != null)
              Center(
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(8),
                  child: Image.memory(bytes, fit: BoxFit.contain, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image_outlined)),
                ),
              ),
            const SizedBox(height: 12),
            TextField(
              controller: input,
              autofocus: true,
              textDirection: TextDirection.ltr,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(labelText: tr(c, 'mozCaptchaLabel'), border: const OutlineInputBorder()),
              onSubmitted: (v) => Navigator.pop(c, v.trim()),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
          TextButton(onPressed: () => Navigator.pop(c, input.text.trim()), child: Text(tr(c, 'mozConfirm'))),
        ],
      ),
    );
    input.dispose();
    return answer == null || answer.isEmpty ? null : answer;
  }

  @override
  void dispose() {
    if (moz.captchaPrompt == _askCaptcha) moz.captchaPrompt = null;
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    var step = await moz.signIn(_email.text, _password.text);
    while (mounted && (step == MozillaStep.needsCode || step == MozillaStep.needsUnblock)) {
      final unblock = step == MozillaStep.needsUnblock;
      final code = await _askCode(unblock: unblock);
      if (code == null) {
        moz.cancelSignIn();
        return;
      }
      final next = unblock ? await moz.submitUnblock(code) : await moz.submitCode(code);
      // A wrong code asks again; any other failure ends here with its message on the page.
      if (next == null && (moz.errorKey == 'mozBadCode' || moz.errorKey == 'mozBadUnblock')) continue;
      step = next;
    }
    if (step == MozillaStep.signedIn) {
      _email.clear();
      _password.clear();
    }
  }

  /// Asks for the code that was e-mailed (null when the user gives up).
  Future<String?> _askCode({required bool unblock}) async {
    final input = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(tr(c, 'mozCodeTitle')),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr(c, unblock ? 'mozUnblockHelp' : 'mozCodeHelp'), style: Theme.of(c).textTheme.bodySmall),
          const SizedBox(height: 12),
          TextField(
            controller: input,
            autofocus: true,
            textDirection: TextDirection.ltr,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: tr(c, 'mozCodeLabel'), border: const OutlineInputBorder()),
            onSubmitted: (v) => Navigator.pop(c, v.trim()),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
          TextButton(onPressed: () => Navigator.pop(c, input.text.trim()), child: Text(tr(c, 'mozConfirm'))),
        ],
      ),
    );
    input.dispose();
    return code == null || code.isEmpty ? null : code;
  }

  /// Asks for a refresh token of a Firefox account, which is used in place of the e-mail and the password.
  Future<void> _askToken() async {
    final input = TextEditingController();
    final token = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr(c, 'mozTokenOption')),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr(c, 'mozTokenHelp'), style: Theme.of(c).textTheme.bodySmall),
          const SizedBox(height: 12),
          TextField(
            controller: input,
            autofocus: true,
            textDirection: TextDirection.ltr,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: tr(c, 'mozTokenLabel'), border: const OutlineInputBorder()),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
          TextButton(onPressed: () => Navigator.pop(c, input.text.trim()), child: Text(tr(c, 'mozTokenUse'))),
        ],
      ),
    );
    input.dispose();
    if (token != null && token.isNotEmpty) await moz.useToken(token);
  }

  /// Mozilla's own sign-in page in the app: it shows its checks itself, and the app gets the tokens without ever seeing the password.
  Future<void> _browserSignIn({bool other = false}) async {
    final title = tr(context, 'mozBrowserTitle');
    final close = tr(context, 'mozBrowserClose');
    final added = await moz.signInWithBrowser(title: title, close: close, other: other);
    if (added && mounted) {
      _email.clear();
      _password.clear();
    }
  }

  Future<void> _signOut() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: Text(tr(c, 'mozSignOutAsk')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text(tr(c, 'mozSignOut'))),
        ],
      ),
    );
    if (ok == true) await moz.remove();
  }

  Future<void> _removeAccount(MozillaAccount a) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: Text(tr(c, 'mozRemoveAccountAsk', {'who': a.email.isEmpty ? tr(c, 'mozSignedInToken') : a.email})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text(tr(c, 'mozRemoveAccount'))),
        ],
      ),
    );
    if (ok == true) await moz.removeAccount(a.id);
  }

  /// The relay (see tools/mozilla-relay): an address that the calls to Mozilla go through, for a network that blocks them.
  Future<void> _askRelay() async {
    final input = TextEditingController(text: moz.relay);
    String? problem;
    final address = await showDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setState) => AlertDialog(
          title: Text(tr(c, 'mozRelay')),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr(c, 'mozRelayHelp'), style: Theme.of(c).textTheme.bodySmall),
            const SizedBox(height: 12),
            TextField(
              controller: input,
              autofocus: true,
              keyboardType: TextInputType.url,
              textDirection: TextDirection.ltr,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: tr(c, 'mozRelayLabel'),
                hintText: 'https://kumo-mozilla-relay.example.workers.dev',
                errorText: problem == null ? null : tr(c, problem!),
                border: const OutlineInputBorder(),
              ),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
            TextButton(
              onPressed: () {
                final text = input.text.trim();
                if (text.isNotEmpty && mozillaRelayAddress(text) == null) {
                  setState(() => problem = 'mozRelayBad');
                } else {
                  Navigator.pop(c, text);
                }
              },
              child: Text(tr(c, 'mozConfirm')),
            ),
          ],
        ),
      ),
    );
    input.dispose();
    if (address != null) await moz.setRelay(address);
  }

  Widget _relaySection(BuildContext context) {
    return _section(context, tr(context, 'mozSecNetwork'), [
      ListTile(
        leading: const Icon(Icons.alt_route),
        title: Text(tr(context, 'mozRelay')),
        subtitle: Text(moz.relay.isEmpty ? tr(context, 'mozRelayDesc') : moz.relay, textDirection: moz.relay.isEmpty ? null : TextDirection.ltr),
        trailing: moz.relay.isEmpty
            ? null
            : IconButton(icon: const Icon(Icons.close), onPressed: () => moz.setRelay('')),
        onTap: moz.busy ? null : _askRelay,
      ),
    ]);
  }

  Widget _section(BuildContext context, String title, List<Widget> rows) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 12, bottom: 6),
          child: Text(title, style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600)),
        ),
        Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final (i, row) in rows.indexed) ...[
              if (i > 0) Divider(height: 1, indent: 16, endIndent: 16, color: scheme.outlineVariant),
              row,
            ],
          ]),
        ),
      ]),
    );
  }

  String _quotaText(BuildContext context, MozillaQuota q) {
    if (q.unlimited) return tr(context, 'mozQuotaUnlimited');
    final left = tr(context, 'mozQuota', {'left': formatBytes(q.remaining), 'limit': formatBytes(q.limit)});
    final reset = q.reset;
    if (reset == null) return left;
    final when = MaterialLocalizations.of(context).formatShortDate(reset.toLocal());
    return '$left\n${tr(context, 'mozQuotaReset', {'when': when})}';
  }

  Widget _signInForm(BuildContext context) {
    final busy = moz.busy;
    // After a browser sign-in that ended badly, the other way the page can hand the code over is offered.
    final retry = moz.errorKey == 'mozBrowserRefused' || moz.errorKey == 'mozBrowserFailed';
    return _section(context, tr(context, moz.hasAccount ? 'mozSecAdd' : 'mozSecAccount'), [
      if (moz.canSignInInBrowser) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(tr(context, 'mozBrowserDesc'), style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: FilledButton.icon(
            onPressed: busy ? null : _browserSignIn,
            icon: const Icon(Icons.open_in_browser),
            label: Text(tr(context, 'mozBrowserSignIn')),
          ),
        ),
        if (retry)
          ListTile(
            leading: const Icon(Icons.autorenew),
            title: Text(tr(context, 'mozBrowserOther')),
            onTap: busy ? null : () => _browserSignIn(other: true),
          ),
      ],
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: TextField(
          controller: _email,
          enabled: !busy,
          keyboardType: TextInputType.emailAddress,
          textDirection: TextDirection.ltr,
          autocorrect: false,
          enableSuggestions: false,
          autofillHints: const [AutofillHints.email],
          decoration: InputDecoration(labelText: tr(context, 'mozEmail'), border: const OutlineInputBorder()),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: TextField(
          controller: _password,
          enabled: !busy,
          obscureText: !_showPassword,
          textDirection: TextDirection.ltr,
          autocorrect: false,
          enableSuggestions: false,
          onSubmitted: (_) => busy ? null : _signIn(),
          decoration: InputDecoration(
            labelText: tr(context, 'mozPassword'),
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              icon: Icon(_showPassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
              onPressed: () => setState(() => _showPassword = !_showPassword),
            ),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: FilledButton.icon(
          onPressed: busy ? null : _signIn,
          icon: busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.login),
          label: Text(tr(context, 'mozSignIn')),
        ),
      ),
      ListTile(
        leading: const Icon(Icons.key_outlined),
        title: Text(tr(context, 'mozTokenOption')),
        onTap: busy ? null : _askToken,
      ),
    ]);
  }

  Widget _account(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final places = moz.locations;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _section(context, tr(context, moz.accounts.length > 1 ? 'mozSecAccounts' : 'mozSecAccount'), [
        for (final a in moz.accounts)
          ListTile(
            leading: Icon(a.id == moz.active?.id ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                color: a.id == moz.active?.id ? scheme.primary : null),
            title: Text(a.email.isEmpty ? tr(context, 'mozSignedInToken') : a.email, textDirection: TextDirection.ltr),
            subtitle: a.errorKey != null
                ? Text(tr(context, a.errorKey!), style: TextStyle(color: scheme.error))
                : (a.pass?.quota == null ? null : Text(_quotaText(context, a.pass!.quota!))),
            trailing: moz.accounts.length > 1
                ? IconButton(
                    tooltip: tr(context, 'mozRemoveAccount'),
                    icon: const Icon(Icons.close),
                    onPressed: moz.busy ? null : () => _removeAccount(a),
                  )
                : null,
            onTap: moz.busy ? null : () => moz.setActive(a.id),
          ),
        ListTile(
          leading: moz.busy
              ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh),
          title: Text(tr(context, 'mozRefreshAccount')),
          onTap: moz.busy ? null : moz.refreshNow,
        ),
        if (moz.accounts.length > 1)
          SwitchOption(
            secondary: const Icon(Icons.swap_horiz),
            title: Text(tr(context, 'mozAutoSwitch')),
            subtitle: Text(tr(context, 'mozAutoSwitchDesc')),
            value: moz.autoSwitch,
            onChanged: moz.busy ? null : moz.setAutoSwitch,
          ),
        SwitchOption(
          secondary: const Icon(Icons.local_fire_department_outlined),
          title: Text(tr(context, 'mozTitle')),
          subtitle: Text(tr(context, 'mozEnableDesc')),
          value: moz.enabled,
          onChanged: moz.busy ? null : (v) => v ? moz.enable() : moz.disable(),
        ),
      ]),
      if (places.isNotEmpty)
        _section(context, tr(context, 'mozSecServer'), [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(tr(context, 'mozLocationHelp'), style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13)),
          ),
          for (final p in places)
            ListTile(
              leading: Icon(p.code == moz.country ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                  color: p.code == moz.country ? scheme.primary : null),
              title: Text(p.code == mozillaRecommendedCode ? tr(context, 'mozRecommended') : p.name),
              subtitle: p.code == mozillaRecommendedCode ? null : Text(tr(context, 'mozCities', {'n': p.cities})),
              onTap: moz.busy ? null : () => moz.setCountry(p.code),
            ),
          ListTile(
            leading: const Icon(Icons.sync),
            title: Text(tr(context, 'mozRefreshServers')),
            subtitle: Text(tr(context, 'mozServersCount', {'n': moz.servers.length})),
            onTap: moz.busy ? null : moz.refreshNow,
          ),
        ]),
      _section(context, tr(context, 'mozUsed'), [
        ListTile(
          leading: const Icon(Icons.arrow_downward),
          title: Text(tr(context, 'warpDown')),
          subtitle: Text(formatBytes(widget.state.mozillaUsage[0]), textDirection: TextDirection.ltr),
        ),
        ListTile(
          leading: const Icon(Icons.arrow_upward),
          title: Text(tr(context, 'warpUp')),
          subtitle: Text(formatBytes(widget.state.mozillaUsage[1]), textDirection: TextDirection.ltr),
        ),
        ListTile(
          leading: const Icon(Icons.swap_vert),
          title: Text(tr(context, 'warpTotal')),
          subtitle: Text(formatBytes(widget.state.mozillaUsage[0] + widget.state.mozillaUsage[1]),
              textDirection: TextDirection.ltr),
        ),
      ]),
      _section(context, tr(context, 'mozSecMore'), [
        ListTile(
          leading: Icon(Icons.logout, color: scheme.error),
          title: Text(tr(context, moz.accounts.length > 1 ? 'mozSignOutAll' : 'mozSignOut'), style: TextStyle(color: scheme.error)),
          onTap: moz.busy ? null : _signOut,
        ),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'mozTitle'))),
      body: ListenableBuilder(
        listenable: Listenable.merge([widget.state, moz]),
        builder: (context, _) {
          final error = mozillaErrorShort(context, moz);
          final detail = moz.errorKey == null ? '' : moz.errorDetail;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(tr(context, 'freeMozDesc')),
                ),
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(error, style: TextStyle(color: scheme.error)),
                    if (moz.errorTriedCut) Text(tr(context, 'mozNetTried'), style: Theme.of(context).textTheme.bodySmall),
                    // What carried the answer, for whoever reports it: small, at most three lines, and it can be selected and copied.
                    if (detail.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: SelectableText(
                          detail,
                          maxLines: 3,
                          textDirection: TextDirection.ltr,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                  ]),
                ),
              if (moz.hasAccount) _account(context),
              _signInForm(context),
              _relaySection(context),
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text('${tr(context, 'mozLimits')}\n\n${tr(context, 'mozUnofficial')}',
                    style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13)),
              ),
            ],
          );
        },
      ),
    );
  }
}
