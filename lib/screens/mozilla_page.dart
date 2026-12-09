import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/chain.dart' show ChainRule;
import '../core/mozilla/mozilla_client.dart' show MozillaQuota, mozillaRelayAddress;
import '../core/usage_stats.dart' show formatBytes;
import '../l10n/extra.dart';
import '../state/app_state.dart';
import '../state/mozilla_controller.dart';
import '../widgets/option_tile.dart';
import '../widgets/prompt_dialog.dart';
import '../widgets/ways_sheet.dart';
import 'chain_sheet.dart';

/// What went wrong last in the words of the app (null for nothing), with no technical detail after it: for the places that are
/// short. The detail is shown small on the page of the Firefox VPN.
String? mozillaErrorShort(BuildContext context, MozillaController moz) {
  final key = moz.errorKey;
  return key == null ? null : tr(context, key);
}

/// The Firefox VPN: signs in to Firefox accounts and shows their quota (the servers themselves are a group of the main
/// screen, tested and picked there). Each account has its own way to sign out.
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

  @override
  void dispose() {
    if (moz.captchaPrompt == _askCaptcha) moz.captchaPrompt = null;
    super.dispose();
  }

  /// Shows the picture of the CAPTCHA that Mozilla's edge asks for and returns what the user types (null when they give up).
  Future<String?> _askCaptcha(String image) async {
    if (!mounted) return null;
    Uint8List? bytes;
    try {
      bytes = base64Decode(image.substring(image.indexOf(',') + 1));
    } catch (_) {
      bytes = null;
    }
    // The picture is drawn as large as the dialog allows (the original is small), on a light ground whatever the theme.
    final picture = ClipRRect(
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
    );
    final values = await showForm(
      context,
      title: tr(context, 'mozCaptchaTitle'),
      icon: Icons.verified_user_outlined,
      message: tr(context, 'mozCaptchaHelp'),
      extra: picture,
      confirm: tr(context, 'mozConfirm'),
      fields: [PromptField(label: tr(context, 'mozCaptchaLabel'), code: true, ltr: true)],
    );
    final answer = values?.first.trim();
    return answer == null || answer.isEmpty ? null : answer;
  }

  /// Asks for the e-mail and the password of a Firefox account (null when the user gives up). Nothing of them is kept here.
  Future<void> _signInWithEmail() async {
    final values = await showForm(
      context,
      title: tr(context, 'mozWithEmail'),
      icon: Icons.alternate_email,
      confirm: tr(context, 'mozSignIn'),
      fields: [
        PromptField(label: tr(context, 'mozEmail'), keyboard: TextInputType.emailAddress),
        PromptField(label: tr(context, 'mozPassword'), secret: true),
      ],
    );
    if (values == null || values[0].trim().isEmpty || values[1].isEmpty) return;
    await _signIn(values[0], values[1]);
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
    if (!mounted) return null;
    final code = await showPrompt(
      context,
      title: tr(context, 'mozCodeTitle'),
      icon: Icons.mark_email_read_outlined,
      message: tr(context, unblock ? 'mozUnblockHelp' : 'mozCodeHelp'),
      label: tr(context, 'mozCodeLabel'),
      confirm: tr(context, 'mozConfirm'),
      code: true,
      ltr: true,
    );
    final text = code?.trim();
    return text == null || text.isEmpty ? null : text;
  }

  /// Asks for a refresh token of a Firefox account, which is used in place of the e-mail and the password.
  Future<void> _askToken() async {
    final token = await showPrompt(
      context,
      title: tr(context, 'mozTokenOption'),
      icon: Icons.key_outlined,
      message: tr(context, 'mozTokenHelp'),
      label: tr(context, 'mozTokenLabel'),
      confirm: tr(context, 'mozTokenUse'),
      lines: 3,
      ltr: true,
    );
    final text = token?.trim();
    if (text != null && text.isNotEmpty) await moz.useToken(text);
  }

  /// Mozilla's own sign-in page in the app: it shows its checks itself, and the app gets the tokens without ever seeing the password.
  Future<void> _browserSignIn({bool other = false}) async {
    final title = tr(context, 'mozBrowserTitle');
    final close = tr(context, 'mozBrowserClose');
    await moz.signInWithBrowser(title: title, close: close, other: other);
  }

  /// Signs out of one account (the others stay).
  Future<void> _signOut(MozillaAccount a) async {
    final who = a.email.isEmpty ? tr(context, 'mozSignedInToken') : a.email;
    final ok = await showConfirm(
      context,
      title: tr(context, 'mozSignOut'),
      icon: Icons.logout,
      message: tr(context, 'mozRemoveAccountAsk', {'who': who}),
      confirm: tr(context, 'mozSignOut'),
      destructive: true,
    );
    if (ok) await moz.removeAccount(a.id);
  }

  /// The relay (see tools/mozilla-relay): an address that the calls to Mozilla go through, for a network that blocks them.
  Future<void> _askRelay() async {
    final address = await showPrompt(
      context,
      title: tr(context, 'mozRelay'),
      icon: Icons.alt_route,
      message: tr(context, 'mozRelayHelp'),
      label: tr(context, 'mozRelayLabel'),
      hint: 'https://kumo-mozilla-relay.example.workers.dev',
      initial: moz.relay,
      keyboard: TextInputType.url,
      confirm: tr(context, 'mozConfirm'),
      check: (v) async {
        final text = v.trim();
        return text.isNotEmpty && mozillaRelayAddress(text) == null ? tr(context, 'mozRelayBad') : null;
      },
    );
    if (address != null) await moz.setRelay(address.trim());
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

  /// The ways to add an account, one tap each: Mozilla's own page, the e-mail and the password, a refresh token.
  Future<void> _addAccountSheet({required bool retry}) async {
    await showWays(
      context,
      title: tr(context, 'mozSecAdd'),
      ways: [
        if (moz.canSignInInBrowser)
          Way(
            icon: Icons.open_in_browser,
            title: tr(context, 'mozBrowserSignIn'),
            description: tr(context, 'mozBrowserDesc'),
            onTap: () => _browserSignIn(),
          ),
        if (moz.canSignInInBrowser && retry)
          Way(icon: Icons.autorenew, title: tr(context, 'mozBrowserOther'), onTap: () => _browserSignIn(other: true)),
        Way(icon: Icons.alternate_email, title: tr(context, 'mozWithEmail'), onTap: _signInWithEmail),
        Way(icon: Icons.key_outlined, title: tr(context, 'mozTokenOption'), onTap: _askToken),
      ],
    );
  }

  Widget _error(BuildContext context, String error, String detail) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TonalCard(
        color: scheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.error_outline, color: scheme.onErrorContainer),
                const SizedBox(width: 12),
                Expanded(child: Text(error, style: TextStyle(color: scheme.onErrorContainer))),
              ]),
            ),
            if (moz.errorTriedCut)
              Padding(
                padding: const EdgeInsets.fromLTRB(52, 6, 16, 0),
                child: Text(tr(context, 'mozNetTried'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer)),
              ),
            // What carried the answer, for whoever reports it: small, at most three lines, and it can be selected and copied.
            if (detail.isNotEmpty) ErrorDetail(detail),
          ]),
        ),
      ),
    );
  }

  Widget _accountTile(BuildContext context, MozillaAccount a) {
    final scheme = Theme.of(context).colorScheme;
    final active = a.id == moz.active?.id;
    final subtitle = a.errorKey != null
        ? Text(tr(context, a.errorKey!), style: TextStyle(color: scheme.error))
        : (a.pass?.quota == null ? null : Text(_quotaText(context, a.pass!.quota!)));
    return ListTile(
      leading: Icon(active ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: active ? scheme.primary : null),
      title: Text(a.email.isEmpty ? tr(context, 'mozSignedInToken') : a.email, textDirection: TextDirection.ltr),
      subtitle: subtitle,
      // Every account has its own way out.
      trailing: IconButton(
        tooltip: tr(context, 'mozSignOut'),
        icon: Icon(Icons.logout, color: scheme.error),
        onPressed: moz.busy ? null : () => _signOut(a),
      ),
      onTap: moz.busy || active ? null : () => moz.setActive(a.id),
    );
  }

  Widget _accounts(BuildContext context) {
    final busy = moz.busy;
    // After a browser sign-in that ended badly, the other way the page can hand the code over is offered.
    final retry = moz.errorKey == 'mozBrowserRefused' || moz.errorKey == 'mozBrowserFailed';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsHeading(tr(context, moz.accounts.length > 1 ? 'mozSecAccounts' : 'mozSecAccount')),
      if (moz.hasAccount) ...[
        SettingsCard(children: [for (final a in moz.accounts) _accountTile(context, a)]),
        const SizedBox(height: 12),
      ],
      FilledButton.tonalIcon(
        onPressed: busy ? null : () => _addAccountSheet(retry: retry),
        icon: busy
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.person_add_alt_1_outlined),
        label: Text(tr(context, 'mozSecAdd')),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
      ),
    ]);
  }

  Widget _controls(BuildContext context) {
    return SettingsCard(children: [
      ListTile(
        leading: const Icon(Icons.refresh),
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
    ]);
  }

  Widget _usage(BuildContext context) {
    final usage = widget.state.mozillaUsage;
    return SettingsCard(children: [
      ListTile(
        leading: const Icon(Icons.arrow_downward),
        title: Text(tr(context, 'warpDown')),
        subtitle: Text(formatBytes(usage[0]), textDirection: TextDirection.ltr),
      ),
      ListTile(
        leading: const Icon(Icons.arrow_upward),
        title: Text(tr(context, 'warpUp')),
        subtitle: Text(formatBytes(usage[1]), textDirection: TextDirection.ltr),
      ),
      ListTile(
        leading: const Icon(Icons.swap_vert),
        title: Text(tr(context, 'warpTotal')),
        subtitle: Text(formatBytes(usage[0] + usage[1]), textDirection: TextDirection.ltr),
      ),
    ]);
  }

  Widget _relay(BuildContext context) {
    return SettingsCard(children: [
      ListTile(
        leading: const Icon(Icons.alt_route),
        title: Text(tr(context, 'mozRelay')),
        subtitle: Text(moz.relay.isEmpty ? tr(context, 'mozRelayDesc') : moz.relay,
            textDirection: moz.relay.isEmpty ? null : TextDirection.ltr),
        trailing: moz.relay.isEmpty ? null : IconButton(icon: const Icon(Icons.close), onPressed: () => moz.setRelay('')),
        onTap: moz.busy ? null : _askRelay,
      ),
      // Two hops: the Firefox VPN is reached through another server, or leaves through one: the chain of its group (see
      // chain_sheet.dart; the one of the whole app is in the network settings).
      ListTile(
        leading: const Icon(Icons.link),
        title: Text(tr(context, 'chainMozRow')),
        subtitle: Text(chainSummary(context, widget.state.chains.groups[widget.state.mozillaGroup.id] ?? const ChainRule(),
            empty: 'chainMozDesc')),
        trailing: !widget.state.chains.groups.containsKey(widget.state.mozillaGroup.id)
            ? null
            : IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => widget.state.updateChains((b) => b.setGroup(widget.state.mozillaGroup.id, const ChainRule())),
              ),
        onTap: moz.busy ? null : () => showChainSheet(context, widget.state, ChainScope.group(widget.state.mozillaGroup)),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.state, moz]),
      builder: (context, _) {
        final error = mozillaErrorShort(context, moz);
        final detail = moz.errorKey == null ? '' : moz.errorDetail;
        return SettingsScaffold(
          title: tr(context, 'mozTitle'),
          children: [
            TonalCard(
              child: Padding(padding: const EdgeInsets.all(16), child: Text(tr(context, 'freeMozDesc'))),
            ),
            if (error != null) _error(context, error, detail),
            _accounts(context),
            if (moz.hasAccount) ...[
              const SettingsHeading(null),
              _controls(context),
              SettingsHeading(tr(context, 'mozUsed')),
              _usage(context),
            ],
            SettingsHeading(tr(context, 'mozSecNetwork')),
            _relay(context),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 20, 4, 0),
              child: Text('${tr(context, 'mozLimits')}\n\n${tr(context, 'mozUnofficial')}',
                  style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13)),
            ),
          ],
        );
      },
    );
  }
}
