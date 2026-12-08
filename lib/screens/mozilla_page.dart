import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/mozilla/mozilla_client.dart' show MozillaQuota, mozillaFlag, mozillaRecommendedCode, mozillaRelayAddress;
import '../core/usage_stats.dart' show formatBytes;
import '../l10n/extra.dart';
import '../state/app_state.dart';
import '../state/mozilla_controller.dart';
import '../widgets/flag_name.dart';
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
      builder: (c) {
        final scheme = Theme.of(c).colorScheme;
        return Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  CircleAvatar(
                    backgroundColor: scheme.primaryContainer,
                    foregroundColor: scheme.onPrimaryContainer,
                    child: const Icon(Icons.verified_user_outlined),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text(tr(c, 'mozCaptchaTitle'), style: Theme.of(c).textTheme.titleLarge)),
                ]),
                const SizedBox(height: 12),
                Text(tr(c, 'mozCaptchaHelp'), style: Theme.of(c).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant)),
                const SizedBox(height: 16),
                // The picture is drawn as large as the dialog allows (the original is small), on a light ground whatever the theme.
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    color: Colors.white,
                    constraints: const BoxConstraints(minHeight: 140),
                    padding: const EdgeInsets.all(12),
                    alignment: Alignment.center,
                    child: bytes == null
                        ? const Icon(Icons.broken_image_outlined, size: 48, color: Colors.black45)
                        : Image.memory(bytes,
                            width: double.infinity,
                            fit: BoxFit.fitWidth,
                            filterQuality: FilterQuality.medium,
                            errorBuilder: (_, __, ___) => const Icon(Icons.broken_image_outlined, size: 48, color: Colors.black45)),
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: input,
                  autofocus: true,
                  textAlign: TextAlign.center,
                  textDirection: TextDirection.ltr,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.done,
                  style: const TextStyle(fontSize: 26, letterSpacing: 6, fontWeight: FontWeight.w600),
                  decoration: InputDecoration(
                    labelText: tr(c, 'mozCaptchaLabel'),
                    filled: true,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onSubmitted: (v) => Navigator.pop(c, v.trim()),
                ),
                const SizedBox(height: 20),
                Row(children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(c),
                      child: Text(MaterialLocalizations.of(c).cancelButtonLabel),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.pop(c, input.text.trim()),
                      child: Text(tr(c, 'mozConfirm')),
                    ),
                  ),
                ]),
              ]),
            ),
          ),
        );
      },
    );
    input.dispose();
    return answer == null || answer.isEmpty ? null : answer;
  }

  @override
  void dispose() {
    if (moz.captchaPrompt == _askCaptcha) moz.captchaPrompt = null;
    super.dispose();
  }

  /// Asks for the e-mail and the password of a Firefox account (null when the user gives up). Nothing of them is kept here.
  Future<(String, String)?> _askEmailPassword() async {
    final email = TextEditingController();
    final password = TextEditingController();
    var show = false;
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setState) => AlertDialog(
          title: Text(tr(c, 'mozWithEmail')),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: email,
                autofocus: true,
                keyboardType: TextInputType.emailAddress,
                textDirection: TextDirection.ltr,
                autocorrect: false,
                enableSuggestions: false,
                autofillHints: const [AutofillHints.email],
                decoration: InputDecoration(labelText: tr(c, 'mozEmail'), border: const OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: password,
                obscureText: !show,
                textDirection: TextDirection.ltr,
                autocorrect: false,
                enableSuggestions: false,
                onSubmitted: (_) => Navigator.pop(c, (email.text, password.text)),
                decoration: InputDecoration(
                  labelText: tr(c, 'mozPassword'),
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(show ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                    onPressed: () => setState(() => show = !show),
                  ),
                ),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: Text(MaterialLocalizations.of(c).cancelButtonLabel)),
            FilledButton(onPressed: () => Navigator.pop(c, (email.text, password.text)), child: Text(tr(c, 'mozSignIn'))),
          ],
        ),
      ),
    );
    email.dispose();
    password.dispose();
    return result;
  }

  Future<void> _signInWithEmail() async {
    final got = await _askEmailPassword();
    if (got == null || got.$1.trim().isEmpty || got.$2.isEmpty) return;
    await _signIn(got.$1, got.$2);
  }

  Future<void> _signIn(String email, String password) async {
    var step = await moz.signIn(email, password);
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
    await moz.signInWithBrowser(title: title, close: close, other: other);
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
    // A flag of "no limit" is not taken for the truth: the account has a quota (see the text above), Mozilla just did not give it.
    if (q.unlimited) return tr(context, 'mozQuotaUnknown');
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
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!moz.hasAccount)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 12, bottom: 6),
            child: Text(tr(context, 'mozSecAccount'), style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w600)),
          ),
        FilledButton.tonalIcon(
          onPressed: busy ? null : () => _addAccountSheet(retry: retry),
          icon: busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.person_add_alt_1_outlined),
          label: Text(tr(context, 'mozSecAdd')),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        ),
      ]),
    );
  }

  /// The ways to add an account, one tap each: Mozilla's own page, the e-mail and the password, a refresh token.
  Future<void> _addAccountSheet({required bool retry}) async {
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(tr(c, 'mozSecAdd'), style: Theme.of(c).textTheme.titleLarge),
            ),
          ),
          if (moz.canSignInInBrowser)
            ListTile(
              leading: const Icon(Icons.open_in_browser),
              title: Text(tr(c, 'mozBrowserSignIn')),
              subtitle: Text(tr(c, 'mozBrowserDesc'), maxLines: 3, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(c, 'browser'),
            ),
          if (moz.canSignInInBrowser && retry)
            ListTile(
              leading: const Icon(Icons.autorenew),
              title: Text(tr(c, 'mozBrowserOther')),
              onTap: () => Navigator.pop(c, 'other'),
            ),
          ListTile(
            leading: const Icon(Icons.alternate_email),
            title: Text(tr(c, 'mozWithEmail')),
            onTap: () => Navigator.pop(c, 'email'),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: Text(tr(c, 'mozTokenOption')),
            onTap: () => Navigator.pop(c, 'token'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!mounted) return;
    switch (pick) {
      case 'browser':
        await _browserSignIn();
      case 'other':
        await _browserSignIn(other: true);
      case 'email':
        await _signInWithEmail();
      case 'token':
        await _askToken();
    }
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
            trailing: PopupMenuButton<String>(
              enabled: !moz.busy,
              onSelected: (v) {
                if (v == 'use') moz.setActive(a.id);
                if (v == 'remove') _removeAccount(a);
              },
              itemBuilder: (c) => [
                if (a.id != moz.active?.id)
                  PopupMenuItem(value: 'use', child: Text(tr(c, 'mozUseAccount'))),
                PopupMenuItem(value: 'remove', child: Text(tr(c, 'mozRemoveAccount'), style: TextStyle(color: scheme.error))),
              ],
            ),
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
      _signInForm(context),
      if (places.isNotEmpty)
        // The place is one dropdown (the list was long and filled the page).
        _section(context, tr(context, 'mozSecServer'), [
          Padding(
            padding: const EdgeInsets.all(16),
            child: DropdownButtonFormField<String>(
              isExpanded: true,
              value: places.any((p) => p.code == moz.country) ? moz.country : null,
              decoration: InputDecoration(
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              ),
              menuMaxHeight: 420,
              borderRadius: BorderRadius.circular(16),
              items: [
                for (final p in places)
                  DropdownMenuItem(
                    value: p.code,
                    child: FlagName(
                      p.code == mozillaRecommendedCode
                          ? tr(context, 'mozRecommended')
                          : '${mozillaFlag(p.code)} ${p.name}'.trim(),
                    ),
                  ),
              ],
              onChanged: moz.busy ? null : (v) => v == null ? null : moz.setCountry(v),
            ),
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
              if (moz.hasAccount) _account(context) else _signInForm(context),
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
