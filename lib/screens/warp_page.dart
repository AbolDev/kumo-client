import 'package:flutter/material.dart';

import '../widgets/option_tile.dart' show ErrorDetail, SettingsCard, SettingsHeading, SettingsScaffold, SwitchOption, TileGuard;
import '../widgets/prompt_dialog.dart';
import '../widgets/ways_sheet.dart';
import '../widgets/kumo_mark.dart';

import '../core/net_options.dart' show fingerprints;
import '../core/proxy_config.dart' show parseLink;
import '../core/usage_stats.dart' show formatBytes;
import '../core/warp/warp_register.dart' show WarpAccount, parseWarpAccount, warpLicenseOf, zeroTrustTeamOf;
import '../core/warp/warp_store.dart';
import '../l10n/extra.dart';
import '../state/app_state.dart';
import '../state/warp_controller.dart';
import 'network_settings.dart' show pickChain;

/// The progress of the making of a WARP account: a bar and how far it is, with a word that it can take a while.
class WarpSetupProgress extends StatelessWidget {
  const WarpSetupProgress({super.key, required this.value});

  /// 0 to 1.
  final double value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final percent = (value * 100).round().clamp(0, 100);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(value: value <= 0 ? null : value, minHeight: 6),
      ),
      const SizedBox(height: 6),
      Text(tr(context, 'warpSetupProgress', {'percent': percent}),
          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
    ]);
  }
}

/// Cloudflare WARP: makes the account on this device, puts the server in the list, and lets the user
/// switch to another way of connecting or fetch newer methods.
class WarpPage extends StatefulWidget {
  const WarpPage({super.key, required this.state});

  final AppState state;

  @override
  State<WarpPage> createState() => _WarpPageState();
}

class _WarpPageState extends State<WarpPage> {
  WarpController get warp => widget.state.warp;

  @override
  void initState() {
    super.initState();
    warp.load();
  }

  Future<void> _remove() async {
    final ok = await showConfirm(context,
        title: tr(context, 'warpRemoveAsk'),
        icon: Icons.delete_outline,
        confirm: tr(context, 'warpRemove'),
        destructive: true);
    if (ok) await warp.remove();
  }

  /// Asks for a WARP+ license key; WARP is bound to it when the key has the shape of one.
  Future<void> _askLicense() async {
    final bad = tr(context, 'warpLicenseBad');
    final values = await showForm(
      context,
      title: tr(context, 'warpLicense'),
      icon: Icons.workspace_premium_outlined,
      message: tr(context, 'warpLicenseHelp'),
      confirm: tr(context, 'warpLicenseApply'),
      fields: [
        PromptField(
          label: tr(context, 'warpLicenseKey'),
          hint: 'xxxxxxxx-xxxxxxxx-xxxxxxxx',
          initial: warp.license,
          ltr: true,
        ),
      ],
      check: (v) async => warpLicenseOf(v.first) == null ? PromptProblem(bad) : null,
    );
    final key = values == null ? null : warpLicenseOf(values.first);
    if (key != null) await warp.setLicense(key);
  }

  /// Asks for the keys of an account the user has (a WireGuard profile, or JSON) and uses them in place of one made here.
  Future<void> _askImport() async {
    WarpAccount? account;
    final values = await showForm(
      context,
      title: tr(context, 'warpImport'),
      icon: Icons.vpn_key_outlined,
      message: tr(context, 'warpImportHelp'),
      confirm: tr(context, 'warpImportUse'),
      fields: [
        PromptField(
          label: tr(context, 'warpImportText'),
          hint: 'PrivateKey = …\nAddress = 172.16.0.2/32, 2606:4700:…/128',
          lines: 5,
          maxLines: 8,
          ltr: true,
        ),
        PromptField(label: tr(context, 'warpImportReservedLabel'), hint: '12, 34, 56', ltr: true),
      ],
      check: (v) async {
        final r = parseWarpAccount(v[0], reserved: v[1]);
        account = r.account;
        return r.account == null ? PromptProblem(tr(context, r.problem ?? 'warpImportEmpty'), field: 0) : null;
      },
    );
    final keys = values == null ? null : account;
    if (keys != null) await warp.importAccount(keys);
  }

