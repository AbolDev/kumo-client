import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/app_icon.dart';
import '../core/build_flavor.dart';
import '../core/extra_options.dart';
import 'extra_options_sheet.dart';
import '../core/backup.dart';
import '../core/win_autostart.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/latency_tester.dart';
import '../core/net_options.dart' show certStores, logLevels;
import '../core/platform.dart';
import '../core/usage_stats.dart' show formatBytes;
import '../core/vpn_channel.dart';
import '../l10n/strings.dart';
import '../state/app_state.dart';
import '../l10n/extra.dart';
import '../widgets/prompt_dialog.dart';
import 'connections_page.dart';
import 'logs_page.dart';
import 'donate_page.dart';
import 'share_app_page.dart';
import '../widgets/option_tile.dart';
import 'network_settings.dart';
import 'privacy_page.dart';
import 'share_sheet.dart';
import 'sync_page.dart';
import 'update_dialog.dart';
import 'usage_page.dart';
import 'free_connections_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.state});

  final AppState state;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final _refresh = ValueNotifier<int>(0);
  final _search = TextEditingController();

  AppState get state => widget.state;

  @override
  void dispose() {
    _refresh.dispose();
    _search.dispose();
    super.dispose();
  }

  /// Edits the page used by the real delay test. Any answer counts as a reply, so the status
  /// code does not matter; a link is required.
  Future<void> _editDelayUrl(S t) async {
    final controller = TextEditingController(text: state.delayUrl);
    String? error;
    final saved = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, setLocal) {
          void submit() {
            final v = controller.text.trim();
            final uri = Uri.tryParse(v);
            final ok = (v.startsWith('http://') || v.startsWith('https://')) &&
                uri != null &&
                uri.host.isNotEmpty;
            if (ok) {
              Navigator.pop(dialog, v);
            } else {
              setLocal(() => error = t.invalidUrl);
            }
          }

          return AlertDialog(
            title: Text(t.delayUrlTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: controller,
                  autofocus: true,
                  textDirection: TextDirection.ltr,
                  keyboardType: TextInputType.url,
                  onSubmitted: (_) => submit(),
                  decoration: InputDecoration(border: const OutlineInputBorder(), errorText: error),
                ),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    icon: const Icon(Icons.restart_alt),
                    label: Text(t.resetDefault),
                    onPressed: () => controller.text = defaultDelayUrl,
                  ),
                ),
                Text(tr(context, 'delayUrlNote'), style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog), child: Text(t.cancel)),
              FilledButton(onPressed: submit, child: Text(t.save)),
            ],
          );
        },
      ),
    );
    controller.dispose();
    if (saved != null) {
      state.setDelayUrl(saved);
      _refresh.value++;
    }
  }

  Future<String?> _password(String title, {String? hint}) async {
    return showPrompt(
      context,
      icon: Icons.lock_outline,
      title: title,
      message: hint,
      label: S.of(context).password,
      secret: true,
    );
  }

  /// Runs [job] behind a spinner that blocks the screen until it is done.
  Future<T> _working<T>(Future<T> Function() job) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          const PopScope(canPop: false, child: Center(child: CircularProgressIndicator())),
    );
    try {
      return await job();
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
  }

  Future<void> _export() async {
    final password =
        await _password(tr(context, 'backupPassword'), hint: tr(context, 'backupNoPasswordWarn'));
    if (password == null) return;
    final text = await _working(() => state.exportBackup(password));
    final bytes = Uint8List.fromList(utf8.encode(text));
    final path = await FilePicker.platform
        .saveFile(fileName: 'kumo-backup.json', bytes: bytes, type: FileType.any);
    if (path != null && !Platform.isAndroid) await File(path).writeAsBytes(bytes);
    if (mounted && path != null) toast(context, tr(context, 'backupSaved'));
  }

  Future<void> _import() async {
    final picked = await FilePicker.platform.pickFiles(withData: true);
    final bytes = picked?.files.single.bytes;
    if (bytes == null) return;
    final text = utf8.decode(bytes, allowMalformed: true);
    if (!isBackup(text)) {
      if (mounted) toast(context, tr(context, 'backupWrongPassword'));
      return;
    }
    var password = '';
    if (backupIsEncrypted(text)) {
      if (!mounted) return;
      final p = await _password(tr(context, 'backupPasswordNeeded'));
      if (p == null) return;
      password = p;
    }
    // Working out the key takes a few seconds: a spinner shows that the app has not stopped.
    final ok = await _working(() => state.importBackup(text, password));
    if (mounted) {
      toast(context, tr(context, ok ? 'backupRestored' : 'backupWrongPassword'));
    }
  }

  /// Shows only the current choice in the list; tapping it opens the other options.
  Future<void> _choose<T>(
      String title, T current, Map<T, String> options, void Function(T) pick) async {
    final picked = await showDialog<({T value})>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: Text(title),
        children: [
          for (final e in options.entries)
            RadioListTile<T>(
              value: e.key,
              groupValue: current,
              title: Text(e.value),
              onChanged: (v) => Navigator.pop(dialog, (value: e.key)),
            ),
        ],
      ),
    );
    if (picked != null) pick(picked.value);
  }

  Future<void> _checkUpdate() => checkAndPrompt(context, silent: false);

  static Widget _iconImage(String id, double size) => AppIcon.isPicture(id)
      ? ClipRRect(
          borderRadius: BorderRadius.circular(size * 0.22),
          child: Image.asset(AppIcon.preview(id), width: size, height: size, filterQuality: FilterQuality.high),
        )
      // A disguise or no icon at all has no picture of its own.
      : SizedBox(width: size, height: size, child: Icon(Icons.visibility_off_outlined, size: size * 0.8));

  /// One icon of the picker; the one in use has a ring and a check mark.
  Widget _iconChoice(BuildContext dialog, String id, double size) {
    final scheme = Theme.of(dialog).colorScheme;
    final selected = id == state.appIcon;
    return InkWell(
      borderRadius: BorderRadius.circular(size * 0.28),
      onTap: () => Navigator.pop(dialog, id),
      child: Stack(clipBehavior: Clip.none, children: [
        Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(size * 0.28),
            border: Border.all(width: 2.5, color: selected ? scheme.primary : Colors.transparent),
          ),
          child: _iconImage(id, size - 13),
        ),
        if (selected)
          PositionedDirectional(
            end: -2,
            bottom: -2,
            child: Container(
              decoration: BoxDecoration(
                color: scheme.primary,
                shape: BoxShape.circle,
                border: Border.all(color: scheme.surfaceContainerHigh, width: 2),
              ),
              padding: const EdgeInsets.all(2),
              child: Icon(Icons.check, size: 16, color: scheme.onPrimary),
            ),
          ),
      ]),
    );
  }

  /// The app icons in groups; the one in use has a ring around it.
  Future<void> _pickAppIcon() async {
    final titles = [
      tr(context, 'appIconTeal'),
      tr(context, 'appIconColors'),
      tr(context, 'appIconClassic')
    ];
    final picked = await showDialog<String>(
      context: context,
      builder: (dialog) {
        return AlertDialog(
          title: Text(tr(context, 'appIcon')),
          contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          content: Builder(builder: (context) {
            // The icons share the whole width of the dialog (the screen less the dialog's
            // 40 margins and the 20 of padding on each side), three or more to a row.
            final width = (MediaQuery.sizeOf(dialog).width - 120).clamp(240.0, 440.0);
            const gap = 10.0;
            final cols = (width / 104).floor().clamp(3, 6);
            final size = (width - gap * (cols - 1)) / cols;
            return SizedBox(
              width: width,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (i, group) in AppIcon.groups.indexed) ...[
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 18, bottom: 10),
                        child: Text(titles[i], style: Theme.of(dialog).textTheme.titleSmall),
                      ),
                      Wrap(
                        spacing: gap,
                        runSpacing: gap,
                        children: [for (final id in group) _iconChoice(dialog, id, size)],
                      ),
                    ],
                  ],
                ),
              ),
            );
          }),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: Text(MaterialLocalizations.of(dialog).cancelButtonLabel)),
          ],
        );
      },
    );
    if (picked == null || picked == state.appIcon) return;
    await state.setAppIcon(picked);
    if (mounted && Platform.isAndroid) toast(context, tr(context, 'appIconAndroidNote'));
  }

  /// On Windows the language follows the PC, not a phone.
  String _systemLanguage(S t) => isDesktop ? tr(context, 'languageDevice') : t.languageSystem;

  /// "Off", "30 min", "512 MB", "2 GB": a value of the sleep timer (minutes) or of the daily cap (megabytes).
  String _limitText(int v, {required bool minutes}) {
    if (v <= 0) return tr(context, 'limitOff');
    if (minutes) return tr(context, 'limitMinutes', {'n': v});
    return v >= 1024 && v % 1024 == 0
        ? tr(context, 'limitGb', {'n': v ~/ 1024})
        : tr(context, 'limitMb', {'n': v});
  }

  /// A switch with its line under it; a long description is cut to two lines, the rest is behind the information button.
  Widget _switch(IconData icon, String key, bool value, String title, String desc) => InfoSwitchTile(
        icon: icon,
        title: title,
        description: desc,
        value: value,
        onChanged: (v) => state.setFlag(key, v),
      );

  /// A heading that splits a long list of rows into groups, each group in a card of its own.
  Widget _heading(BuildContext context, String key) => SettingsHeading(tr(context, key));

  /// A row of the Settings list; tapping it opens the section on its own page.
  _Section _section(IconData icon, String title, List<Widget> children) =>
      _Section(icon, title, children);

  /// The section at [path] (indexes into the list, then into each section's subsections).
  _Section _resolve(BuildContext context, List<int> path) {
    var list = _sections(context);
    late _Section s;
    for (final i in path) {
      s = list[i];
      list = s.subs;
    }
    return s;
  }

  /// Rows of one kind in a single rounded card, with thin lines between them.
  // The colours are read inside a Builder so the card follows a theme change (the theme fades
  // over a few frames, and the State's own context would keep the first of them).
  Widget _group(List<Widget> children) => Builder(builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return Card(
          elevation: 0,
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          color: scheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: scheme.outlineVariant),
          ),
          child: Column(children: [
            for (final (i, c) in children.indexed) ...[
              if (i > 0)
                Divider(height: 1, indent: 16, endIndent: 16, color: scheme.outlineVariant),
              c,
            ],
          ]),
        );
      });

  /// The rows in groups: each [SettingsHeading] among them starts a new card under its title; rows before the first one
  /// have no title.
  List<Widget> _groups(List<Widget> children) {
    final out = <Widget>[];
    var rows = <Widget>[];
    Widget? title;
    void flush() {
      if (rows.isNotEmpty) {
        if (title != null) out.add(title!);
        out.add(_group(rows));
      }
      rows = [];
      title = null;
    }

    for (final c in children) {
      if (c is SettingsHeading) {
        flush();
        title = c;
      } else {
        rows.add(c);
      }
    }
    flush();
    return out;
  }

  /// The line under a section of the menu, which says what is inside before it is opened.
  String? _describe(BuildContext context, IconData icon) {
    const lines = <(IconData, String)>[
      (Icons.rss_feed, 'setDescSubs'),
      (Icons.lan, 'setDescNetwork'),
      (Icons.monitor_heart_outlined, 'setDescLive'),
      (Icons.apps, 'setDescApp'),
      (Icons.receipt_long, 'setDescLogs'),
      (Icons.info_outline, 'setDescAbout'),
      (Icons.palette_outlined, 'setDescLook'),
      (Icons.memory, 'setDescCore'),
      (Icons.desktop_windows, 'setDescDesktop'),
      (Icons.backup_outlined, 'setDescBackup'),
    ];
    for (final (i, key) in lines) {
      if (i == icon) return tr(context, key);
    }
    return null;
  }

  /// Keeps the lists a comfortable width on a wide desktop window.
  Widget _page(List<Widget> children) => Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: children,
          ),
        ),
      );

  Widget _tile(List<int> path, _Section s) => Builder(builder: (tileContext) {
        final scheme = Theme.of(tileContext).colorScheme;
        final line = _describe(tileContext, s.icon);
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          leading: CircleAvatar(
            radius: 20,
            backgroundColor: scheme.primaryContainer,
            child: Icon(s.icon, size: 22, color: scheme.onPrimaryContainer),
          ),
          title: Text(s.title, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: line == null ? null : Text(line),
          trailing: Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
          onTap: () => Navigator.push(
            tileContext,
            MaterialPageRoute<void>(
              settings: const RouteSettings(name: '/SettingsSection'),
              // The page is built again on every change (state, theme, language), so the title,
              // the switches and the colours all follow it.
              builder: (_) => ListenableBuilder(
                listenable: Listenable.merge([state, _refresh]),
                builder: (context, _) {
                  final cur = _resolve(context, path);
                  return Scaffold(
                    appBar: AppBar(title: Text(cur.title)),
                    // The pages inside come first: they are the menu of the section, and below them the section's
                    // own options stand in groups.
                    body: _page([
                      if (cur.subs.isNotEmpty)
                        _group([
                          for (final (i, sub) in cur.subs.indexed) _tile([...path, i], sub),
                        ]),
                      if (cur.children.isNotEmpty && cur.subs.isNotEmpty) const SizedBox(height: 8),
                      ..._groups(cur.children),
                    ]),
                  );
                },
              ),
            ),
          ),
        );
      });
  List<_Section> _sections(BuildContext context) {
    final t = S.of(context);
    final modes = {
      ThemeMode.system: (t.themeSystem, Icons.brightness_auto),
      ThemeMode.light: (t.themeLight, Icons.light_mode),
      ThemeMode.dark: (t.themeDark, Icons.dark_mode),
    };
    final flat = [
      _section(Icons.rss_feed, t.subSettings, [
        _heading(context, 'setGrpUpdating'),
        _switch(Icons.sync, 'autoUpdateSubs', state.autoUpdateSubs, t.autoUpdateSubs, t.autoUpdateSubsDesc),
        _switch(Icons.rocket_launch_outlined, 'updateOnStartup', state.updateOnStartup, t.updateOnStartup, t.updateOnStartupDesc),
        ValueOption(
          icon: const Icon(Icons.timer_outlined),
          title: Text(tr(context, 'defaultInterval')),
          subtitle: Text(tr(context, 'defaultIntervalDesc')),
          value: tr(context, 'hoursShort').replaceAll('{n}', '${state.subInterval}'),
          onTap: () async {
            final v =
                await pickOption<int>(context, tr(context, 'defaultInterval'), state.subInterval, {
              for (final h in {1, 2, 3, 6, 12, 24, 48, 72, 168, state.subInterval}.toList()..sort())
                h: tr(context, 'hoursShort').replaceAll('{n}', '$h'),
            });
            if (v != null) state.setSubInterval(v);
          },
        ),
        _heading(context, 'setGrpChecks'),
        _switch(Icons.network_ping, 'measurePing', state.measurePing, tr(context, 'measurePing'),
            tr(context, 'measurePingDesc')),
        _switch(Icons.notifications_active_outlined, 'usageAlerts', state.usageAlerts, tr(context, 'usageAlerts'),
            tr(context, 'usageAlertsDesc')),
        _heading(context, 'setGrpSafety'),
        _switch(Icons.gpp_maybe_outlined, 'allowInsecure', state.allowInsecure, t.allowInsecure, t.allowInsecureDesc),
        _switch(Icons.public, 'showCollector', state.showCollector, t.showCollector, t.showCollectorDesc),
      ]),
      _section(Icons.apps, t.appSettings, [
        _heading(context, 'setGrpStarting'),
        _switch(Icons.power_settings_new, 'autoConnect', state.autoConnect, t.autoConnect, t.autoConnectDesc),
        ValueOption(
          icon: const Icon(Icons.bedtime_outlined),
          title: Text(tr(context, 'sleepTimer')),
          subtitle: Text(tr(context, 'sleepTimerDesc')),
          value: _limitText(state.sleepMinutes, minutes: true),
          onTap: () async {
            final v = await pickOption<int>(context, tr(context, 'sleepTimer'), state.sleepMinutes, {
              for (final m in {...AppState.sleepChoices, state.sleepMinutes}.toList()..sort())
                m: _limitText(m, minutes: true),
            });
            if (v != null) state.setSleepMinutes(v);
          },
        ),
        ValueOption(
          icon: const Icon(Icons.data_usage),
          title: Text(tr(context, 'dailyCap')),
          subtitle: Text('${tr(context, 'dailyCapDesc')}\n'
              '${tr(context, 'dailyCapUsed', {'n': formatBytes(state.usedToday)})}'),
          value: _limitText(state.dailyCapMb, minutes: false),
          onTap: () async {
            final v = await pickOption<int>(context, tr(context, 'dailyCap'), state.dailyCapMb, {
              for (final m in {...AppState.capChoices, state.dailyCapMb}.toList()..sort())
                m: _limitText(m, minutes: false),
            });
            if (v != null) state.setDailyCapMb(v);
          },
        ),
        _switch(Icons.restart_alt, 'restartOnChange', state.restartOnChange, t.restartOnChange, t.restartOnChangeDesc),
        if (Platform.isAndroid)
          ListTile(
            leading: const Icon(Icons.battery_saver),
            title: Text(t.batteryTitle),
            onTap: () async {
              if (await VpnChannel.batteryUnrestricted()) {
                if (context.mounted) toast(context, t.batteryDone);
              } else {
                await VpnChannel.requestBatteryExemption();
              }
            },
          ),
        _heading(context, 'setGrpAsking'),
        _switch(Icons.help_outline, 'confirmDelete', state.confirmDelete, t.confirmDelete, t.confirmDeleteDesc),
        SwitchOption(
          secondary: const Icon(Icons.bar_chart),
          value: state.usage.enabled,
          onChanged: (v) => state.usage.setEnabled(v),
          title: Text(tr(context, 'usageStats')),
          subtitle: Text(tr(context, 'usageStatsDesc')),
        ),
        FutureBuilder<String>(
          future: state.usage.code(),
          builder: (context, snap) {
            final id = snap.data;
            if (id == null) return const SizedBox.shrink();
            return ListTile(
              leading: const Icon(Icons.fingerprint),
              title: Text(tr(context, 'usageId')),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr(context, 'usageIdDesc')),
                  const SizedBox(height: 4),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: SelectableText(id,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                  ),
                ],
              ),
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: id));
                if (context.mounted) toast(context, t.copied);
              },
            );
          },
        ),
      ]),
      ...networkSections(context, state, _section).cast<_Section>(),
      if (isDesktop)
        _section(Icons.desktop_windows, tr(context, Platform.isWindows ? 'windows' : 'desktop'), [
          SwitchOption(
            secondary: const Icon(Icons.minimize),
            value: state.net.minimizeToTray,
            onChanged: (v) => state.updateNet((o) => o.minimizeToTray = v, reconnect: false),
            title: Text(tr(context, 'minimizeToTray')),
          ),
          SwitchOption(
            secondary: const Icon(Icons.play_circle_outline),
            value: state.net.startWithWindows,
            onChanged: (v) async {
              // The switch follows what really happened, not what was asked.
              final done = await WinAutostart.set(v);
              if (!done && v) {
                if (context.mounted) toast(context, tr(context, 'autostartUnsafe'));
                return;
              }
              await state.updateNet((o) => o.startWithWindows = v, reconnect: false);
            },
            title: Text(tr(context, Platform.isWindows ? 'startWithWindows' : 'startWithSystem')),
            subtitle: Text(
                tr(context, Platform.isWindows ? 'startWithWindowsDesc' : 'startWithSystemDesc')),
          ),
        ]),
      _section(Icons.palette_outlined, t.uiSettings, [
        _heading(context, 'setGrpLook'),
        // What is chosen stands at the end of the row, as in the other rows that open a choice.
        ValueOption(
          icon: Icon(modes[state.themeMode]!.$2),
          title: Text(t.uiMode),
          value: modes[state.themeMode]!.$1,
          trailing: const Icon(Icons.expand_more),
          onTap: () => _choose<ThemeMode>(
            t.uiMode,
            state.themeMode,
            {for (final e in modes.entries) e.key: e.value.$1},
            (m) => state.setThemeMode(m),
          ),
        ),
        ValueOption(
          icon: const Icon(Icons.language),
          title: Text(t.language),
          value: {null: _systemLanguage(t), ...S.languageNames}[state.languageCode] ?? '',
          trailing: const Icon(Icons.expand_more),
          onTap: () => _choose<String?>(
            t.language,
            state.languageCode,
            {null: _systemLanguage(t), ...S.languageNames},
            state.setLanguage,
          ),
        ),
        ValueOption(
          icon: const Icon(Icons.color_lens_outlined),
          title: Text(tr(context, 'themeColor')),
          value: tr(context, state.themeColor == 'system' ? 'themeColorSystem' : 'themeColorTeal'),
          trailing: const Icon(Icons.expand_more),
          onTap: () => _choose<String>(
            tr(context, 'themeColor'),
            state.themeColor,
            {'teal': tr(context, 'themeColorTeal'), 'system': tr(context, 'themeColorSystem')},
            state.setThemeColor,
          ),
        ),
        _switch(Icons.contrast, 'blackTheme', state.blackTheme, tr(context, 'blackTheme'), tr(context, 'blackThemeDesc')),
        if (AppIcon.supported)
          ValueOption(
            icon: _iconImage(state.appIcon, 28),
            title: Text(tr(context, 'appIcon')),
            subtitle: Text(tr(context, 'appIconDesc')),
            trailing: const Icon(Icons.expand_more),
            onTap: _pickAppIcon,
          ),
        if (Platform.isAndroid) _switch(Icons.vibration, 'haptics', state.haptics, tr(context, 'haptics'), tr(context, 'hapticsDesc')),
        _heading(context, 'setGrpPrivacy'),
        ValueOption(
          icon: const Icon(Icons.shield_moon_outlined),
          title: Text(tr(context, 'privacyTools')),
          subtitle: Text(tr(context, 'privacyToolsDesc')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                  settings: const RouteSettings(name: '/PrivacyPage'), builder: (_) => PrivacyPage(state: state))),
        ),
        _heading(context, 'setGrpNotif'),
        _switch(Icons.speed,
            'showSpeed', state.showSpeed, tr(context, 'notifSpeed'), tr(context, 'notifSpeedDesc')),
        _switch(Icons.data_usage, 'showVolume', state.showVolume, tr(context, 'notifVolume'),
            tr(context, 'notifVolumeDesc')),
        _switch(Icons.badge_outlined, 'showName', state.showName, tr(context, 'notifName'), tr(context, 'notifNameDesc')),
        if (Platform.isAndroid)
          _switch(Icons.notifications_none, 'idleNotification', state.idleNotification, tr(context, 'notifIdle'),
              tr(context, 'notifIdleDesc')),
      ]),
      _section(Icons.monitor_heart_outlined, tr(context, 'liveConnections'), [
        ListTile(
          leading: const Icon(Icons.swap_vert),
          title: Text(tr(context, 'liveConnections')),
          subtitle: Text(tr(context, 'liveConnectionsDesc')),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(settings: const RouteSettings(name: '/ConnectionsPage'), builder: (_) => ConnectionsPage(state: state)),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.bar_chart),
          title: Text(tr(context, 'usage')),
          subtitle: Text(tr(context, 'usageDesc')),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(settings: const RouteSettings(name: '/UsagePage'), builder: (_) => UsagePage(state: state)),
          ),
        ),
      ]),
      _section(Icons.volunteer_activism_outlined, tr(context, 'freeConnections'), [
        ListTile(
          leading: const Icon(Icons.volunteer_activism_outlined),
          title: Text(tr(context, 'freeConnections')),
          subtitle: Text(tr(context, 'freeConnectionsDesc')),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(settings: const RouteSettings(name: '/FreeConnectionsPage'), builder: (_) => FreeConnectionsPage(state: state)),
          ),
        ),
      ]),
      _section(Icons.backup_outlined, tr(context, 'backup'), [
        ListTile(
          leading: const Icon(Icons.upload_file),
          title: Text(tr(context, 'exportBackup')),
          subtitle: Text(tr(context, 'backupDesc')),
          onTap: _export,
        ),
        ListTile(
          leading: const Icon(Icons.download),
          title: Text(tr(context, 'importBackup')),
          onTap: _import,
        ),
        ValueOption(
          icon: const Icon(Icons.devices_outlined),
          title: Text(tr(context, 'syncTitle')),
          subtitle: Text(tr(context, 'syncDesc')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
              context, MaterialPageRoute(settings: const RouteSettings(name: '/SyncPage'), builder: (_) => SyncPage(state: state))),
        ),
      ]),
      _section(Icons.receipt_long, t.logs, [
        ValueOption(
          icon: const Icon(Icons.list_alt),
          title: Text(t.logs),
          subtitle: Text(t.logsDesc),
          value: '${state.logs.length}',
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(settings: const RouteSettings(name: '/LogsPage'), builder: (_) => LogsPage(state: state)),
          ),
        ),
      ]),
      _section(Icons.info_outline, tr(context, 'about'), [
        _heading(context, 'setGrpAbout'),
        FutureBuilder<PackageInfo>(
          future: PackageInfo.fromPlatform(),
          builder: (context, snap) => ListTile(
            leading: Icon(storeBuild ? Icons.info_outline : Icons.system_update),
            title: Text(storeBuild ? 'Kumo' : tr(context, 'checkUpdate')),
            subtitle: Text(tr(context, 'currentVersion', {'v': snap.data?.version ?? ''})),
            // The F-Droid build only shows its version: the store updates it.
            onTap: storeBuild ? null : _checkUpdate,
          ),
        ),
        ListTile(
          leading: const Icon(Icons.share_outlined),
          title: Text(tr(context, 'shareTitle')),
          subtitle: Text(tr(context, 'shareDesc')),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(settings: const RouteSettings(name: '/ShareAppPage'), builder: (_) => const ShareAppPage()),
          ),
        ),
        // Not in the build for Google Play (see build_flavor.dart).
        if (donationsInApp)
          ListTile(
            leading: const Icon(Icons.favorite_border),
            title: Text(tr(context, 'donateTitle')),
            subtitle: Text(tr(context, 'donateDesc')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(settings: const RouteSettings(name: '/DonatePage'), builder: (_) => const DonatePage()),
            ),
          ),
        _heading(context, 'setGrpLinks'),
        // News of the releases and help, in the project's own channel.
        ListTile(
          leading: const Icon(Icons.telegram),
          title: Text(tr(context, 'telegramChannel')),
          subtitle: const Text('t.me/Kumo_Client', textDirection: TextDirection.ltr),
          onTap: () => openLink('https://t.me/Kumo_Client'),
        ),
        ListTile(
          leading: const Icon(Icons.code),
          title: Text(tr(context, 'sourceCode')),
          subtitle: const Text('github.com/AbolDev/kumo-client', textDirection: TextDirection.ltr),
          onTap: () => openLink('https://github.com/AbolDev/kumo-client'),
        ),
        ListTile(
          leading: const Icon(Icons.person_outline),
          title: const Text('GitHub'),
          subtitle: const Text('github.com/AbolDev', textDirection: TextDirection.ltr),
          onTap: () => openLink('https://github.com/AbolDev'),
        ),
      ]),
      _section(Icons.memory, t.coreSettings, [
        _heading(context, 'setGrpCore'),
        ListTile(
          leading: const Icon(Icons.speed),
          title: Text(t.delayUrlTitle),
          subtitle: Text(state.delayUrl,
              maxLines: 2, overflow: TextOverflow.ellipsis, textDirection: TextDirection.ltr),
          onTap: () => _editDelayUrl(t),
        ),
        ValueOption(
          icon: const Icon(Icons.memory),
          title: taggedTitle(tr(context, 'coreChoice')),
          subtitle: Text(tr(context, 'coreChoiceDesc')),
          value: state.net.core == 'xray' ? 'Xray' : 'sing-box',
          onTap: () async {
            final v = await pickOption<String>(context, tr(context, 'coreChoice'), state.net.core,
                {'singbox': 'sing-box', 'xray': 'Xray'});
            if (v != null) await state.updateNet((o) => o.core = v);
          },
        ),
        ValueOption(
          icon: const Icon(Icons.verified_user_outlined),
          title: taggedTitle(tr(context, 'certStore')),
          subtitle: Text(tr(context, 'certStoreDesc')),
          value: tr(context, 'store_${state.net.certStore}'),
          onTap: () async {
            final v =
                await pickOption<String>(context, tr(context, 'certStore'), state.net.certStore, {
              for (final s in certStores) s: tr(context, 'store_$s'),
            });
            if (v != null) await state.updateNet((o) => o.certStore = v);
          },
        ),
        SwitchOption(
          secondary: const Icon(Icons.schedule),
          value: state.net.ntp,
          onChanged: (v) => state.updateNet((o) => o.ntp = v),
          title: taggedTitle(tr(context, 'ntp')),
          subtitle: Text(tr(context, 'ntpDesc')),
        ),
        _heading(context, 'setGrpAdvanced'),
        ValueOption(
          icon: const Icon(Icons.data_object),
          title: taggedTitle(tr(context, 'extraSingbox')),
          subtitle: Text(tr(context, 'extraSingboxForm')),
          trailing: state.net.extraSingbox.isEmpty ? null : const Icon(Icons.check),
          onTap: () async {
            final v = await editExtraOptions(context,
                title: tr(context, 'extraSingbox'),
                description: tr(context, 'extraSingboxForm'),
                jsonDescription: tr(context, 'extraSingboxDesc'),
                initial: state.net.extraSingbox,
                options: singboxExtraOptions);
            if (v != null) await state.updateNet((o) => o.extraSingbox = v);
          },
        ),
        ValueOption(
          icon: const Icon(Icons.data_object),
          title: taggedTitle(tr(context, 'extraXray')),
          subtitle: Text(tr(context, 'extraXrayForm')),
          trailing: state.net.extraXray.isEmpty ? null : const Icon(Icons.check),
          onTap: () async {
            final v = await editExtraOptions(context,
                title: tr(context, 'extraXray'),
                description: tr(context, 'extraXrayForm'),
                jsonDescription: tr(context, 'extraXrayDesc'),
                initial: state.net.extraXray,
                options: xrayExtraOptions);
            if (v != null) await state.updateNet((o) => o.extraXray = v);
          },
        ),
        ValueOption(
          icon: const Icon(Icons.receipt_long),
          title: taggedTitle(tr(context, 'logLevel')),
          subtitle: Text(tr(context, 'logLevelDesc')),
          value: state.net.logLevel,
          onTap: () => _choose<String>(
            tr(context, 'logLevel'),
            state.net.logLevel,
            {for (final l in logLevels) l: l},
            (v) => state.updateNet((o) => o.logLevel = v, reconnect: false),
          ),
        ),
      ]),
    ];
    return _arrange(flat);
  }

  /// Groups the flat list of sections into the menu: the app, UI and core settings, the backup
  /// and the Windows options sit under App settings; DNS and the advanced options under Network;
  /// the live connections and the logs each have their own entry.
  List<_Section> _arrange(List<_Section> flat) {
    _Section? by(IconData icon) => flat.where((s) => s.icon == icon).firstOrNull;
    _Section with_(_Section? s, List<_Section?> subs) =>
        _Section(s!.icon, s.title, s.children, subs: [
          for (final x in subs)
            if (x != null) x
        ]);
    // The first three are about the connection, the last three about the app (see [_homeGroups]).
    return [
      by(Icons.rss_feed)!,
      with_(by(Icons.lan), [by(Icons.alt_route), by(Icons.dns), by(Icons.shield_moon_outlined), by(Icons.tune)]),
      by(Icons.monitor_heart_outlined)!,
      with_(by(Icons.apps), [
        by(Icons.palette_outlined),
        by(Icons.memory),
        by(Icons.desktop_windows),
        by(Icons.backup_outlined),
      ]),
      // The log has a place of its own: under Live connections nobody looked for it.
      by(Icons.receipt_long)!,
      by(Icons.info_outline)!,
    ];
  }

  /// The menu: the sections about the connection, then the ones about the app, each under its own heading.
  List<Widget> _homeGroups(BuildContext context) {
    final sections = _sections(context);
    return [
      SettingsHeading(tr(context, 'setHomeConnection')),
      _group([for (var i = 0; i < 3; i++) _tile([i], sections[i])]),
      SettingsHeading(tr(context, 'setHomeApp')),
      _group([for (var i = 3; i < sections.length; i++) _tile([i], sections[i])]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final t = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(t.settings)),
      body: ListenableBuilder(
        listenable: state,
        builder: (context, _) => _page([
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            // A plain text field: the search bar of the toolkit gave a screen reader a node without a name
            // and a tap target of 24 dp.
            child: TextField(
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: tr(context, 'settingsSearch'),
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: MaterialLocalizations.of(context).clearButtonTooltip,
                        icon: const Icon(Icons.close),
                        onPressed: () => setState(() {
                          _search.clear();
                          _query = '';
                          _otherLanguages = null;
                        }),
                      ),
                filled: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28), borderSide: BorderSide.none),
              ),
              onChanged: (v) => setState(() {
                _query = v.trim().toLowerCase();
                if (_query.isEmpty) _otherLanguages = null;
              }),
            ),
          ),
          if (_query.isEmpty)
            ..._homeGroups(context)
          else
            ..._results(context),
        ]),
      ),
    );
  }

  String _query = '';

  /// The sections in every language, kept while a search is going on.
  List<List<_Section>>? _otherLanguages;

  /// The words a settings row shows (title and description), lower case.
  String _words(Widget w) {
    String text(Widget? t) {
      if (t is Text) return t.data ?? '';
      // A title with a label after it (taggedTitle).
      if (t is Row) return t.children.map(text).join(' ');
      if (t is Flexible) return text(t.child);
      return '';
    }

    return switch (w) {
      InfoSwitchTile() => '${w.title} ${w.description}',
      SwitchOption() => '${text(w.title)} ${text(w.subtitle)}',
      ValueOption() => '${text(w.title)} ${text(w.subtitle)} ${w.value ?? ''}',
      ListTile() => '${text(w.title)} ${text(w.subtitle)}',
      RadioListTile() => text(w.title),
      CheckboxListTile() => '${text(w.title)} ${text(w.subtitle)}',
      _ => '',
    }
        .toLowerCase();
  }

  /// The rows that match the search, each group under the name of its section. A section whose
  /// own name matches shows all of its rows.
  List<Widget> _results(BuildContext context) {
    final out = <Widget>[];
    // The same screen built in every language, so a word typed in any of them finds the row. Built
    // once per search, not at every letter typed.
    var others = _otherLanguages;
    if (others == null) {
      others = <List<_Section>>[];
      try {
        for (final code in S.languageNames.keys) {
          S.forcedLanguage = code;
          others.add(_sections(context));
        }
      } finally {
        S.forcedLanguage = null;
      }
      _otherLanguages = others;
    }
    void walk(List<_Section> sections, List<List<_Section>> others) {
      for (final (i, s) in sections.indexed) {
        final twins = [
          for (final o in others)
            if (i < o.length) o[i],
        ];
        final all =
            [s.title, for (final t in twins) t.title].any((t) => t.toLowerCase().contains(_query));
        final hits = [
          for (final (j, c) in s.children.indexed)
            if (all ||
                [
                  _words(c),
                  for (final t in twins)
                    if (j < t.children.length) _words(t.children[j]),
                ].any((w) => w.contains(_query)))
              c,
        ];
        if (hits.isNotEmpty) {
          out
            ..add(Padding(
              padding: const EdgeInsets.fromLTRB(8, 12, 8, 6),
              child: Text(s.title,
                  style: Theme.of(context)
                      .textTheme
                      .labelLarge
                      ?.copyWith(color: Theme.of(context).colorScheme.primary)),
            ))
            ..addAll(_groups(hits));
        }
        walk(s.subs, [for (final t in twins) t.subs]);
      }
    }

    walk(_sections(context), others);
    if (out.isEmpty) {
      out.add(Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(tr(context, 'settingsNoMatch'))),
      ));
    }
    return out;
  }
}

/// Describes one section; it is shown as a row (see [_SettingsPageState._tile]), never built itself.
class _Section extends StatelessWidget {
  const _Section(this.icon, this.title, this.children, {this.subs = const []});

  final IconData icon;
  final String title;
  final List<Widget> children;
  final List<_Section> subs;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