  /// Asks for the team and the Service Token of an organization (Cloudflare One / Zero Trust) and enrols this device in it.
  Future<void> _askOrg() async {
    final teamBad = tr(context, 'warpOrgTeamBad');
    final tokenBad = tr(context, 'warpOrgTokenBad');
    final values = await showForm(
      context,
      title: tr(context, 'warpOrg'),
      icon: Icons.business_outlined,
      message: tr(context, 'warpOrgHelp'),
      confirm: tr(context, 'warpOrgJoin'),
      fields: [
        PromptField(label: tr(context, 'warpOrgTeam'), hint: 'my-team', initial: warp.org, ltr: true),
        PromptField(label: tr(context, 'warpOrgId'), hint: 'xxxxxxxx.access', ltr: true),
        PromptField(label: tr(context, 'warpOrgSecret'), secret: true),
      ],
      check: (v) async {
        if (zeroTrustTeamOf(v[0]) == null) return PromptProblem(teamBad, field: 0);
        if (v[1].trim().isEmpty || v[2].trim().isEmpty) return PromptProblem(tokenBad, field: 2);
        return null;
      },
    );
    if (values != null) await warp.joinOrganization(values[0], values[1], values[2]);
  }

  /// How the account of one's own stands, for the line under its button: what is in use (null when nothing is).
  String? _ownSummary() {
    final parts = [
      if (warp.license.isNotEmpty)
        tr(context, 'warpLicenseSet', {'key': '••••-${warp.license.substring(warp.license.length - 4)}'}),
      if (warp.org.isNotEmpty) tr(context, 'warpOrgOn', {'team': warp.org}),
      if (warp.imported) tr(context, 'warpImportOn'),
    ];
    return parts.isEmpty ? null : parts.join('\n');
  }

  /// The three ways to use an account of one's own, behind one button: each says how it stands now.
  Future<void> _ownAccount() => showWays(
        context,
        title: tr(context, 'warpSecOwn'),
        ways: [
          Way(
            icon: Icons.workspace_premium_outlined,
            title: tr(context, 'warpLicense'),
            description: warp.license.isEmpty
                ? tr(context, 'warpLicenseDesc')
                : tr(context, 'warpLicenseSet', {'key': '••••-${warp.license.substring(warp.license.length - 4)}'}),
            onTap: _askLicense,
          ),
          Way(
            icon: Icons.business_outlined,
            title: tr(context, 'warpOrg'),
            description: warp.org.isEmpty ? tr(context, 'warpOrgDesc') : tr(context, 'warpOrgOn', {'team': warp.org}),
            onTap: _askOrg,
          ),
          Way(
            icon: Icons.vpn_key_outlined,
            title: tr(context, 'warpImport'),
            description: warp.imported ? tr(context, 'warpImportOn') : tr(context, 'warpImportDesc'),
            onTap: _askImport,
          ),
        ],
      );

  /// The uTLS fingerprint of the MASQUE ways over HTTP/2 (some networks cut one name of client and pass another).
  Future<void> _pickFingerprint() async {
    final now = warp.masqueFingerprint;
    final picked = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(tr(c, 'warpFingerprint')),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(tr(c, 'warpFingerprintDesc'), style: Theme.of(c).textTheme.bodySmall),
          ),
          for (final f in fingerprints)
            ListTile(
              selected: f == now,
              title: Text(f.isEmpty ? tr(c, 'warpFingerprintDefault') : f, textDirection: TextDirection.ltr),
              trailing: f == now ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(c, f),
            ),
        ],
      ),
    );
    if (picked != null && picked != now) await warp.setMasqueFingerprint(picked);
  }

  /// A titled card of rows: the page is made of these, so that what belongs together reads together.
  List<Widget> _section(BuildContext context, String title, List<Widget> rows) =>
      [SettingsHeading(title), SettingsCard(children: rows)];

  /// One of the two scans: its row, and under it, while it runs, what it is doing (a bar, how many ways were
  /// tried and answered, about how long is left, the fastest so far, the last ways tried and a button to stop),
  /// and when it is over, the ways that answered or that none did.
  Widget _scanTile(BuildContext context, {required bool wide}) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final running = warp.scanning && warp.scanIsWide == wide;
    final last = !warp.scanning && warp.scanIsWide == wide;
    final small = text.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    Widget way(({String text, int ms}) r, {bool inUse = false}) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(children: [
            Icon(r.ms >= 0 ? Icons.check_circle : Icons.cancel_outlined,
                size: 16, color: r.ms >= 0 ? Colors.green : scheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(r.text,
                  textDirection: TextDirection.ltr,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
            ),
            if (inUse)
              Container(
                margin: const EdgeInsetsDirectional.only(end: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: BorderRadius.circular(10)),
                child: Text(tr(context, 'warpScanInUse'),
                    style: text.labelSmall?.copyWith(color: scheme.onPrimaryContainer)),
              ),
            Text(r.ms >= 0 ? '${r.ms} ms' : tr(context, 'warpScanNoAnswer'),
                textDirection: r.ms >= 0 ? TextDirection.ltr : null, style: small),
          ]),
        );

    final details = <Widget>[];
    if (running) {
      final done = warp.scanDone, total = warp.scanTotal;
      String status = tr(context, 'warpScanStatus', {'done': done, 'total': total, 'ok': warp.scanAnswered});
      final started = warp.scanStarted;
      if (started != null && done > 0 && done < total) {
        final perTry = DateTime.now().difference(started).inMilliseconds / done;
        status += ' · ${tr(context, 'warpScanLeft', {'s': (perTry * (total - done) / 1000).ceil()})}';
      }
      final best = warp.scanBest;
      details.addAll([
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: total == 0 ? null : done / total, minHeight: 6),
        ),
        const SizedBox(height: 8),
        Text(status, style: small),
        if (best != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(tr(context, 'warpScanBest', {'way': best.text, 'ms': best.ms}),
                style: text.bodySmall?.copyWith(color: Colors.green, fontWeight: FontWeight.w600)),
          ),
        for (final r in warp.scanRecent) way(r),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton.icon(
            onPressed: warp.cancelScan,
            icon: const Icon(Icons.stop_circle_outlined, size: 18),
            label: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
        ),
      ]);
    } else if (last && warp.scanFailed) {
      details.add(Text(tr(context, 'warpScanNone'), style: text.bodySmall?.copyWith(color: scheme.error)));
    } else if (last && warp.scanResults.isNotEmpty) {
      details.addAll([
        Text(tr(context, 'warpScanFound'), style: small?.copyWith(fontWeight: FontWeight.w600)),
        for (final (i, r) in warp.scanResults.indexed) way(r, inUse: i == 0),
      ]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      TileGuard(ListTile(
        leading: running
            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(wide ? Icons.travel_explore : Icons.radar),
        title: Text(running
            ? tr(context, 'warpScanning', {'done': warp.scanDone, 'total': warp.scanTotal})
            : tr(context, wide ? 'warpScanWide' : 'warpScan')),
        subtitle: Text(tr(context, wide ? 'warpScanWideDesc' : 'warpScanDesc')),
        onTap: warp.busy || warp.scanning ? null : (wide ? warp.scanWide : warp.scan),
      )),
      if (details.isNotEmpty)
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(56, 0, 16, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: details),
        ),
    ]);
  }

  String? _updateText(BuildContext context) => switch (warp.lastUpdate) {
        WarpUpdateResult.updated => tr(context, 'warpUpdated'),
        WarpUpdateResult.current => tr(context, 'warpCurrent'),
        WarpUpdateResult.failed => tr(context, 'warpFailed'),
        WarpUpdateResult.needsNewerApp => tr(context, 'warpNeedsApp'),
        null => null,
      };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
        listenable: Listenable.merge([widget.state, warp]),
        builder: (context, _) {
          final p = warp.profile;
          final chosen = warp.isChosen;
          final language = Localizations.localeOf(context).languageCode;
          final note = warp.note(language);
          final update = _updateText(context);
          return SettingsScaffold(
            title: tr(context, 'warpTitle'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Text(tr(context, 'warpDesc'),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant)),
              ),
              if (!warp.hasAccount)
                FilledButton.icon(
                  onPressed: warp.busy || p == null ? null : warp.setUp,
                  icon: warp.busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const KumoMark(size: 20),
                  label: Text(tr(context, warp.busy ? 'warpSettingUp' : 'warpSetUp')),
                ),
              // The sign-up tries several ways of reaching Cloudflare and can take a while: the bar shows it moves.
              if (warp.setupProgress != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12, bottom: 4),
                  child: WarpSetupProgress(value: warp.setupProgress!),
                ),
              if (warp.hasAccount) ...[
                SettingsCard(children: [
                  Column(children: [
                    ListTile(
                      leading: const Icon(Icons.check_circle_outline),
                      title: Text(tr(context, 'warpReady')),
                    ),
                    if (!chosen)
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(end: 12, bottom: 8),
                          child: TextButton(
                              onPressed: warp.choose, child: Text(tr(context, 'warpChoose'))),
                        ),
                      ),
                  ]),
                ]),
                if (warp.error != null) ErrorDetail(warp.error!),
                // Finding a way that works: every method is a server of the WARP group on the main screen (tested
                // and picked there); these move the one in use to another address or port.
                ..._section(context, tr(context, 'warpSecWays'), [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text(tr(context, 'warpWaysHint'),
                        style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13)),
                  ),
                  // The scans: every way of the profile, or addresses outside it; the fastest that answers is used.
                  _scanTile(context, wide: false),
                  if (warp.org.isEmpty) _scanTile(context, wide: true),
                ]),
                ..._section(context, tr(context, 'warpSecMore'), [
                  // Two hops: WARP is reached through another server (the same setting as the proxy chain of the
                  // network options). The chain is for the WireGuard ways: the MASQUE ones go through Xray, which
                  // does not take it.
                  ListTile(
                    leading: const Icon(Icons.alt_route),
                    title: Text(tr(context, 'warpChain')),
                    subtitle: Text(widget.state.net.chain.isEmpty
                        ? tr(context, 'warpChainDesc')
                        : (parseLink(widget.state.net.chain)?.name ?? tr(context, 'chainNone'))),
                    trailing: widget.state.net.chain.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => widget.state.updateNet((o) => o.chain = ''),
                          ),
                    onTap: warp.busy || warp.scanning ? null : () => pickChain(context, widget.state),
                  ),
                  if (widget.state.net.chain.isNotEmpty && (warp.currentMethod ?? '').startsWith('masque'))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Text(tr(context, 'warpChainMasque'), style: TextStyle(color: scheme.error)),
                    ),
                  ListTile(
                    leading: const Icon(Icons.fingerprint),
                    title: Text(tr(context, 'warpFingerprint')),
                    subtitle: Text(
                      warp.masqueFingerprint.isEmpty
                          ? tr(context, 'warpFingerprintDefault')
                          : warp.masqueFingerprint,
                      textDirection: TextDirection.ltr,
                    ),
                    onTap: warp.busy || warp.scanning ? null : _pickFingerprint,
                  ),
                  // AmneziaWG: the name is shown, so that the user knows what WARP is reached with and that it is supported.
                  if (warp.org.isEmpty)
                  SwitchOption(
                    secondary: const Icon(Icons.shield_moon_outlined),
                    title: Text(tr(context, 'warpAmnezia')),
                    subtitle: Text(tr(context, 'warpAmneziaDesc')),
                    value: warp.amnezia,
                    onChanged: warp.busy || warp.scanning ? null : warp.setAmnezia,
                  ),
                  if (warp.org.isEmpty)
                  SwitchOption(
                    secondary: const Icon(Icons.layers_outlined),
                    title: Text(tr(context, 'warpInWarp')),
                    subtitle: Text(tr(context, 'warpInWarpDesc')),
                    value: warp.inWarp,
                    onChanged: warp.busy || warp.scanning ? null : warp.setInWarp,
                  ),
                ]),
                ..._section(context, tr(context, 'warpUsed'), [
                  ListTile(
                    leading: const Icon(Icons.arrow_downward),
                    title: Text(tr(context, 'warpDown')),
                    subtitle: Text(formatBytes(widget.state.warpUsage[0]), textDirection: TextDirection.ltr),
                  ),
                  ListTile(
                    leading: const Icon(Icons.arrow_upward),
                    title: Text(tr(context, 'warpUp')),
                    subtitle: Text(formatBytes(widget.state.warpUsage[1]), textDirection: TextDirection.ltr),
                  ),
                  ListTile(
                    leading: const Icon(Icons.swap_vert),
                    title: Text(tr(context, 'warpTotal')),
                    subtitle: Text(formatBytes(widget.state.warpUsage[0] + widget.state.warpUsage[1]),
                        textDirection: TextDirection.ltr),
                  ),
                ]),
              ],
              if (!warp.hasAccount && warp.error != null) ErrorDetail(warp.error!),
              // An account of the user's own: a WARP+ license key, or the keys of an account made elsewhere.
              // An account of the user's own: a WARP+ license key, a team of an organization or the keys of an account made
              // elsewhere: three ways behind one button, each saying how it stands.
              const SettingsHeading(null),
              SettingsCard(children: [
                ListTile(
                  leading: const Icon(Icons.manage_accounts_outlined),
                  title: Text(tr(context, 'warpSecOwn')),
                  subtitle: _ownSummary() == null ? null : Text(_ownSummary()!),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: warp.busy || warp.scanning ? null : _ownAccount,
                ),
              ]),
              ..._section(context, tr(context, 'warpSecProfile'), [
                ListTile(
                  leading: warp.busy && warp.hasAccount
                      ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.sync),
                  title: Text(tr(context, 'warpUpdate')),
                  subtitle: Text([
                    if (p != null)
                      tr(context, 'warpProfileInfo', {
                        'version': p.version,
                        'source': tr(context, warp.store.source == 'saved' ? 'warpDownloaded' : 'warpBuiltIn'),
                      }),
                    if (update != null) update,
                  ].join('\n')),
                  onTap: warp.busy ? null : warp.updateProfile,
                ),
                if (note != null && note.isNotEmpty)
                  ListTile(
                    leading: const Icon(Icons.info_outline),
                    title: Text(tr(context, 'warpNote', {'text': note})),
                  ),
                if (warp.hasAccount)
                  ListTile(
                    leading: Icon(Icons.delete_outline, color: scheme.error),
                    title: Text(tr(context, 'warpRemove'), style: TextStyle(color: scheme.error)),
                    onTap: warp.busy ? null : _remove,
                  ),
              ]),
            ],
          );
        },
    );
  }
}
