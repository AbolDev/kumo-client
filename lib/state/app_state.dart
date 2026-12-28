import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException, HandshakeException, HttpClient, InternetAddress, Platform, ServerSocket, exit;
import 'dart:isolate' show Isolate;
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback, rootBundle;

import '../core/ad_lists.dart' show adBaseAsset;
import '../core/amnezia_qr.dart' show amneziaQrParts;
import '../core/awg.dart' show awgProblem;
import '../core/app_icon.dart';
import '../core/backup.dart';
import '../core/core_api.dart';
import '../core/core_failure.dart' show isCoreLogNoise;
import '../core/xray_learned.dart';
import '../core/connect_race.dart';
import '../core/config_inspector.dart';
import '../core/device_sync.dart';
import '../core/latency_tester.dart';
import '../core/live_switch.dart';
import '../core/collector_sources.dart';
import '../core/desktop_vpn.dart';
import '../core/chain.dart';
import '../core/net_options.dart';
import '../core/platform.dart';
import '../core/port_owner.dart';
import '../core/proxy_config.dart';
import '../core/provider_routing.dart';
import '../core/rule_sets.dart';
import '../core/stun.dart';
import '../core/singbox_config.dart';
import '../core/speed_test.dart' show SpeedRoute;
import '../core/sources.dart';
import '../core/sub_formats.dart';
import '../core/sub_surge.dart' show subscriptionDeepLink;
import '../core/updater.dart' show includePrerelease;
import '../core/vpngate.dart';
import '../core/ovpn/ovpn_profile.dart' show ovpnLink;
import '../core/ovpn/ovpn_runner.dart';
import 'mozilla_controller.dart';
import 'warp_controller.dart';
import 'usage_controller.dart';
import '../core/usage/usage_transport.dart' show defaultFragment;
import '../core/server_resolver.dart';
import '../core/usage/crash_hub.dart';
import '../core/usage_alert.dart';
import '../core/app_log.dart';
import '../core/vpn_channel.dart';
import '../l10n/extra.dart' show trFor;
import '../l10n/strings.dart';

/// How many configs of the downloaded public list are kept.

/// How many of the fastest servers go into the automatic (urltest) group.
const _autoGroupSize = 6;

const _storeFile = 'servers.json';
const _settingsFile = 'settings.json';

/// A status line that is turned into text with the current language when it is shown.
typedef Message = String Function(S s);

enum GroupKind { collector, subscription, manual, warp, mozilla, cleanIp, vpnGate }

/// Configs that come from the same place: the free collector, one subscription link,
/// or links added by hand.
class ServerGroup {
  ServerGroup(this.id, this.kind, {this.name = '', this.url});

  final String id;
  final GroupKind kind;
  String name;
  String? url;

  /// The name was taken from the link, so the subscription's own title may replace it.
  bool autoName = false;

  /// What the user set for downloading this subscription: the User-Agent to ask with (null: the app
  /// tries its usual clients one by one) and extra request headers (see core/sources.dart).
  String? userAgent;
  Map<String, String> headers = const {};

  /// Expiry and data volume the provider reported, if any.
  SubInfo? info;
  int updatedAt = 0; // ms since epoch

  /// Hours between two downloads: what the provider says, what the user set instead (it stays
  /// through updates until the user takes the provider's value again), or neither (the app's
  /// default is used).
  int? providerInterval;
  int? customInterval;
  int? get intervalHours => customInterval ?? providerInterval;

  /// The routing rules the provider sends, whether the provider wants them applied, and whether
  /// the user wants them (on by default).
  ProviderRouting? routing;
  bool routingByProvider = true;
  bool routingOn = true;

  /// Links and a notice the provider adds.
  String? supportUrl;
  String? webPage;
  String? announce;
  final List<ProxyConfig> configs = [];
}

/// Progress of a test run over one group.
class GroupTest {
  GroupTest(this.total);
  final int total;
  int done = 0;
  int alive = 0;
  bool running = true;
  int get percent => total == 0 ? 100 : (done * 100 ~/ total);
}

/// A question to the user: another program holds the proxy port, may Kumo close it? ([answer] is true when it may.)
class PortConflict {
  PortConflict(this.port, this.name, this.pid);
  final int port;
  final String name;
  final int pid;
  final answer = Completer<bool>();
}

const _logFile = 'app.log';

/// How many lines the log keeps: enough for a day of use with the reports of failed tests in it.
const _maxLogs = 2000;

class AppState extends ChangeNotifier {
  // What the Android widgets were last told (the server and the delay), so they are told only of a change.
  String? _widgetSent;

  @override
  void notifyListeners() {
    super.notifyListeners();
    if (!Platform.isAndroid) return;
    final name = (selected ?? autoPick)?.name;
    final ping = connected && (liveDelay ?? -1) > 0 ? liveDelay : null;
    final key = '$name|$ping';
    if (key == _widgetSent) return;
    _widgetSent = key;
    VpnChannel.widgetInfo(name: name, ping: ping);
  }

  final collector = ServerGroup('collector', GroupKind.collector);

  /// Cloudflare WARP (see warp_controller.dart).
  late final warp = WarpController(this);

  /// The proxy of Mozilla's with a Firefox account (see mozilla_controller.dart).
  late final mozilla = MozillaController(this);

  /// The anonymous usage numbers (see core/usage): once a day, on by default, off in Settings.
  late final usage = UsageController(
    // Desktop in proxy mode: the app's own traffic does not go through the VPN.
    tunnelUp: () => connected && (!isDesktop || net.tun),
    appLanguage: () => languageCode, // null while the app follows the device
    log: (text) => log(text),
    screen: () => routes.current,
    vpnState: _vpnStateName,
    logLines: _recentLogLines,
    hosts: _secretHosts,
    fragment: () {
      final p = warp.profile;
      return p == null ? defaultFragment : (size: p.fragmentSize, delay: p.fragmentDelay);
    },
  );

  /// The page the user is on (given to the navigator; used in crash reports).
  final routes = RouteTracker();

  /// The VPN state under the names a crash report uses.
  String _vpnStateName() => switch (vpn.status) {
        VpnStatus.stopped => 'disconnected',
        VpnStatus.starting => 'connecting',
        VpnStatus.started => 'connected',
        VpnStatus.stopping => 'disconnecting',
        VpnStatus.error => 'error',
      };

  /// The last lines of the app's own log, with their time, for a crash report.
  List<String> _recentLogLines() {
    final from = logs.length > 40 ? logs.length - 40 : 0;
    return [
      for (final e in logs.sublist(from)) '${e.time.toIso8601String().substring(11, 19)} ${e.text.replaceAll('\n', ' ')}',
    ];
  }

  /// Every group, also the ones that are not shown now (the public list or VPN Gate turned off, a FreeSocks account that is not
  /// the one in use): what is kept of their servers must not be lost while they are hidden.
  List<ServerGroup> get _everyGroup =>
      [collector, warpGroup, mozillaGroup, manual, cleanGroup, vpnGateGroup, ...subscriptions];

  Iterable<ProxyConfig> get _everyConfig => _everyGroup.expand((g) => g.configs);

  /// The names and addresses of the user's servers and subscriptions, removed from crash reports.
  Iterable<String> _secretHosts() sync* {
    for (final c in _everyConfig) {
      yield c.host;
    }
    for (final g in _everyGroup) {
      final h = Uri.tryParse(g.url ?? '')?.host;
      if (h != null && h.isNotEmpty) yield h;
    }
  }

  /// The WARP server, in a group of its own while WARP is on. It is not saved with the servers: the
  /// controller makes it from the account it keeps.
  final warpGroup = ServerGroup('warp', GroupKind.warp);

  /// The Firefox VPN servers (one per place), in a group of their own while they are on; made by the controller like the WARP ones.
  final mozillaGroup = ServerGroup('mozilla', GroupKind.mozilla);
  final manual = ServerGroup('manual', GroupKind.manual);

  /// The copies of configs that *Find a clean IP* made: kept apart from the configs added by hand, shown
  /// only while there are some, and replaced by the next scan.
  final cleanGroup = ServerGroup('clean', GroupKind.cleanIp);

  /// The OpenVPN servers of VPN Gate, in a group of their own (shown while it is on and has some); a refresh replaces them.
  final vpnGateGroup = ServerGroup('vpngate', GroupKind.vpnGate);
  final List<ServerGroup> subscriptions = [];

  /// null = automatic (fastest servers).
  ProxyConfig? selected;

  VpnState vpn = const VpnState(VpnStatus.stopped);

  /// Status lines go to the log (Settings > Logs), not to the home screen.
  set message(Message? m) {
    if (m != null) log(m(SEn()));
  }

  final logs = <LogEntry>[];
  Timer? _logTimer;

  /// When the connection that is being made was asked for, for the time it took in the log.
  DateTime? _connectAsked;

  /// Changes with every new line of the log, so the log page redraws without the whole app doing it.
  final logRevision = ValueNotifier<int>(0);

  var _pullingCore = false;

  /// Takes what the core of the connection said since the last time and writes it to the log, each line at the
  /// time the core said it. How much the core says is the log level of the network settings. A line said again
  /// and again is written once, and a burst is cut short, so that the rest of the log is not pushed out.
  Future<void> pullCoreLog() async {
    if (_pullingCore) return;
    _pullingCore = true;
    try {
      final lines = await VpnChannel.takeCoreLog();
      String? last;
      var written = 0;
      var left = 0;
      for (final raw in lines) {
        final m = RegExp(r'^(\d+)\|(\d+)\|(.*)$').firstMatch(raw);
        if (m == null) continue;
        // On Android the text is the core's line as it is; on a computer the prefix is taken off already.
        final text = (coreLogLine(m[3]!) ?? '').replaceFirst(RegExp(r'^\d+\|'), '');
        if (text.isEmpty || text == last) continue;
        last = text;
        // A burst is cut short, but never the warnings and the errors in it: at the debug level the lines of
        // every connection would push out the one line that says what went wrong.
        if (written >= 150 && int.parse(m[2]!) > 3) {
          left++;
          continue;
        }
        written++;
        log('core: $text',
            level: coreLogLevel(int.parse(m[2]!)),
            tag: LogTag.core,
            time: DateTime.fromMillisecondsSinceEpoch(int.parse(m[1]!)));
      }
      if (left > 0) log('core: … and $left more lines', level: LogLevel.debug, tag: LogTag.core);
    } catch (_) {
      // nothing to take
    } finally {
      _pullingCore = false;
    }
  }

  /// Adds a line to the log. Without a [level] or a [tag] they are told from what the line says.
  void log(String text, {LogLevel? level, LogTag? tag, DateTime? time}) {
    logs.add(LogEntry(time ?? DateTime.now(), text, level: level, tag: tag));
    if (logs.length > _maxLogs) logs.removeRange(0, logs.length - _maxLogs);
    // The file is written whole each time: a long log is written less often, while the core has a lot to say.
    _logTimer ??= Timer(Duration(seconds: logs.length > 400 ? 8 : 2), _writeLogs);
    logRevision.value++;
  }

  Future<void> _writeLogs() {
    _logTimer?.cancel();
    _logTimer = null;
    return VpnChannel.writeFile(_logFile, logs.map((e) => e.encode()).join('\n')).catchError((_) {});
  }

  void clearLogs() {
    logs.clear();
    VpnChannel.writeFile(_logFile, '').catchError((_) {});
    notifyListeners();
  }

  Future<void> _loadLogs() async {
    try {
      final raw = await VpnChannel.readFile(_logFile);
      for (final line in (raw ?? '').split('\n')) {
        final entry = LogEntry.decode(line);
        if (entry != null) logs.add(entry);
      }
    } catch (_) {
      // no log yet
    }
    // Where a run of the app begins and what it runs on: the lines after it belong to this run.
    // (Added as it is, with no write of the file for it alone: the next line takes it along.)
    logs.add(LogEntry(DateTime.now(), 'Kumo opened on ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
        level: LogLevel.info, tag: LogTag.app));
  }

  /// Why the connection last ended (a text key of the extra strings and its arguments), shown on
  /// the home screen while disconnected.
  ({String key, Map<String, Object> args})? lastDisconnect;

  /// Set when this app asked for the stop, so a stop that was not asked for can be told apart.
  var _expectStop = false;
  ({String key, Map<String, Object> args})? _forcedReason;

  void _noteDisconnect(VpnState s) {
    // The OpenVPN program lives as long as the connection does.
    stopOpenVpn();
    final forced = _forcedReason;
    _forcedReason = null;
    if (forced != null) {
      lastDisconnect = forced;
    } else if (s.error == 'timer' || s.error == 'cap') {
      // The phone's VPN service ended it (the screen was closed): the sleep timer, or the data cap.
      lastDisconnect = (key: s.error == 'timer' ? 'reasonTimer' : 'reasonCap', args: const <String, Object>{});
    } else if (s.status == VpnStatus.error) {
      final e = s.error ?? '';
      lastDisconnect = (key: 'reasonError', args: {'e': e.startsWith('ovpn:') ? _ovpnFailed(e) : e});
    } else if (_expectStop) {
      lastDisconnect = (key: 'reasonYou', args: const <String, Object>{});
    } else if (s.error == 'revoked') {
      lastDisconnect = (key: 'reasonRevoked', args: const <String, Object>{});
    } else {
      lastDisconnect = (key: 'reasonOutside', args: const <String, Object>{});
    }
    _expectStop = false;
    final asked = _stopAsked;
    _stopAsked = null;
    final took = asked == null ? '' : ' (${DateTime.now().difference(asked).inMilliseconds} ms)';
    log('Disconnect reason: ${trFor('en', lastDisconnect!.key, lastDisconnect!.args)}$took');
  }

  /// Delay through the live tunnel, measured after connecting (null = not measured yet).
  int? liveDelay;
  int? _xrayPort;
  XrayAuth? _xrayAuth;

  Future<void> _measureLive() async {
    final selectedNow = selected;
    for (var attempt = 0; attempt < 2 && connected; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!connected) return;
      final ms = await tunnelDelay(
          socksPort: _xrayPort,
          socksAuth: _xrayAuth,
          proxyPort: net.tun ? null : net.proxyPort,
          samples: 2,
          // A server that reaches domestic sites only is asked for the page it can get.
          url: selectedNow?.domesticOnly == true ? domesticDelayUrl : null);
      // (Another server was picked meanwhile: this number is not its own.)
      if (!connected || !identical(selectedNow, selected)) return;
      if (ms >= 0 || attempt == 1) {
        liveDelay = ms;
        if (selectedNow != null && identical(selectedNow, selected)) {
          selectedNow.latencyMs = ms;
        }
        log(ms >= 0 ? 'Real delay $ms ms' : 'Real delay test failed');
        notifyListeners();
        return;
      }
    }
  }

  /// Test progress per group id, and the groups being downloaded or tested right now.
  final tests = <String, GroupTest>{};
  final working = <String>{};
  ThemeMode themeMode = ThemeMode.system;

  /// The app icon picked in Settings (see [AppIcon]).
  String appIcon = AppIcon.defaultId;

  /// The name of the app's card in the list of recent apps when it is disguised (see [setDisguise]).
  String disguiseName = '';

  /// Dialling `*#*#7263#*#*` erases the app's data (Android; off until the user turns it on).
  bool panicCode = false;

  /// Everything was erased: nothing is written back (see [eraseEverything]).
  bool _erased = false;

  /// Kumo has no launcher entry: it is not in the list of apps (Settings > Disguise).
  bool get iconHidden => appIcon == AppIcon.hidden;

  /// null = follow the phone, otherwise 'fa' or 'en'.
  String? languageCode;

  // Sub settings
  bool autoUpdateSubs = true;
  bool updateOnStartup = true;
  bool updatePrerelease = false;

  /// Subscription downloads accept a certificate that does not check out. Off by default: with it
  /// on, anyone on the path can hand out servers of their own.
  bool allowInsecure = false;

  /// Servers of the public list may ask not to have their TLS certificate checked (the "allow
  /// insecure" option in their link). Off by default: the certificate is always checked.
  bool collectorAllowInsecure = false;

  /// The address the public list was last downloaded from.
  String? collectorSource;

  // The stored files could not be read. They are set aside (not written over) before anything new
  // is saved.
  bool _storeLocked = false;
  bool _settingsLocked = false;

  /// When each subscription was last tried (not only when it last worked), so a list that comes
  /// back empty is not asked for again every few minutes.
  final _lastAttempt = <String, int>{};

  // App settings
  bool autoConnect = false;

  /// Sleep timer: the connection ends this many minutes after it is made (0 = off).
  int sleepMinutes = 0;

  /// Daily data cap in megabytes, download and upload together (0 = off). When today's data reaches it the
  /// connection ends (a connection made after that is not cut again until tomorrow).
  int dailyCapMb = 0;

  /// When the sleep timer of the connection that runs ends (null when none).
  DateTime? sleepEndsAt;
  Timer? _sleepTimer;
  bool _capHit = false;

  /// The day the daily cap was last counted for (see [_onTraffic]).
  String? _capDay;

  static const sleepChoices = [0, 15, 30, 60, 120, 240];
  static const capChoices = [0, 100, 250, 500, 1024, 2048, 5120];
  bool restartOnChange = true;
  bool confirmDelete = true;
  bool batteryAsked = false;

  /// The request to star the project on GitHub: when the app was first used (ms), how many times it
  /// was opened, how many times the request was shown, when it may be shown next (ms), and whether
  /// it is over for good (starred, or "don't ask again").
  int starSince = 0;
  int starOpens = 0;
  int starAsked = 0;
  int starNext = 0;
  bool starDone = false;

  /// True when the request to star the project should be shown now: after a week of use and ten
  /// openings, at most twice (the second time a month after the first), never again once answered.
  bool get starDue {
    if (!onboarded || starDone || starAsked >= 2 || starSince == 0) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    return starOpens >= 10 && now - starSince >= 7 * 86400000 && now >= starNext;
  }

  /// Counts one opening of the app (and notes the first day of use).
  void noteOpen() {
    if (starSince == 0) starSince = DateTime.now().millisecondsSinceEpoch;
    starOpens++;
    _saveSettings();
  }

  /// The answer to the request: [done] when the user starred or asked not to be asked again.
  void answerStar({required bool done}) {
    starAsked++;
    starDone = done;
    starNext = DateTime.now().millisecondsSinceEpoch + 30 * 86400000;
    _saveSettings();
  }

  /// False until the first-run guide has been finished; people who already had settings skip it.
  bool onboarded = false;

  /// True once the saved settings have been read (before that the first-run guide must not show).
  bool settingsLoaded = false;

  /// True once the saved servers have been read. Until then an empty list means "not read yet", not "no servers".
  bool serversLoaded = false;

  /// No server at all, and none being fetched: the home page offers the ways to add one. False while the
  /// saved servers are still being read, so a user who has some does not see that page for a moment.
  bool get noServers => serversLoaded && all.isEmpty && working.isEmpty && refreshing.isEmpty;

  /// The country the user lives in, chosen in the first-run guide (two letters, or empty).
  String homeCountry = '';

  /// The public servers group can be hidden; it is on by default.
  bool showCollector = true;

  /// VPN Gate and FreeSocks are turned on and off like the other free ways (on by default; they show only what was fetched).
  bool showVpnGate = true;
  bool showFreeSocks = true;

  /// Ids of the groups in the order the user dragged them into; unknown ones come last.
  List<String> groupOrder = [];

  // UI settings
  bool showSpeed = true;

  /// Notification: transferred data (off by default) and the name of the server (on).
  bool showVolume = false;
  bool showName = true;

  /// Android: a "not connected" notification with a Connect button stays after a disconnect.
  bool idleNotification = true;

  /// A short vibration when a connection is made or ended (the phone only).
  bool haptics = true;

  /// What the question before a real delay test starts as ("Remove the configs that do not respond"): what the user
  /// ticked "Remember my choice" with. It is still asked every time.
  bool removeDeadChoice = false;

  /// What the home page is to do as soon as it is there ('paste' or 'free'): the last page of the guide
  /// sets it.
  String? pendingHomeAction;

  String? takePendingHomeAction() {
    final a = pendingHomeAction;
    pendingHomeAction = null;
    return a;
  }

  /// When the servers of VPN Gate were fetched (milliseconds since 1970; 0: never).
  int vpnGateUpdated = 0;

  /// How many servers of VPN Gate are in the list.
  int get vpnGateCount => vpnGateGroup.configs.length;

  /// The colours of the app: 'teal' (Kumo's own) or 'system' (from the wallpaper on Android 12 and
  /// later, from the accent colour on Windows); and a black background in the dark theme.
  String themeColor = 'teal';
  bool blackTheme = false;

  /// The small line of the recent speed in the boxes of the home screen.
  bool showSpeedGraph = true;

  /// Warn when a subscription is nearly out of data or about to expire (a notification on
  /// Android, a banner on Windows).
  bool usageAlerts = true;

  /// Measure the delay through the connection right after connecting and show it on the card.
  bool measurePing = true;

  /// Hours between two downloads of a subscription that sets no interval of its own.
  int subInterval = 6;

  /// Windows: what was already warned about, per subscription (see usage_alert.dart).
  final _alertSeen = <String, String>{};

  /// Windows: the warning shown at the top of the home screen until it is dismissed.
  String? alertText;

  void dismissAlert() {
    alertText = null;
    notifyListeners();
  }

  /// Shows a banner at the top of the home screen (the text is a key of the extra strings) and
  /// writes it to the log.
  void _notice(String key, [Map<String, Object> args = const {}]) {
    final lang = languageCode ?? WidgetsBinding.instance.platformDispatcher.locale.languageCode;
    alertText = trFor(lang, key, args);
    log('Notice: ${trFor('en', key, args)}');
    notifyListeners();
  }

  /// Warns about [g] if its data or time is running out and the user was not told yet.
  void checkUsage(ServerGroup g) {
    final info = g.info;
    if (!usageAlerts || info == null) return;
    if (Platform.isAndroid) {
      VpnChannel.checkUsage(g.id, g.name, info.used, info.total, info.expire);
      return;
    }
    final now = usageLevels(info);
    final seen = _alertSeen[g.id] ?? '00';
    _alertSeen[g.id] = now.code;
    final lang = languageCode ?? WidgetsBinding.instance.platformDispatcher.locale.languageCode;
    String? text;
    if (now.data > int.parse(seen[0])) {
      text = now.data == 2
          ? trFor(lang, 'alertDataOut', {'name': g.name})
          : trFor(lang, 'alertDataLow', {
              'name': g.name,
              'left': _formatBytes((info.total - info.used).clamp(0, 1 << 62).toInt()),
            });
    } else if (now.expiry > int.parse(seen[1])) {
      text = switch (now.expiry) {
        3 => trFor(lang, 'alertExpired', {'name': g.name}),
        2 => trFor(lang, 'alertExpToday', {'name': g.name}),
        _ => trFor(lang, 'alertExpSoon', {'name': g.name, 'days': daysLeft(info)}),
      };
    }
    if (seen != now.code) _saveSettings();
    if (text != null) {
      alertText = text;
      log('Alert: $text');
    }
  }

  static String _formatBytes(int b) {
    if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(2)} GB';
    if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
    return '${b ~/ 1024} KB';
  }

  // Core settings
  String delayUrl = defaultDelayUrl;

  /// Network options (tunnel, proxy port, per-app routing, DNS, ...). Change them with [updateNet].
  final net = NetOptions();

  /// The proxy chains: what the app, each group and each server goes through before and after (see core/chain.dart).
  /// Change them with [updateChains].
  final chains = ChainBook();

  /// The group a server is in (null when it is in none of the lists).
  ServerGroup? groupOf(ProxyConfig c) {
    for (final g in [collector, warpGroup, mozillaGroup, manual, cleanGroup, vpnGateGroup, ...subscriptions]) {
      if (g.configs.contains(c)) return g;
    }
    return null;
  }

  /// What the three places say for [c]: the chain it goes through.
  ChainPath chainPathOf(ProxyConfig c) => chains.resolve(group: groupOf(c)?.id, config: chainKeyOf(c));

  /// What [c] is known by in the chains, as a hop and as the server a chain is set for: its link, but the name for a server of
  /// WARP or of the Firefox VPN, whose links change (with the account, or with each renewed pass) while the server stays.
  String chainKeyOf(ProxyConfig c) {
    if (warpGroup.configs.any((w) => identical(w, c))) return warpWayHop(c.name);
    if (mozillaGroup.configs.any((m) => identical(m, c))) return mozillaPlaceHop(c.name);
    return c.link;
  }

  /// Whether OpenVPN can stand in a chain: on Windows, where Kumo runs it beside the core with an adapter of its own, and on the phone,
  /// where it is a helper of the core whose tunnel kumo-dns makes a SOCKS5 port of (see OvpnHelper.kt). The other computers do not
  /// run it.
  bool get openVpnChains => Platform.isWindows || Platform.isAndroid;

  /// One server alone whose chain has a program of its own (kumo-dns, kumo-awg, OpenVPN) as a hop, or gives that program a way out
  /// through the servers before it: only a connection makes such a chain.
  bool _helperChain(List<ProxyConfig> chosen) {
    // (A group whose servers share a program before them.)
    if (chosen.length != 1) return chainPlans(chosen).any((p) => p.helperAt >= 0 && !p.blocked);
    final p = chainPlans(chosen).first;
    // (OpenVPN on the phone with servers after it is a helper too: its tunnel is a port of kumo-dns that only a connection makes.)
    return p.helperHop || p.helperUpstream || p.leads.isNotEmpty || (Platform.isAndroid && chosen.first.isOpenVpn && p.exit.isNotEmpty);
  }

  /// Where [c] can stand in a chain, when a program of its own carries it (see [helperPlace]).
  bool leadsAloneHere(ProxyConfig c) => leadsAlone(c, openVpnChains: openVpnChains);

  /// Whether [c] can be a hop of a chain here.
  bool chainableHere(ProxyConfig c) => chainable(c, openVpnChains: openVpnChains);

  /// A hop read into a server: a link, the way of WARP in use for [chainWarp], or the WARP server of that name for a
  /// [warpWayHop]; null when it cannot be read (WARP is off, or that way is not in its list any more).
  ProxyConfig? chainHop(String hop) {
    if (hop == chainWarp) return warp.enabled ? warp.config : null;
    if (hop.startsWith(chainWarpWay)) {
      final name = warpHopName(hop);
      return warp.enabled ? warpGroup.configs.where((c) => c.name == name).firstOrNull : null;
    }
    // A place of the Firefox VPN, with the pass it has now (also for a link of one saved before, whose pass may be old).
    final mozillaName = isMozillaHop(hop) ? mozillaHopName(hop) : null;
    final c = mozillaName == null ? parseLink(hop) : null;
    if (mozillaName != null || (c != null && c.isMozilla)) {
      final name = mozillaName ?? c!.name;
      return mozilla.enabled ? mozillaGroup.configs.where((m) => m.name == name).firstOrNull : null;
    }
    // A server of the VPN Gate list, with the login it is given there (see withVpnGateLogin).
    if (c != null && c.isOpenVpn) return vpnGateGroup.configs.where((g) => g.link == c.link).firstOrNull ?? c;
    return c;
  }

  /// The chain of one server, read and checked. [xray] is true when the server is carried by Xray (on its own).
  ChainPlan chainPlanOf(ProxyConfig c, {required bool xray, bool group = false}) =>
      planChainHere(c, chainPathOf(c), xray: xray, group: group);

  /// Plans [path] for [c] the way a connection on this system makes it (the programs this system runs; see planChain). The chain
  /// sheet checks with this too, so that it says what a connection would do.
  ChainPlan planChainHere(ProxyConfig c, ChainPath path, {required bool xray, bool group = false}) =>
      planChain(c, path,
          lookup: chainHop, xray: xray, group: group, openVpnChains: openVpnChains,
          // (OpenVPN's own service is a tunnel of the whole phone: in the proxy mode it is the core's helper, see the connection.)
          ovpnBeside: Platform.isAndroid && net.tun,
          manyHelpers: Platform.isAndroid || Platform.isWindows,
          ovpnHelpers: Platform.isAndroid);

  /// The chain a delay test of [c] goes through: the one a connection would make, so the number is that of the whole path. A chain
  /// with a program of its own in it other than as the first of the path is not made by a test (the program would have to be
  /// started): the server is measured with the hops after its program, as before, or alone.
  ChainPlan _chainForTest(ProxyConfig c, {required bool xray}) {
    if (chains.isEmpty) return ChainPlan.none;
    final p = chainPlanOf(c, xray: xray);
    if (p.helperHop || p.helperUpstream) return ChainPlan.none;
    return p;
  }

  /// The chain of each of [chosen], in the same order. One server on its own may run on Xray, a group never does.
  List<ChainPlan> chainPlans(List<ProxyConfig> chosen) {
    if (chains.isEmpty) return List.filled(chosen.length, ChainPlan.none);
    final xray = chosen.length == 1 && chosen.first.useXray(net.core);
    final group = chosen.length > 1;
    return [for (final c in chosen) chainPlanOf(c, xray: xray, group: group)];
  }

  /// The servers of [chosen] that cannot be used with their chain are told in the log. True when none is left to connect
  /// with (the only server is one of them, or all of a group): the connection is not made, since going out without the
  /// chain would show the real address.
  bool _chainsBlock(List<ProxyConfig> chosen, List<ChainPlan> plans) {
    for (var i = 0; i < plans.length && i < chosen.length; i++) {
      final p = plans[i];
      if (p.blocked) {
        log('Chain: ${chosen[i].name} is left out: ${p.issues.map((e) => e.problem.name + (e.hop.isEmpty ? '' : ' (${isWarpHop(e.hop) ? warpHopName(e.hop) : isMozillaHop(e.hop) ? mozillaHopName(e.hop) : (parseLink(e.hop)?.name ?? e.hop)})')).join(', ')}');
      }
    }
    return plans.isNotEmpty && plans.every((p) => p.blocked);
  }

  /// Changes the chains; a connection that runs is made again (the servers it goes through are not the same).
  Future<void> updateChains(void Function(ChainBook book) change, {bool reconnect = true}) async {
    change(chains);
    _saveSettings();
    if (reconnect && connected) await _reconnect();
    _syncStandby();
  }

  /// Local control API of the running core (live connections); set while connecting.
  int? apiPort;
  String? apiSecret;

  /// Speed and totals while connected; updated every second on its own so the list
  /// does not rebuild.
  final traffic = ValueNotifier<Traffic>(Traffic.zero);

  /// The list scrolls to [locateTarget] and highlights it when [locateTick] changes.
  final locateTick = ValueNotifier<int>(0);
  ProxyConfig? locateTarget;

  void locate(ProxyConfig config) {
    locateTarget = config;
    locateTick.value++;
  }

  /// Configs being tested one by one from their menu.
  final testing = <ProxyConfig>{};

  /// The servers whose safety check is running.
  final inspecting = <ProxyConfig>{};

  /// What the safety check found for a server, under [pingKey] of its link (see config_inspector.dart).
  final safety = <String, SafetyNote>{};

  SafetyNote? safetyOf(ProxyConfig c) => safety[pingKey(c.link)];

  /// The check found a server that changes what passes through it: it is left out of the automatic group, and
  /// picking it by hand asks first.
  bool isDangerous(ProxyConfig c) => safetyOf(c)?.verdict == InspectVerdict.danger;

  /// Runs the safety check of [c] (null when it cannot now: a connection is up or being made, or the same
  /// server is being checked) and keeps what it found, unless nothing came through at all.
  Future<InspectReport?> checkSafety(ProxyConfig c) async {
    if (inspecting.contains(c) || !_real) return null;
    inspecting.add(c);
    notifyListeners();
    try {
      final report = await inspectServer(c, networkIsOpen: !connected);
      if (report.verdict != InspectVerdict.unknown) {
        safety[pingKey(c.link)] = SafetyNote(report.verdict, DateTime.now().millisecondsSinceEpoch);
        _save();
      }
      return report;
    } finally {
      inspecting.remove(c);
      notifyListeners();
    }
  }

  StreamSubscription<VpnState>? _sub;
  StreamSubscription<Traffic>? _trafficSub;

  // Jobs (downloads, tests) can overlap, so "busy" counts them. A newer job on the same
  // key cancels the older one.
  var _jobs = 0;
  final _generations = <String, int>{};

  bool get busy => _jobs > 0;

  /// Groups whose list is being downloaded; [cancelRefresh] stops one of them.
  final refreshing = <String>{};
  Timer? _dueTimer;
  final _cancels = <String, Completer<void>>{};

  int _begin(String key) => _generations[key] = (_generations[key] ?? 0) + 1;
  bool _stale(String key, int gen) => _generations[key] != gen;

  /// A subscription of a FreeSocks account (see [addFreeSocks]).
  static bool isFreeSocks(ServerGroup g) => (g.url ?? '').contains('freesocks.org/api/v1/sub/');

  /// The id of the FreeSocks account in use (the id of its group). Only that account is in the list and used.
  String freeSocksActiveId = '';

  List<ServerGroup> get freeSocksAccounts => [for (final g in subscriptions) if (isFreeSocks(g)) g];

  /// The account in use: the one that was chosen, else the first.
  ServerGroup? get freeSocksActive {
    final all = freeSocksAccounts;
    return all.where((g) => g.id == freeSocksActiveId).firstOrNull ?? all.firstOrNull;
  }

  /// Adds a FreeSocks account from its subscription link (the https or the ssconf form) and makes it the one in use.
  /// Null when the text is not such a link, or the servers of the account could not be read.
  /// [number] is the 32-digit number of the account when the app made it: it stays on this phone (a file of its own, kept out of
  /// the backups) so the app can sign in to change the way of connecting. [method] is the way the key was made with.
  Future<ServerGroup?> addFreeSocks(String text, {String? number, String method = 'websocket'}) async {
    final id = RegExp(r'freesocks\.org/api/v1/sub/([A-Za-z0-9_-]+)').firstMatch(text)?[1];
    if (id == null) return null;
    final url = 'https://freesocks.org/api/v1/sub/$id';
    final existed = subscriptions.any((s) => s.url == url);
    await importText('$url#FreeSocks');
    final g = subscriptions.where((s) => s.url == url).firstOrNull;
    if (g == null) return null;
    if (g.configs.isEmpty) {
      if (!existed) removeSubscription(g);
      return null;
    }
    if (number != null && number.length >= 20) {
      _freeSocksKeep[g.id] = {'number': number, 'method': method};
      _saveFreeSocksKeep();
    }
    if (!showFreeSocks) {
      showFreeSocks = true; // an account that was just added is shown
      _saveSettings();
    }
    setFreeSocksActive(g);
    notifyListeners();
    return g;
  }

  /// Per account (by the id of its group): `number` (kept on this phone only) and `method` (websocket, reality, xhttp or privacy).
  final Map<String, Map<String, String>> _freeSocksKeep = {};
  static const _freeSocksKeepFile = 'freesocks_accounts.json';

  /// The number of the account, or null when the app did not make the account (a link that was pasted).
  String? freeSocksNumber(ServerGroup g) => _freeSocksKeep[g.id]?['number'];

  /// The way of connecting the key of the account was last set to by the app (the default one is WebSocket).
  /// `unknown` for an account whose number the user typed (what its key is set to was not seen by the app).
  String freeSocksMethod(ServerGroup g) => _freeSocksKeep[g.id]?['method'] ?? 'websocket';

  /// Keeps the number the user typed for an account the app did not make (a link that was added), so the app can sign in to it.
  void setFreeSocksNumber(ServerGroup g, String number) {
    _freeSocksKeep[g.id] = {'number': number, 'method': _freeSocksKeep[g.id]?['method'] ?? 'unknown'};
    _saveFreeSocksKeep();
    notifyListeners();
  }

  /// Notes that the key of [g] was switched to [method] on the site, and loads the servers of the new way.
  Future<void> setFreeSocksMethod(ServerGroup g, String method) async {
    final keep = _freeSocksKeep[g.id];
    if (keep == null) return;
    keep['method'] = method;
    _saveFreeSocksKeep();
    notifyListeners();
    await refreshSubscription(g);
  }

  void _saveFreeSocksKeep() {
    VpnChannel.writeFile(_freeSocksKeepFile, jsonEncode(_freeSocksKeep)).catchError((_) {});
  }

  Future<void> _loadFreeSocksKeep() async {
    try {
      final raw = await VpnChannel.readFile(_freeSocksKeepFile);
      if (raw == null || raw.isEmpty) return;
      final j = jsonDecode(raw);
      if (j is! Map) return;
      for (final e in j.entries) {
        final v = e.value;
        if (v is Map && v['number'] is String) {
          _freeSocksKeep['${e.key}'] = {
            'number': v['number'] as String,
            'method': v['method'] is String ? v['method'] as String : 'websocket',
          };
        }
      }
    } catch (_) {}
  }

  /// Makes [g] the FreeSocks account in use; the servers of the others leave the list.
  void setFreeSocksActive(ServerGroup g) {
    if (!isFreeSocks(g) || freeSocksActiveId == g.id) return;
    freeSocksActiveId = g.id;
    final dropped = selected != null && !all.contains(selected);
    if (dropped) selected = null;
    _saveSettings();
    _save();
    notifyListeners();
    if (dropped) reconnectIfConnected();
  }

  List<ServerGroup> get groups {
    final base = [
      if (showCollector) collector,
      if (warp.enabled && warpGroup.configs.isNotEmpty) warpGroup,
      if (mozilla.enabled && mozillaGroup.configs.isNotEmpty) mozillaGroup,
      ...subscriptions.where((g) => !isFreeSocks(g) || (showFreeSocks && identical(g, freeSocksActive))),
      if (showVpnGate && vpnGateGroup.configs.isNotEmpty) vpnGateGroup,
      if (cleanGroup.configs.isNotEmpty) cleanGroup,
      manual,
    ];
    int rank(ServerGroup g) {
      final i = groupOrder.indexOf(g.id);
      return i < 0 ? 1 << 20 : i;
    }

    final order = {for (var i = 0; i < base.length; i++) base[i]: i};
    return List.of(base)
      ..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : order[a]!.compareTo(order[b]!);
      });
  }

  /// Moves [g] next to [target] after the user dragged it there.
  void moveGroup(ServerGroup g, ServerGroup target, {required bool after}) {
    if (identical(g, target)) return;
    final ids = groups.map((e) => e.id).toList()..remove(g.id);
    final i = ids.indexOf(target.id);
    ids.insert(after ? i + 1 : i, g.id);
    groupOrder = ids;
    _saveSettings();
  }

  /// Every config of every group.
  Iterable<ProxyConfig> get all => groups.expand((g) => g.configs);

  /// Real delay needs a throw-away core outside the tunnel, so it is off while the VPN is up.
  bool get _real => !connected && !transitioning;

  int get aliveCount => all.where((c) => c.isAlive).length;

  bool get connected => vpn.status == VpnStatus.started;
  bool get transitioning =>
      vpn.status == VpnStatus.starting || vpn.status == VpnStatus.stopping;

  /// When a report of each kind of core failure was last sent from this run.
  final _coreReportedAt = <String, DateTime>{};

  /// Whether a report of [kind] may go now: at most one an hour.
  bool _coreReportDue(String kind) {
    final now = DateTime.now();
    final last = _coreReportedAt[kind];
    if (last != null && now.difference(last) < const Duration(hours: 1)) return false;
    _coreReportedAt[kind] = now;
    return true;
  }

  /// The servers a real delay test found to need Xray (see [XrayLearned]).
  static const _xrayLearnedFile = 'xray_learned.json';

  Future<void> init() async {
    XrayLearned.onChange = (text) => VpnChannel.writeFile(_xrayLearnedFile, text).catchError((_) {});
    try {
      XrayLearned.restore(await VpnChannel.readFile(_xrayLearnedFile));
    } catch (_) {}
    await _loadFreeSocksKeep();
    _sub = VpnChannel.states.listen((s) {
      final changed = s.status != vpn.status;
      final before = vpn.status;
      // One of the servers taken along (see [_spareServers]) was refused by the core, which then does not start at all: the
      // connection is made again with the chosen server alone, and so are the next ones.
      if (s.status == VpnStatus.error && before == VpnStatus.starting && _live != null && refusedServer(s.error ?? '')) {
        log('The core refused one of the servers taken along (${s.error}); connecting without them', tag: LogTag.connection);
        _live = null;
        _sparesRefused = true;
        _preparing = false;
        _show(VpnStatus.stopped);
        final id = _startId;
        Timer(const Duration(milliseconds: 400), () {
          if (id == _startId && _idle) unawaited(toggle());
        });
        return;
      }
      vpn = s;
      if (changed &&
          (s.status == VpnStatus.stopped || s.status == VpnStatus.error) &&
          (before == VpnStatus.started ||
              before == VpnStatus.starting ||
              before == VpnStatus.stopping)) {
        _noteDisconnect(s);
        // The core stopped on its own or did not start: a report of it (the server and the link
        // are removed from the text; "revoked" is the user taking the VPN away, not a fault).
        if (s.status == VpnStatus.error && s.error != 'revoked') {
          final reason = (s.error ?? '').trim().isEmpty ? 'no reason given' : s.error!;
          // A server name that cannot be looked up, or an unreachable network, is not a fault of the app.
          // Nor is a failure the user was told about in words (OpenVPN's login refused, a blocked handshake).
          // A core that stopped after it had been running, with only connection errors in its last words, was cut
          // by the network, not broken. And one report of the same kind an hour is enough from one run: the same
          // server or the same machine fails again and again with the same words.
          final started = before == VpnStatus.starting;
          if (!isNetworkFailureText(reason) &&
              !isExpectedCoreFailure(reason) &&
              !isCoreLogNoise(reason, starting: started) &&
              _coreReportDue(started ? 'core_start_failed' : 'core_exit')) {
            CrashHub.report(StateError(reason), null, kind: started ? 'core_start_failed' : 'core_exit', message: reason);
          }
        }
      }
      _preparing = false;
      if (s.status != VpnStatus.started) {
        traffic.value = Traffic.zero;
        _lastDown = _lastUp = 0;
        _lastTick = null;
        _baselined = false;
        downHistory.clear();
        upHistory.clear();
        if (_usageTimer != null) {
          _usageTimer!.cancel();
          _writeUsage();
        }
        liveDelay = null;
      }
      if (changed) _syncStandby(const Duration(milliseconds: 800), false);
      if (changed) {
        if (s.status == VpnStatus.started) buzz();
        if (s.status == VpnStatus.stopped) buzz();
        if (s.status == VpnStatus.error) buzz(strong: true);
      }
      if (s.status == VpnStatus.started && changed) {
        _armLimits();
        if (measurePing) _measureLive();
        _misses = 0;
        _healthDown = 0;
        _watch?.cancel();
        _watch = Timer.periodic(const Duration(seconds: 20), (_) {
          _refreshActive();
          _healthTick();
          pullCoreLog();
        });
        Future<void>.delayed(const Duration(seconds: 3), _refreshActive);
        _refreshListsSoon();
      } else if (s.status != VpnStatus.started) {
        _disarmLimits();
        _watch?.cancel();
        _watch = null;
        _listsTimer?.cancel();
        if (changed && (s.status == VpnStatus.stopped || s.status == VpnStatus.error)) _warmLookup(const Duration(seconds: 3));
      }
      // What the core said on the way to this state belongs before the line of the state itself.
      if (changed) unawaited(pullCoreLog());
      if (s.status == VpnStatus.error) {
        final reason = s.error ?? '';
        message = (t) => t.connectFailed(reason);
      } else if (changed) {
        switch (s.status) {
          case VpnStatus.started:
            final asked = _connectAsked;
            _connectAsked = null;
            log('Connected${asked == null ? '' : ' in ${DateTime.now().difference(asked).inMilliseconds} ms'}',
                level: LogLevel.info, tag: LogTag.connection);
          case VpnStatus.stopped:
            log('Disconnected', level: LogLevel.info, tag: LogTag.connection);
          default:
        }
      }
      notifyListeners();
    });

    await _loadSettings();
    settingsLoaded = true;
    notifyListeners();
    // The usage count starts as soon as the settings are known (its switch and the way of sending are
    // among them): it no longer waits for the servers to be read and the subscriptions to be updated.
    usage.addListener(notifyListeners);
    unawaited(usage.startup().catchError((Object _) {}));
    _warmLookup(const Duration(seconds: 5));
    if (Platform.isWindows) {
      OvpnRunner.cleanLeftovers(await VpnChannel.dataDir()).catchError((Object _) {});
    }
    await _loadLogs();
    await _loadUsage();
    // Only now: samples that came in earlier would be overwritten by the saved numbers.
    _listenTraffic();
    await _loadServers();
    serversLoaded = true;
    notifyListeners();
    delayTestUrl = delayUrl;
    if (idleNotification) VpnChannel.setIdleNotification(true);
    VpnChannel.scheduleSubUpdates(autoUpdateSubs).catchError((_) {});
    if (isDesktop) {
      DesktopVpn.instance.standby.addListener(notifyListeners);
      // The connection is up but the desktop's proxy setting could not be made: say so, since
      // programs that follow that setting would not go through the proxy.
      DesktopVpn.instance.proxyIssue.addListener(() {
        if (DesktopVpn.instance.proxyIssue.value) _notice('proxyNotSet');
        notifyListeners();
      });
    }
    _syncStandby(const Duration(seconds: 1));
    _dueTimer?.cancel();
    _dueTimer = Timer.periodic(const Duration(minutes: 10), (_) {
      if (autoUpdateSubs) _updateDueSubscriptions();
    });
    notifyListeners();
    // Nothing is tested on its own: the user pings when they want to.
    await _applyCachedSubscriptions();
    for (final g in subscriptions) {
      checkUsage(g);
    }
    if (showCollector && collector.configs.isEmpty) await refreshCollector();
    if (updateOnStartup) await _updateSubscriptionsOnStartup();
    warp.addListener(notifyListeners);
    unawaited(warp.startup().catchError((Object _) {}));
    mozilla.addListener(notifyListeners);
    if (mozillaAvailable) unawaited(mozilla.startup().catchError((Object _) {}));
  }

  /// Uses what the background job downloaded while the app was closed.
  Future<void> _applyCachedSubscriptions() async {
    for (final g in List.of(subscriptions)) {
      try {
        // The background job could not trust this provider's certificate.
        if (await VpnChannel.readFile('subcache/${g.id}.error') != null) {
          await VpnChannel.deleteFile('subcache/${g.id}.error');
          if (!allowInsecure) _notice('subCertError', {'name': g.name});
        }
        final raw = await VpnChannel.readFile('subcache/${g.id}.json');
        if (raw == null) continue;
        final j = jsonDecode(raw) as Map<String, dynamic>;
        final time = (j['time'] as num?)?.toInt() ?? 0;
        if (time <= g.updatedAt) continue;
        final fetched = Fetched.fromHeaders(
            j['body'] as String? ?? '',
            j['profileTitle'] as String?,
            j['disposition'] as String?,
            j['userinfo'] as String?,
            meta: ProviderMeta.fromHeaders((name) => switch (name) {
                  'profile-update-interval' => j['interval'] as String?,
                  'routing' => j['routing'] as String?,
                  'routing-enable' => j['routingEnable'] as String?,
                  'support-url' => j['supportUrl'] as String?,
                  'profile-web-page-url' => j['webPage'] as String?,
                  'announce' => j['announce'] as String?,
                  _ => null,
                }));
        await _applyFetched(g, fetched, time);
      } catch (_) {
        // a broken cache file is ignored
      }
    }
    _save();
    notifyListeners();
  }

  /// The subscription the servers all come from, if there is exactly one.
  ServerGroup? subscriptionOf(List<ProxyConfig> servers) {
    ServerGroup? found;
    for (final c in servers) {
      final g = subscriptions.where((g) => g.configs.contains(c)).firstOrNull;
      if (g == null || (found != null && found != g)) return null;
      found = g;
    }
    return found;
  }

  /// The provider's routing rules to apply when connecting with [servers]: only when the
  /// subscription has them, the provider allows them and the user has not turned them off.
  ProviderRouting? routingFor(List<ProxyConfig> servers) {
    final g = subscriptionOf(servers);
    if (g == null || !g.routingOn || !g.routingByProvider) return null;
    final r = g.routing;
    return r == null || r.isEmpty ? null : r;
  }

  /// Sets the hours between two downloads of [g] (null: take the provider's value again, or the
  /// app's when the provider sets none). The value stays through updates.
  void setSubscriptionInterval(ServerGroup g, int? hours) {
    g.customInterval = hours?.clamp(1, 24 * 30);
    _writeServers();
    notifyListeners();
  }

  void setSubscriptionRouting(ServerGroup g, bool on) {
    g.routingOn = on;
    _writeServers();
    notifyListeners();
    reconnectIfConnected();
  }

  /// How long a subscription may go without a download: its own interval, else the app's.
  Duration intervalOf(ServerGroup g) => Duration(hours: g.intervalHours ?? subInterval);

  bool isDue(ServerGroup g, [DateTime? now]) =>
      (now ?? DateTime.now()).millisecondsSinceEpoch - g.updatedAt >= intervalOf(g).inMilliseconds;

  /// Downloads the subscriptions whose time has come (each has its own interval).
  Future<void> _updateDueSubscriptions() async {
    for (final g in List.of(subscriptions)) {
      // A list that failed or came back empty is not asked for again for an hour.
      final tried = _lastAttempt[g.id] ?? 0;
      final waited = DateTime.now().millisecondsSinceEpoch - tried;
      if (isDue(g) && !refreshing.contains(g.id) && waited > const Duration(hours: 1).inMilliseconds) {
        await refreshSubscription(g);
      }
    }
  }

  Future<void> _updateSubscriptionsOnStartup() => _updateDueSubscriptions();

  /// After a list was replaced by new objects the chosen server follows to its new copy; if the
  /// list no longer has it, the choice goes back to automatic.
  void _keepSelected() {
    final chosen = selected;
    if (chosen == null || all.contains(chosen)) return;
    selected = all.where((c) => c.key == chosen.key).firstOrNull ??
        // A provider that rotated the credentials or path keeps the server's name and address.
        all
            .where((c) =>
                c.protocol == chosen.protocol &&
                c.host == chosen.host &&
                c.port == chosen.port &&
                c.name == chosen.name)
            .firstOrNull;
  }

  /// Puts a downloaded subscription into [g]. Returns how many configs it has.
  Future<int> _applyFetched(ServerGroup g, Fetched fetched, int time,
      {bool naming = false}) async {
    // The provider's name is only taken when the subscription is added; later updates never
    // rename it.
    final title = fetched.title;
    if (naming && title != null && g.name == Uri.tryParse(g.url ?? '')?.host) {
      g.name = title;
    }
    final links = await extractSubscriptionLinksInBackground(fetched.body);
    final parsed = await parseLinksInBackground(links, shuffle: false);
    // An answer without servers (an error page, an empty list) changes nothing.
    if (parsed.isEmpty) return 0;
    g.info = fetched.info;
    final meta = fetched.meta;
    g.providerInterval = meta.intervalHours;
    g.routing = ProviderRouting.parse(meta.routing);
    g.routingByProvider = meta.routingEnabled;
    g.supportUrl = meta.supportUrl;
    g.webPage = meta.webPage;
    g.announce = meta.announce;
    checkUsage(g);
    // Configs that were already there keep their ping.
    final known = {for (final c in g.configs) c.key: c};
    for (final c in parsed) {
      _keepDelay(c, known[c.key]);
    }
    g.configs
      ..clear()
      ..addAll(parsed);
    if (known.values.any((c) => c.latencyMs != null)) _sort(g);
    g.updatedAt = time;
    _keepSelected();
    return parsed.length;
  }

  /// The delay measured of [from] is that of [to] too (the same server, made again), with what it was measured to: domestic sites only.
  static void _keepDelay(ProxyConfig to, ProxyConfig? from) {
    if (from == null || from.latencyMs == null || to.latencyMs != null) return;
    to
      ..latencyMs = from.latencyMs
      ..domesticOnly = from.domesticOnly;
  }

  @override
  void dispose() {
    _sub?.cancel();
    _watch?.cancel();
    _dueTimer?.cancel();
    _trafficSub?.cancel();
    traffic.dispose();
    logRevision.dispose();
    super.dispose();
  }

  bool get _idle =>
      vpn.status == VpnStatus.stopped || vpn.status == VpnStatus.error;

  /// A server can be picked while disconnected, or while connected if the app may
  /// restart the connection for it.
  bool get canSelect => _idle || (connected && restartOnChange);

  Future<void> select(ProxyConfig? config) async {
    if (!canSelect) return;
    selected = identical(selected, config) ? null : config;
    // A WARP server picked from its group is the way of connecting in use from now on.
    final pick = selected;
    if (pick != null && warpGroup.configs.any((c) => identical(c, pick))) warp.follow(pick);
    // The same for the Firefox VPN: the place of the server picked is the one in use from now on.
    if (pick != null && mozillaGroup.configs.any((c) => identical(c, pick))) mozilla.follow(pick);
    _save();
    notifyListeners();
    if (connected) {
      final id = _startId;
      final live = pick != null && await _switchLive(pick);
      // (Another choice, or a disconnect, that came meanwhile has done its own.)
      if (!live && connected && id == _startId && identical(selected, pick)) await _reconnect();
    }
    _syncStandby();
    _warmLookup();
  }

  // ---------------------------------------------------------------- changing the server while connected (see live_switch.dart)

  /// The servers the core of the connection can be moved between; null when it can only be changed by making it again.
  _LivePool? _live;

  /// The same of the core that keeps the proxy up on a computer. It is [_live] itself when that core is the connection.
  _LivePool? _standbyLive;
  bool _sparesRefused = false;
  Future<void> _liveTurn = Future.value();

  /// The other servers a connection with [main] takes along, the likeliest to be picked first: those of its own list, then the
  /// rest, the fastest first. None when something of the connection depends on its server.
  List<ProxyConfig> _spareServers(ProxyConfig main, ProviderRouting? routing) {
    if (!restartOnChange || _sparesRefused || !switchesLive(main, net.core)) return const [];
    // (The hops of a chain are made once for every server: one that starts with the core, such as WARP over WireGuard, would run
    // many times with the same key.)
    bool quiet(ChainPlan p) => !p.blocked && p.helperAt < 0 && [...p.entry, ...p.exit].every((h) => switchesLive(h, net.core));
    if (!quiet(chainPlans([main]).first)) return const [];
    final own = groups.where((g) => g.configs.any((c) => identical(c, main))).firstOrNull;
    List<ProxyConfig> usable(Iterable<ProxyConfig> list) =>
        list.where((c) => !identical(c, main) && c.latencyMs != -1 && switchesLive(c, net.core) && !isDangerous(c)).toList()
          ..sort((a, b) => _rank(a).compareTo(_rank(b)));
    final out = <ProxyConfig>[];
    for (final c in usable(own?.configs ?? const <ProxyConfig>[])
        .followedBy(usable(groups.where((g) => !identical(g, own)).expand((g) => g.configs)))) {
      if (out.length >= spareLimit) break;
      if (!identical(routingFor([c]), routing)) continue;
      if (quiet(chainPlans([c]).first)) out.add(c);
    }
    return out;
  }

  /// The servers a core started for [main] can be moved between, or null when it is to have that one alone.
  _LivePool? _poolFor(ProxyConfig main, ProviderRouting? routing) {
    final spares = _spareServers(main, routing);
    return spares.isEmpty
        ? null
        : _LivePool([main, ...spares], [for (final c in [main, ...spares]) chainPlans([c]).first], routing);
  }

  /// The tag of [pick] in [pool], or null when it is not there as it is now (its link, its chain, the rules it brings).
  String? _tagIn(_LivePool? pool, ProxyConfig pick) {
    if (pool == null || !switchesLive(pick, net.core) || !identical(routingFor([pick]), pool.routing)) return null;
    final i = pool.servers.indexWhere((c) => identical(c, pick) || c.link == pick.link);
    if (i < 0 || chainPlans([pick]).first.signature != pool.plans[i].signature) return null;
    return pool.tagOf(i);
  }

  /// Moves the running connection to [pick] without ending it. False when the core does not have that server (as it is now).
  Future<bool> _switchLive(ProxyConfig pick) {
    final run = _liveTurn.then((_) => _switchLiveNow(pick)); // one at a time: the last one picked is the one that stays
    _liveTurn = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<bool> _switchLiveNow(ProxyConfig pick) async {
    if (!identical(selected, pick)) return true;
    final id = _startId;
    final pool = _live;
    final core = api;
    final tag = _tagIn(pool, pick);
    if (pool == null || core == null || tag == null) return false;
    // On a computer the proxy can be kept by a core of its own beside the tunnel: it is moved too, or neither is.
    final kept = _standbyLive;
    final adopted = identical(pool, kept);
    if (isDesktop && standbyUp && !adopted) {
      final keptTag = _tagIn(kept, pick);
      if (kept == null || keptTag == null) return false;
      if (!await _move(kept, CoreApi(_standbyApi, _standbySecret ?? ''), keptTag, id)) return false;
      _standbyMoved(pick);
    }
    final same = pool.tag == tag;
    if (!await _move(pool, core, tag, id)) return false;
    if (adopted) _standbyMoved(pick);
    if (same || id != _startId || !connected) return true;
    log('Switched to ${pick.name} (${pick.label}) without disconnecting', level: LogLevel.info, tag: LogTag.connection);
    liveDelay = null;
    notifyListeners();
    if (!isDesktop) {
      final standby = pool.standbyConfig;
      unawaited(VpnChannel.serverSwitched(pick.name, switchedConfig(pool.config, tag),
          standbyConfig: standby == null ? null : switchedConfig(standby, tag)));
    }
    if (measurePing) unawaited(_measureLive());
    return true;
  }

  /// The core that keeps the proxy is on [pick] now: it is left alone (or becomes the connection) as if it had begun there.
  void _standbyMoved(ProxyConfig pick) {
    _standbyChosen = [pick];
    _standbyAuto = false;
    _standbyKey = _standbyKeyOf([pick], routingFor([pick]));
  }

  /// Tells [core] to use the server [tag] of [pool].
  Future<bool> _move(_LivePool pool, CoreApi core, String tag, int id) async {
    final old = pool.tag;
    if (old == tag) return true;
    if (!await core.put('/proxies/proxy', {'name': tag})) return false;
    pool.tag = tag;
    unawaited(_dropQuiet(core, pool, old, id));
    return true;
  }

  /// Ends the connections that stay on the server [tag], which was left, and carry nothing for some seconds: an app that waits on
  /// one of a server that died begins again at once, while a download goes on to its end.
  Future<void> _dropQuiet(CoreApi core, _LivePool pool, String tag, int id) async {
    final before = carriedBy(await core.get('/connections'), tag);
    if (before.isEmpty) return;
    await Future<void>.delayed(const Duration(seconds: 5));
    bool over() => id != _startId || !connected || pool.tag == tag;
    if (over()) return;
    final after = carriedBy(await core.get('/connections'), tag);
    for (final e in after.entries) {
      if (over()) return;
      if (before[e.key] == e.value) await core.delete('/connections/${e.key}');
    }
  }

  Timer? _warmTimer;

  /// While disconnected, the names of the servers a connection would use are looked up ahead (over
  /// encrypted DNS, as at a connection) and again before the answer is forgotten, so that a
  /// connection finds them ready instead of waiting for the lookup.
  void _warmLookup([Duration after = const Duration(seconds: 1), bool again = false]) {
    _warmTimer?.cancel();
    if (!net.encryptedLookup || net.strictDns) return;
    if (!again) _warmRounds = 0;
    _warmTimer = Timer(after, () async {
      if (!_idle || _preparing || all.isEmpty) return;
      try {
        // A group of many servers (the automatic mode) is left to the core: too many names to ask.
        final chosen = _chosenServers();
        if (chosen.length <= 5) await _resolveAhead(chosen);
      } catch (e) {
        _logQuiet('Looking the server names up ahead', e);
      }
      // Again before the answers are forgotten, a few times while nothing is asked of the app (a pick,
      // a connection or a disconnect starts it over): an app left open in the tray does not ask for ever.
      if (++_warmRounds < 3) _warmLookup(const Duration(minutes: 9), true);
    });
  }

  var _warmRounds = 0;

  Future<void> _reconnect() async {
    _expectStop = true;
    await VpnChannel.stop();
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (vpn.status != VpnStatus.stopped &&
        vpn.status != VpnStatus.error &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Not stopped after all: connecting now would tap a connection that is still going down.
    if (!_idle) {
      log('The connection did not stop in time; it was not restarted');
      return;
    }
    await toggle();
  }

  // ---------------------------------------------------------------- settings

  /// Reads a saved JSON file, or its last good copy when the file itself is damaged. [broken] is
  /// true when the file is there but neither it nor its copy can be read: such a file must not be
  /// written over as if it were new. A file that is not there gives no data and is not broken.
  Future<({Map<String, dynamic>? data, bool broken})> _readJson(String name) async {
    Future<Map<String, dynamic>?> read(String n) async {
      final raw = await VpnChannel.readFile(n);
      if (raw == null) return null;
      final j = jsonDecode(raw);
      if (j is! Map<String, dynamic>) throw const FormatException('not an object');
      return j;
    }

    try {
      return (data: await read(name), broken: false);
    } catch (e) {
      log('$name could not be read: $e');
      try {
        final copy = await read('$name.bak');
        if (copy != null) {
          log('$name was restored from its last good copy');
          return (data: copy, broken: false);
        }
      } catch (_) {}
      return (data: null, broken: true);
    }
  }

  Future<void> _loadSettings() async {
    final read = await _readJson(_settingsFile);
    if (read.broken) {
      _settingsLocked = true;
      _notice('storeUnreadable', {'file': _settingsFile});
      return;
    }
    final j = read.data;
    if (j == null) return;
    try {
      themeMode = ThemeMode.values.firstWhere((m) => m.name == j['theme'],
          orElse: () => ThemeMode.system);
      appIcon = AppIcon.normalize(j['appIcon'] as String?);
      disguiseName = j['disguiseName'] is String ? j['disguiseName'] as String : '';
      panicCode = j['panicCode'] == true;
      final lang = j['language'] as String?;
      languageCode = S.languageNames.containsKey(lang) ? lang : null;
      bool flag(String k, bool d) => j[k] is bool ? j[k] as bool : d;
      autoUpdateSubs = flag('autoUpdateSubs', true);
      updateOnStartup = flag('updateOnStartup', true);
      updatePrerelease = flag('updatePrerelease', false);
      // Test versions are asked about at each manual check, not kept as a setting.
      includePrerelease = false;
      // A new key: the old "allowInsecure" was on for everybody and is not carried over.
      allowInsecure = flag('subInsecure', false);
      collectorAllowInsecure = flag('collectorInsecure', false);
      collectorSource = j['collectorSource'] is String ? j['collectorSource'] as String : null;
      collector.updatedAt = (j['collectorUpdated'] as num?)?.toInt() ?? 0;
      autoConnect = flag('autoConnect', false);
      final sm = j['sleepMinutes'];
      sleepMinutes = sm is int && sm >= 0 && sm <= 24 * 60 ? sm : 0;
      final cm = j['dailyCapMb'];
      dailyCapMb = cm is int && cm >= 0 && cm <= 10 * 1024 * 1024 ? cm : 0;
      restartOnChange = flag('restartOnChange', true);
      confirmDelete = flag('confirmDelete', true);
      batteryAsked = flag('batteryAsked', false);
      starSince = (j['starSince'] as num?)?.toInt() ?? 0;
      starOpens = (j['starOpens'] as num?)?.toInt() ?? 0;
      starAsked = (j['starAsked'] as num?)?.toInt() ?? 0;
      starNext = (j['starNext'] as num?)?.toInt() ?? 0;
      starDone = flag('starDone', false);
      onboarded = flag('onboarded', true);
      homeCountry = j['homeCountry'] is String ? j['homeCountry'] as String : '';
      showCollector = flag('showCollector', true);
      showVpnGate = flag('showVpnGate', true);
      showFreeSocks = flag('showFreeSocks', true);
      final order = j['groupOrder'];
      if (order is List) groupOrder = order.whereType<String>().toList();
      showSpeed = flag('showSpeed', true);
      showVolume = flag('showVolume', false);
      showName = flag('showName', true);
      idleNotification = flag('idleNotification', true);
      haptics = flag('haptics', true);
      removeDeadChoice = flag('removeDeadChoice', false);
      vpnGateUpdated = (j['vpnGateUpdated'] as num?)?.toInt() ?? 0;
      freeSocksActiveId = j['freeSocksActive'] is String ? j['freeSocksActive'] as String : '';
      themeColor = j['themeColor'] == 'system' ? 'system' : 'teal';
      blackTheme = flag('blackTheme', false);
      showSpeedGraph = flag('showSpeedGraph', true);
      usageAlerts = flag('usageAlerts', true);
      measurePing = flag('measurePing', true);
      final si = j['subInterval'];
      if (si is int && si >= 1 && si <= 24 * 30) subInterval = si;
      final seen = j['alertSeen'];
      if (seen is Map) {
        for (final e in seen.entries) {
          if (e.value is String && (e.value as String).length == 2) {
            _alertSeen['${e.key}'] = e.value as String;
          }
        }
      }
      final url = j['delayUrl'];
      if (url is String && url.startsWith('http') && url != oldDefaultDelayUrl) {
        delayUrl = url;
      }
      final n = j['net'];
      if (n is Map<String, dynamic>) net.load(n);
      chains.load(j['chains']);
      // The one server of the network settings that every connection went through first is now a rule of the app.
      if (net.chain.isNotEmpty) {
        if (chains.global.before == null) chains.global = chains.global.withBefore([net.chain]);
        net.chain = '';
      }
    } catch (_) {
      // keep the default
    }
  }

  /// Writes a stored file; a file that could not be read is set aside first (kept as
  /// `<name>.broken`) so that it is not lost.
  Future<void> _store(String name, String data, {required bool locked}) async {
    // After an erase nothing is written back (a timer of a save that was waiting must not bring the data back).
    if (_erased) return;
    if (locked) {
      try {
        await VpnChannel.moveAside(name);
      } catch (_) {}
    }
    await VpnChannel.writeFile(name, data);
  }

  void _saveSettings() {
    final locked = _settingsLocked;
    _settingsLocked = false;
    _store(_settingsFile, jsonEncode(_settingsMap()), locked: locked).catchError((_) {});
    notifyListeners();
  }

  /// Everything the settings file holds, as it is now.
  Map<String, dynamic> _settingsMap() => {
          'theme': themeMode.name,
          'appIcon': appIcon,
          'disguiseName': disguiseName,
          'panicCode': panicCode,
          'language': languageCode,
          'autoUpdateSubs': autoUpdateSubs,
          'updateOnStartup': updateOnStartup,
          'updatePrerelease': updatePrerelease,
          'subInsecure': allowInsecure,
          'collectorInsecure': collectorAllowInsecure,
          'collectorSource': collectorSource,
          'collectorUpdated': collector.updatedAt,
          'autoConnect': autoConnect,
          'sleepMinutes': sleepMinutes,
          'dailyCapMb': dailyCapMb,
          'restartOnChange': restartOnChange,
          'confirmDelete': confirmDelete,
          'batteryAsked': batteryAsked,
          'starSince': starSince,
          'starOpens': starOpens,
          'starAsked': starAsked,
          'starNext': starNext,
          'starDone': starDone,
          'onboarded': onboarded,
          'homeCountry': homeCountry,
          'showCollector': showCollector,
          'showVpnGate': showVpnGate,
          'showFreeSocks': showFreeSocks,
          'groupOrder': groupOrder,
          'showSpeed': showSpeed,
          'showVolume': showVolume,
          'showName': showName,
          'idleNotification': idleNotification,
          'haptics': haptics,
          'removeDeadChoice': removeDeadChoice,
          'vpnGateUpdated': vpnGateUpdated,
          'freeSocksActive': freeSocksActiveId,
          'themeColor': themeColor,
          'blackTheme': blackTheme,
          'showSpeedGraph': showSpeedGraph,
          'usageAlerts': usageAlerts,
          'measurePing': measurePing,
          'subInterval': subInterval,
          'alertSeen': _alertSeen,
          'delayUrl': delayUrl,
          'net': net.toJson(),
          'chains': chains.toJson(),
        };

  /// Changes one of the switches in Settings.
  /// "Remember my choice" in the question before a real delay test: the next one starts with the same answer.
  void rememberRealDelay(bool removeDead) {
    removeDeadChoice = removeDead;
    _saveSettings();
    notifyListeners();
  }

  void setFlag(String key, bool value) {
    switch (key) {
      case 'autoUpdateSubs':
        autoUpdateSubs = value;
        VpnChannel.scheduleSubUpdates(value).catchError((_) {});
      case 'updateOnStartup':
        updateOnStartup = value;
      case 'updatePrerelease':
        updatePrerelease = value;
        includePrerelease = value;
      case 'allowInsecure':
        allowInsecure = value;
      case 'autoConnect':
        autoConnect = value;
        if (value) _askVpnPermission();
      case 'restartOnChange':
        restartOnChange = value;
      case 'confirmDelete':
        confirmDelete = value;
      case 'showSpeed':
        showSpeed = value;
      case 'showVolume':
        showVolume = value;
      case 'showName':
        showName = value;
      case 'idleNotification':
        idleNotification = value;
        VpnChannel.setIdleNotification(value);
      case 'haptics':
        haptics = value;
        if (value) buzz();
      case 'blackTheme':
        blackTheme = value;
      case 'showSpeedGraph':
        showSpeedGraph = value;
      case 'measurePing':
        measurePing = value;
      case 'usageAlerts':
        usageAlerts = value;
      case 'showCollector':
        showCollector = value;
        if (!value) {
          if (selected != null && !all.contains(selected)) selected = null;
          _save();
        } else if (collector.configs.isEmpty) {
          refreshCollector();
        }
      // (Turned on with no servers yet, the page fetches them and says how it went.)
      case 'showVpnGate':
        showVpnGate = value;
        if (!value && selected != null && !all.contains(selected)) {
          selected = null;
          _save();
        }
      case 'showFreeSocks':
        showFreeSocks = value;
        if (!value && selected != null && !all.contains(selected)) {
          selected = null;
          _save();
        }
    }
    _saveSettings();
    notifyListeners();
  }

  /// Sets the sleep timer (minutes, 0 = off); a connection that runs gets it from now.
  void setSleepMinutes(int minutes) {
    sleepMinutes = minutes < 0 ? 0 : minutes;
    _saveSettings();
    if (connected) _armLimits();
    notifyListeners();
  }

  /// Sets the daily data cap (megabytes, 0 = off).
  void setDailyCapMb(int mb) {
    dailyCapMb = mb < 0 ? 0 : mb;
    _saveSettings();
    if (connected) _armCap(); // (the sleep timer goes on)
    notifyListeners();
  }

  /// The data of today in bytes (download and upload).
  int get usedToday {
    final day = dayUsage[_dayKey(DateTime.now())];
    return day == null ? 0 : day[0] + day[1];
  }

  /// A connection is up: starts its sleep timer and tells the phone's VPN service the limits (it holds them
  /// while the screen is closed). A connection made when today's data is over the cap is let be: it was asked for.
  void _armLimits() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepEndsAt = null;
    if (sleepMinutes > 0) {
      sleepEndsAt = DateTime.now().add(Duration(minutes: sleepMinutes));
      _sleepTimer = Timer(Duration(minutes: sleepMinutes), () => _limitReached('reasonTimer'));
    }
    _armCap();
  }

  /// The daily cap alone: counts what is left of today and tells the service.
  void _armCap() {
    _capDay = _dayKey(DateTime.now());
    final cap = dailyCapMb * 1024 * 1024;
    _capHit = cap > 0 && usedToday >= cap;
    VpnChannel.setLimits(
        stopAtMs: sleepEndsAt?.millisecondsSinceEpoch ?? 0,
        capLeftBytes: cap > 0 && !_capHit ? cap - usedToday : -1);
  }

  void _disarmLimits() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepEndsAt = null;
    _capHit = false;
  }

  /// The sleep timer ran out or the data of today reached the cap: ends the connection and says why.
  void _limitReached(String reasonKey) {
    if (!connected) return;
    _forcedReason = (key: reasonKey, args: const <String, Object>{});
    unawaited(toggle());
  }

  /// Booting without a stored VPN permission would fail silently, so ask while the user is here.
  Future<void> _askVpnPermission() async {
    if (await VpnChannel.prepare()) return;
    autoConnect = false;
    _saveSettings();
    notifyListeners();
  }

  /// Changes a network option. Options that only apply to a new connection restart a running one.
  Future<void> updateNet(void Function(NetOptions o) change,
      {bool reconnect = true}) async {
    change(net);
    _saveSettings();
    final fetch = _listFetch();
    if ((net.bypass.isNotEmpty || net.blockAds) && fetch != null) {
      // Fetched now, so that the next connection has them (a connection does not wait for lists).
      ensureRuleSets(await VpnChannel.dataDir(), net.bypass,
              ads: net.blockAds,
              adsLevel: net.adsLevel,
              loadBase: _loadAdBase,
              loadBundled: _loadBundledRules,
              fetch: fetch)
          .catchError((Object e) {
        _logQuiet('Fetching the lists', e);
        return <String, String>{};
      });
    }
    if (reconnect && connected) await _reconnect();
    _syncStandby();
  }

  void setDelayUrl(String url) {
    delayUrl = url;
    delayTestUrl = url;
    _saveSettings();
  }

  /// Ends the first-run guide, keeping the chosen language (null = follow the device) and country.
  void finishOnboarding({String? language, String country = ''}) {
    languageCode = language;
    homeCountry = country;
    onboarded = true;
    _saveSettings();
  }

  void markBatteryAsked() {
    batteryAsked = true;
    _saveSettings();
  }

  void setThemeMode(ThemeMode mode) {
    themeMode = mode;
    _saveSettings();
  }

  void setThemeColor(String value) {
    themeColor = value == 'system' ? 'system' : 'teal';
    _saveSettings();
    notifyListeners();
  }

  /// A short vibration, when the setting is on (the phone only). [strong]: for the end of a connection
  /// that was not asked for.
  void buzz({bool strong = false}) {
    if (!haptics || !Platform.isAndroid) return;
    try {
      strong ? HapticFeedback.mediumImpact() : HapticFeedback.lightImpact();
    } catch (_) {}
  }

  Future<void> setAppIcon(String id) async {
    appIcon = AppIcon.normalize(id);
    // An icon of the picker is Kumo's own look again: the name of a disguise goes.
    if (AppIcon.isPicture(appIcon) && disguiseName.isNotEmpty) {
      disguiseName = '';
      unawaited(VpnChannel.taskLook('', null));
    }
    _saveSettings();
    notifyListeners();
    try {
      await AppIcon.apply(appIcon);
    } catch (_) {}
  }

  /// Android: shows the app as [id] (one of [AppIcon.disguises], or [AppIcon.hidden] for no icon at all) with the
  /// name [name] on its card in the list of recent apps and [icon] (PNG bytes) on it when given.
  Future<void> setDisguise(String id, {String name = '', Uint8List? icon}) async {
    appIcon = AppIcon.normalize(id);
    disguiseName = name;
    _saveSettings();
    notifyListeners();
    try {
      await AppIcon.apply(appIcon);
    } catch (_) {}
    await VpnChannel.taskLook(name, icon);
  }

  /// Turns on or off the erase by the dialled code (Android).
  void setPanicCode(bool on) {
    panicCode = on;
    _saveSettings();
    notifyListeners();
  }

  /// Erases everything the app keeps: the servers, subscriptions, settings, usage numbers, logs and saved
  /// connections, and ends the app. What stays is the look of the app (its icon, its disguise, the language and the
  /// theme, and whether the dialled code erases), so that an erase does not make a disguised app show itself as Kumo.
  /// It asks nothing: the screen that calls it does (see privacy_page.dart).
  Future<void> eraseEverything() async {
    // From here nothing is written: a save that was waiting must not bring the data back.
    _erased = true;
    VpnChannel.erased = true;
    _saveTimer?.cancel();
    _logTimer?.cancel();
    _usageTimer?.cancel();
    try {
      await VpnChannel.stop();
    } catch (_) {}
    final keep = jsonEncode({
      'appIcon': appIcon,
      'disguiseName': disguiseName,
      'panicCode': panicCode,
      'language': languageCode,
      'theme': themeMode.name,
    });
    if (!isDesktop) {
      await VpnChannel.wipeApp(keep);
      return;
    }
    await DesktopVpn.instance.wipeData(keep);
    exit(0);
  }

  void setSubInterval(int hours) {
    subInterval = hours.clamp(1, 24 * 30);
    _saveSettings();
    _writeServers(); // the background job reads the intervals from there
  }

  void setLanguage(String? code) {
    languageCode = code;
    _saveSettings();
  }

  // ---------------------------------------------------------------- storage

  Future<void> _loadServers() async {
    final read = await _readJson(_storeFile);
    if (read.broken) {
      _storeLocked = true;
      _notice('storeUnreadable', {'file': _storeFile});
      return;
    }
    final j = read.data;
    // The WARP server is made before the choice of server is read, so that it can be the chosen one.
    await warp.restoreServer();
    if (mozillaAvailable) await mozilla.restoreServer();
    if (j == null) return;
    // One damaged entry must not take the others down with it (the next save would drop them).
    try {
      // Older versions kept one flat list: that was the collector's.
      collector.configs.addAll(await parseLinksOff(
          ((j['collector'] ?? j['links'] ?? const []) as List).cast<String>(),
          secure: !collectorAllowInsecure));
    } catch (e) {
      log('The saved public list was skipped: $e');
    }
    try {
      manual.configs.addAll(await parseLinksOff(((j['manual'] ?? const []) as List).cast<String>()));
    } catch (e) {
      log('The saved manual configs were skipped: $e');
    }
    try {
      cleanGroup.configs.addAll(await parseLinksOff(((j['clean'] ?? const []) as List).cast<String>()));
    } catch (e) {
      log('The saved clean-IP configs were skipped: $e');
    }
    try {
      // (Without the speed that earlier versions kept in the names.)
      vpnGateGroup.configs.addAll((await parseLinksOff(
              [for (final l in ((j['vpngate'] ?? const []) as List).cast<String>()) withoutVpnGateSpeed(l)]))
          .map(withVpnGateLogin));
    } catch (e) {
      log('The saved VPN Gate servers were skipped: $e');
    }
    // Earlier versions put the VPN Gate servers among the configs added by hand: they move to their own group.
    final oldGate = [for (final c in manual.configs) if (c.isOpenVpn && c.name.contains(vpnGateMark)) c];
    if (oldGate.isNotEmpty) {
      manual.configs.removeWhere(oldGate.contains);
      for (final c in await parseLinksOff([for (final c in oldGate) withoutVpnGateSpeed(c.link)])) {
        if (!vpnGateGroup.configs.any((e) => e.link == c.link)) vpnGateGroup.configs.add(withVpnGateLogin(c));
      }
    }
    try {
      for (final s in (j['subs'] ?? const []) as List) {
        try {
          final m = s as Map<String, dynamic>;
          final g = ServerGroup(m['id'] as String, GroupKind.subscription,
              name: m['name'] as String? ?? '', url: m['url'] as String?)
            ..autoName = m['auto'] == true
            ..userAgent = cleanUserAgent(m['userAgent'] as String?)
            ..headers = cleanSavedHeaders(m['headers'])
            ..info = SubInfo.fromJson(m['info'])
            ..updatedAt = (m['updatedAt'] as num?)?.toInt() ?? 0
            ..providerInterval = (m['providerInterval'] as num?)?.toInt()
            ..customInterval = (m['customInterval'] as num?)?.toInt()
            ..routing = m['routing'] is Map ? ProviderRouting.fromJson(m['routing'] as Map) : null
            ..routingByProvider = m['routingByProvider'] != false
            ..routingOn = m['routingOn'] != false
            ..supportUrl = m['supportUrl'] as String?
            ..webPage = m['webPage'] as String?
            ..announce = m['announce'] as String?;
          g.configs.addAll(await parseLinksOff((m['links'] as List).cast<String>()));
          subscriptions.add(g);
        } catch (e) {
          log('A saved subscription was skipped: $e');
        }
      }
    } catch (e) {
      log('The saved subscriptions were skipped: $e');
    }
    try {
      final pings = (j['pings'] as Map?) ?? const {};
      for (final c in _everyConfig) {
        // The key of this version, or the whole link that older versions used.
        final ms = pings[pingKey(c.link)] ?? pings[c.link];
        if (ms is num) c.latencyMs = ms.toInt();
      }
      final domestic = {...((j['domestic'] as List?) ?? const [])};
      if (domestic.isNotEmpty) {
        for (final c in _everyConfig) {
          if (c.isAlive && domestic.contains(pingKey(c.link))) c.domesticOnly = true;
        }
      }
      for (final g in [collector, manual, cleanGroup, vpnGateGroup, ...subscriptions]) {
        if (g.configs.any((c) => c.latencyMs != null)) _sort(g);
      }
      final notes = (j['safety'] as Map?) ?? const {};
      for (final e in notes.entries) {
        final n = SafetyNote.fromJson(e.value);
        if (n != null) safety['${e.key}'] = n;
      }
      final link = j['selected'] as String?;
      final inGroup = j['selectedGroup'] as String?;
      // The same link can be in two groups: the one that was picked is the one that comes back.
      selected = [
        for (final g in _everyGroup)
          if (g.id == inGroup) ...g.configs,
      ].where((c) => c.link == link).firstOrNull ??
          all.where((c) => c.link == link).firstOrNull;
      // A WARP server whose link changed (one server per way of connecting now, with the way in its name):
      // the way in use is the chosen one.
      if (selected == null && inGroup == warpGroup.id) selected = warp.config;
      // A Firefox VPN server's link holds its pass, which was renewed since: the place in use is the chosen one.
      if (selected == null && inGroup == mozillaGroup.id) selected = mozilla.config;
      // A VPN Gate server saved with the speed in its name (earlier versions): the same one without it.
      if (selected == null && link != null && link.contains(vpnGateMark.replaceAll(' ', '%20'))) {
        final clean = withoutVpnGateSpeed(link);
        selected = vpnGateGroup.configs.where((c) => c.link == clean).firstOrNull;
      }
    } catch (_) {
      // missing or corrupt store: start fresh
    }
  }

  /// Reads the saved settings and servers, as the start of the app does.
  @visibleForTesting
  Future<void> loadStoredForTest() async {
    await _loadSettings();
    await _loadServers();
  }

  @visibleForTesting
  bool get storeLockedForTest => _storeLocked;

  /// Reads the saved statistics of data used, as the start of the app does.
  @visibleForTesting
  Future<void> loadUsageForTest() => _loadUsage();

  CoreApi? get api => apiPort == null || apiSecret == null
      ? null
      : CoreApi(apiPort!, apiSecret!);

  // ---------------------------------------------------------------- usage

  /// Data used per day ("2026-10-25" -> [down, up, seconds connected]) and per server name
  /// ([down, up, seconds connected, last used in ms since epoch, bytes from before the split]).
  final dayUsage = <String, List<int>>{};
  final serverUsage = <String, List<int>>{};

  /// What went through the free public servers since the start, [down, up]. It is kept apart from the
  /// per-server numbers, which are pruned and renamed with the list.
  final publicUsage = <int>[0, 0];

  /// The same for WARP, [down, up].
  final warpUsage = <int>[0, 0];

  /// The same for the Firefox VPN, [down, up].
  final mozillaUsage = <int>[0, 0];

  /// Whether the server that carried the traffic is from the public list: the one the user picked, or
  /// (in automatic mode) a server whose name is in that list and in no other.
  bool _isPublic(String name) {
    final pick = selected;
    if (pick != null) return collector.configs.any((c) => identical(c, pick));
    return collector.configs.any((c) => c.name == name) &&
        !manual.configs.any((c) => c.name == name) &&
        !subscriptions.any((g) => g.configs.any((c) => c.name == name));
  }

  /// Whether the server that carried the traffic is the WARP one (see [_isPublic]).
  bool _isWarp(String name) {
    final pick = selected;
    if (pick != null) return warpGroup.configs.any((c) => identical(c, pick));
    return warpGroup.configs.any((c) => c.name == name) &&
        !manual.configs.any((c) => c.name == name) &&
        !collector.configs.any((c) => c.name == name) &&
        !subscriptions.any((g) => g.configs.any((c) => c.name == name));
  }

  /// Whether the server that carried the traffic is a Firefox VPN one (see [_isPublic]).
  bool _isMozilla(String name) {
    final pick = selected;
    if (pick != null) return mozillaGroup.configs.any((c) => identical(c, pick));
    return mozillaGroup.configs.any((c) => c.name == name) &&
        !manual.configs.any((c) => c.name == name) &&
        !collector.configs.any((c) => c.name == name) &&
        !subscriptions.any((g) => g.configs.any((c) => c.name == name));
  }

  /// What a server used in total.
  static int serverTotal(List<int> l) => l[0] + l[1] + (l.length > 4 ? l[4] : 0);

  /// The fastest speed seen since the app started (bytes per second).
  int peakDown = 0, peakUp = 0;
  DateTime? _lastTick;

  /// The last two minutes of speed, one sample a second (bytes per second).
  final downHistory = <int>[];
  final upHistory = <int>[];
  var _lastDown = 0, _lastUp = 0;
  Timer? _usageTimer;
  static const _usageFile = 'usage.json';

  static String _dayKey(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// On the phone the VPN service counts the usage by itself while the app's screen is closed (and
  /// the app adds that when it opens), so the first sample after the app starts listening only sets
  /// the starting point: the totals it carries were counted already.
  var _baselined = false;
  var _usageDirty = false;

  /// The most servers whose usage is kept; the ones used longest ago go first.
  static const _maxServers = 300;

  @visibleForTesting
  void onTrafficForTest(Traffic t) => _onTraffic(t);

  void _onTraffic(Traffic t) {
    traffic.value = t;
    var dd = t.downTotal - _lastDown, du = t.upTotal - _lastUp;
    if (dd < 0 || du < 0) {
      dd = t.downTotal;
      du = t.upTotal;
    }
    if (!_baselined && Platform.isAndroid) {
      dd = 0;
      du = 0;
    }
    _baselined = true;
    _lastDown = t.downTotal;
    _lastUp = t.upTotal;
    downHistory.add(t.down);
    upHistory.add(t.up);
    if (t.down > peakDown) peakDown = t.down;
    if (t.up > peakUp) peakUp = t.up;
    if (downHistory.length > 120) {
      downHistory.removeAt(0);
      upHistory.removeAt(0);
    }
    // Time connected: the gap since the last sample (a long gap means the link was off).
    final now = DateTime.now();
    // (The proxy that is kept up with no connection counts its bytes, not time connected.)
    final gap = !connected ? 0 : (_lastTick == null ? 1 : now.difference(_lastTick!).inSeconds.clamp(0, 3));
    _lastTick = now;
    final today = _dayKey(now);
    // Midnight went by: the cap is a new day's.
    if (_capDay != null && _capDay != today && connected && dailyCapMb > 0) _armCap();
    final day = dayUsage.putIfAbsent(today, () => [0, 0, 0]);
    day[0] += dd;
    day[1] += du;
    day[2] += gap;
    if (dailyCapMb > 0 && !_capHit && day[0] + day[1] >= dailyCapMb * 1024 * 1024) {
      _capHit = true;
      _limitReached('reasonCap');
    }
    final name = selected?.name ?? _activeName ?? 'Automatic';
    final s = serverUsage.putIfAbsent(name, () => [0, 0, 0, 0]);
    s[0] += dd;
    s[1] += du;
    s[2] += gap;
    s[3] = now.millisecondsSinceEpoch;
    if (dd > 0 || du > 0) {
      if (_isPublic(name)) {
        publicUsage[0] += dd;
        publicUsage[1] += du;
      } else if (_isWarp(name)) {
        warpUsage[0] += dd;
        warpUsage[1] += du;
      } else if (_isMozilla(name)) {
        mozillaUsage[0] += dd;
        mozillaUsage[1] += du;
      }
    }
    if (serverUsage.length > _maxServers) _pruneServers();
    _usageDirty = true;
    _usageTimer ??= Timer(const Duration(seconds: 30), _writeUsage);
  }

  void _pruneServers() {
    final byLastUse = serverUsage.entries.toList()
      ..sort((a, b) => a.value[3].compareTo(b.value[3]));
    for (final e in byLastUse.take(serverUsage.length - _maxServers)) {
      serverUsage.remove(e.key);
    }
  }

  Future<void> _writeUsage() {
    _usageTimer?.cancel();
    _usageTimer = null;
    _usageDirty = false;
    return VpnChannel.writeFile(
            _usageFile,
            jsonEncode({
              'days': dayUsage,
              'servers': serverUsage,
              'public': publicUsage,
              'warp': warpUsage,
              'mozilla': mozillaUsage,
              'peak': [peakDown, peakUp],
            }))
        .catchError((_) {});
  }

  /// Saves the usage now (the app is being left or closed), not at the next half minute.
  Future<void> flushUsage() => _usageDirty ? _writeUsage() : Future.value();

  /// What the phone's VPN service counted while the app was closed and handed over, until it is saved with the
  /// statistics: the service forgets it at the hand-over, so a failure or a kill in between would lose those days.
  static const _takenUsageFile = 'usage_pending_taken.json';

  /// Adds what the phone's VPN service counted while the app's screen was closed. Returns false when [raw] cannot be
  /// read as that (nothing is added then).
  bool _addPending(String raw) {
    final Map<String, dynamic> j;
    try {
      j = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return false;
    }
    List<int> numbers(Object? v, int length) => [
          for (var i = 0; i < length; i++) (v is List && i < v.length && v[i] is num) ? (v[i] as num).toInt() : 0,
        ];
    (j['days'] as Map?)?.forEach((k, v) {
      final add = numbers(v, 3);
      final day = dayUsage.putIfAbsent('$k', () => [0, 0, 0]);
      for (var i = 0; i < 3; i++) {
        day[i] += add[i];
      }
    });
    (j['servers'] as Map?)?.forEach((k, v) {
      final add = numbers(v, 4);
      final s = serverUsage.putIfAbsent('$k', () => [0, 0, 0, 0]);
      for (var i = 0; i < 3; i++) {
        s[i] += add[i];
      }
      if (add[3] > s[3]) s[3] = add[3];
      if (_isPublic('$k')) {
        publicUsage[0] += add[0];
        publicUsage[1] += add[1];
      } else if (_isWarp('$k')) {
        warpUsage[0] += add[0];
        warpUsage[1] += add[1];
      } else if (_isMozilla('$k')) {
        mozillaUsage[0] += add[0];
        mozillaUsage[1] += add[1];
      }
    });
    _usageDirty = true;
    return true;
  }

  Future<void> _mergePendingUsage() async {
    if (!Platform.isAndroid) return;
    try {
      // What an earlier start took and did not finish saving comes first.
      final left = await VpnChannel.readFile(_takenUsageFile);
      if (left != null) {
        if (_addPending(left)) await _writeUsage();
        await VpnChannel.deleteFile(_takenUsageFile);
      }
      final raw = await VpnChannel.takeUsage();
      if (raw == null) return;
      await VpnChannel.writeFile(_takenUsageFile, raw);
      if (_addPending(raw)) await _writeUsage();
      await VpnChannel.deleteFile(_takenUsageFile);
    } catch (_) {
      // nothing to add (what was taken stays in its file for the next start)
    }
  }

  Future<void> _loadUsage() async {
    final read = await _readJson(_usageFile);
    if (read.broken) {
      // Neither the file nor its copy can be read: it is set aside (kept as usage.json.broken), not written over
      // by the next save as if it were new.
      try {
        await VpnChannel.moveAside(_usageFile);
      } catch (_) {}
    }
    final j = read.data;
    if (j != null) {
      try {
        final peak = j['peak'];
        if (peak is List && peak.length == 2) {
          peakDown = (peak[0] as num).toInt();
          peakUp = (peak[1] as num).toInt();
        }
      } catch (_) {
        // no peak yet
      }
      _readUsage(j);
    }
    await _mergePendingUsage();
  }

  /// Reads the saved statistics, each entry on its own: one that is damaged is left out and the others stay (they
  /// used to be dropped with it, and the next save wrote what was left over the file).
  void _readUsage(Map<String, dynamic> j) {
    void pair(Object? v, List<int> into) {
      try {
        if (v is List && v.length == 2) {
          into[0] = (v[0] as num).toInt();
          into[1] = (v[1] as num).toInt();
        }
      } catch (_) {}
    }

    pair(j['public'], publicUsage);
    pair(j['warp'], warpUsage);
    pair(j['mozilla'], mozillaUsage);
    final days = j['days'];
    if (days is Map) {
      days.forEach((k, v) {
        try {
          final l = (v as List).map((e) => (e as num).toInt()).toList();
          if (l.length >= 2) dayUsage['$k'] = [l[0], l[1], l.length > 2 ? l[2] : 0];
        } catch (_) {}
      });
    }
    final servers = j['servers'];
    if (servers is Map) {
      servers.forEach((k, v) {
        try {
          if (v is num) {
            // Saved by an older version: only the total is known.
            serverUsage['$k'] = [0, 0, 0, 0, v.toInt()];
          } else if (v is List) {
            final l = v.map((e) => (e as num).toInt()).toList();
            while (l.length < 4) {
              l.add(0);
            }
            serverUsage['$k'] = l;
          }
        } catch (_) {}
      });
    }
    // Keep about a year and a half; older days only make the file longer.
    final old = _dayKey(DateTime.now().subtract(const Duration(days: 550)));
    dayUsage.removeWhere((k, _) => k.compareTo(old) < 0);
  }

  void resetUsage() {
    dayUsage.clear();
    serverUsage.clear();
    publicUsage[0] = publicUsage[1] = 0;
    warpUsage[0] = warpUsage[1] = 0;
    mozillaUsage[0] = mozillaUsage[1] = 0;
    peakDown = peakUp = 0;
    _writeUsage();
    notifyListeners();
  }

  void _listenTraffic() =>
      _trafficSub ??= VpnChannel.traffic.listen(_onTraffic);

  Timer? _saveTimer;

  /// Saves the servers a moment from now: a test that finishes a result every few milliseconds, or a
  /// run of edits, writes the file once, not once each.
  void _save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), _writeServers);
  }

  /// Writes at once what [_save] was about to write (the app is being left or closed).
  Future<void> flushStore() async {
    if (_logTimer != null) await _writeLogs();
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      await _writeServers();
    }
  }

  Future<void> _writeServers() {
    List<String> links(ServerGroup g, [int? limit]) =>
        g.configs.take(limit ?? g.configs.length).map((c) => c.link).toList();
    // Ping results, so they survive closing the app. Under a short key of the link, not the link: the
    // links are in the file already, and each of them twice made it twice as big (and as slow to write).
    Map<String, int> pings(ServerGroup g) => {
          for (final c in g.configs)
            if (c.latencyMs != null) pingKey(c.link): c.latencyMs!,
        };
    // The safety notes of the servers that are still in a list.
    Map<String, dynamic> notes(ServerGroup g) => {
          for (final c in g.configs)
            if (safetyOf(c) != null) pingKey(c.link): safetyOf(c)!.toJson(),
        };
    final data = jsonEncode({
      'domestic': [
        for (final c in _everyConfig)
          if (c.domesticOnly && c.isAlive) pingKey(c.link),
      ],
      'collector': links(collector),
      'manual': links(manual),
      'clean': links(cleanGroup),
      'vpngate': links(vpnGateGroup),
      'safety': {
        ...notes(collector),
        ...notes(manual),
        ...notes(cleanGroup),
        ...notes(vpnGateGroup),
        for (final g in subscriptions) ...notes(g),
      },
      'pings': {
        ...pings(collector),
        ...pings(manual),
        ...pings(cleanGroup),
        ...pings(vpnGateGroup),
        for (final g in subscriptions) ...pings(g),
      },
      'subs': [
        for (final g in subscriptions)
          {
            'id': g.id,
            'name': g.name,
            'url': g.url,
            'auto': g.autoName,
            if (g.userAgent != null) 'userAgent': g.userAgent,
            if (g.headers.isNotEmpty) 'headers': g.headers,
            'info': g.info?.toJson(),
            'updatedAt': g.updatedAt,
            'providerInterval': g.providerInterval,
            'customInterval': g.customInterval,
            // the hours the background job waits between two downloads of this one
            'interval': g.intervalHours ?? subInterval,
            'routing': g.routing?.toJson(),
            'routingByProvider': g.routingByProvider,
            'routingOn': g.routingOn,
            'supportUrl': g.supportUrl,
            'webPage': g.webPage,
            'announce': g.announce,
            'links': links(g),
          },
      ],
      'selected': selected?.link,
      'selectedGroup': _everyGroup
          .where((g) => g.configs.any((c) => identical(c, selected)))
          .firstOrNull
          ?.id,
    });
    final locked = _storeLocked;
    _storeLocked = false;
    return _store(_storeFile, data, locked: locked).catchError((_) {});
  }

  // ---------------------------------------------------------------- helpers

  /// Reachable first, fastest first; untested and dead ones at the end.
  static int _rank(ProxyConfig c) {
    final v = c.latencyMs;
    if (v == null) return 1 << 40;
    return v < 0 ? 1 << 41 : v;
  }

  void _sort(ServerGroup g) =>
      g.configs.sort((a, b) => _rank(a).compareTo(_rank(b)));

  void _merge(ServerGroup g, List<ProxyConfig> items) {
    final keys = g.configs.map((c) => c.key).toSet();
    g.configs.addAll(items.where((c) => keys.add(c.key)));
    _sort(g);
  }

  /// Runs [body] as a job: "busy" stays on until it ends, whatever happens in it.
  Future<void> _job(Message? status, Future<void> Function() body) async {
    _jobs++;
    message = status;
    notifyListeners();
    try {
      await body();
    } finally {
      _jobs--;
      _save();
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------- testing

  /// Tests every config of [g] again, with TCP connects or with real delay.
  /// With [removeDead] the configs that did not answer are deleted afterwards.
  Future<void> ping(ServerGroup g,
      {required bool real, bool removeDead = false}) async {
    if (real && !_real) return;
    final key = 'ping-${g.id}';
    final gen = _begin(key);
    final list = g.configs.toList();
    // The old pings of this list go as the test starts, so the numbers on screen are all new.
    for (final c in list) {
      c.latencyMs = null;
    }
    final done = <ProxyConfig>{};
    _pingRuns[g.id] = (list: list, done: done);
    final test = tests[g.id] = GroupTest(list.length);
    working.add(g.id);
    final clock = Stopwatch()..start();
    var lastTick = 0;
    final gone = <ProxyConfig>{};
    // Dead configs leave and the rest is re-sorted while the test still runs.
    void refresh() {
      if (gone.isNotEmpty) {
        g.configs.removeWhere(gone.contains);
        if (selected != null && gone.contains(selected)) selected = null;
      }
      _sort(g);
      notifyListeners();
    }

    notifyListeners();
    try {
      await _job(null, () async {
        await testReal(
          real: real,
          udpDelay: _real,
          tcpFirst: g.kind == GroupKind.collector,
          chainFor: _chainForTest,
          list,
          isCancelled: () => _stale(key, gen),
          onResult: (c) {
            done.add(c);
            test.done++;
            if (c.isAlive) {
              test.alive++;
            } else if (removeDead && c.latencyMs != null) {
              gone.add(c);
            }
            if (clock.elapsedMilliseconds - lastTick > 300) {
              lastTick = clock.elapsedMilliseconds;
              refresh();
            }
          },
        );
        if (_stale(key, gen)) return;
        if (removeDead) {
          log('Removed ${gone.length} configs that did not answer from ${_title(g)}');
        }
        refresh();
        log('Tested ${list.length} servers in ${_title(g)}: ${test.alive} answered');
      });
    } finally {
      test.running = false;
      if (!_stale(key, gen) || identical(tests[g.id], test)) {
        test.done = test.total;
      }
      // (A newer test of the same list goes on.)
      if (tests[g.id] == null || identical(tests[g.id], test)) working.remove(g.id);
      notifyListeners();
    }
  }

  String _title(ServerGroup g) => switch (g.kind) {
        GroupKind.collector => 'Public servers',
        GroupKind.manual => 'Manual configs',
        GroupKind.warp => 'WARP',
        GroupKind.mozilla => 'Firefox VPN',
        GroupKind.cleanIp => 'Clean IPs',
        GroupKind.vpnGate => 'VPN Gate',
        GroupKind.subscription => g.name,
      };

  /// Tests one config from its menu.
  Future<void> testOne(ProxyConfig c, {required bool real}) async {
    // While connected a real delay can only be taken of the server in use, through the connection itself.
    final live = connected && identical(c, selected);
    if (testing.contains(c) || (real && !_real && !live)) return;
    testing.add(c);
    notifyListeners();
    try {
      // A server that runs over UDP (WireGuard, Hysteria, TUIC) has no TCP port to connect to: a TCP ping of it
      // always timed out. It is asked the only way it can be, through the core, when that is possible now.
      final overUdp = !c.isOpenVpn && udpProtocols.contains(c.protocol);
      final int ms;
      var how = real || (overUdp && _real) ? 'Real delay' : 'TCP ping';
      if ((overUdp || real) && !_real) {
        // While the connection is up no test core can be run, and a TCP connect to a UDP port only times out.
        // The server in use is measured through the connection itself; another one cannot be measured now.
        how = 'Delay through the connection';
        ms = connected && identical(c, selected)
            ? await tunnelDelay(
                socksPort: _xrayPort,
                socksAuth: _xrayAuth,
                proxyPort: net.tun ? null : net.proxyPort,
                url: c.domesticOnly ? domesticDelayUrl : null)
            : -2;
      } else {
        ms = real || (overUdp && _real) ? await realDelayOrDomestic(c, chainFor: _chainForTest) : await tcpLatency(c);
      }
      if (ms != -2) c.latencyMs = ms;
      final result = ms == -2
          ? 'skipped, the connection is changing'
          : ms < 0
              ? 'timeout'
              : '$ms ms${c.domesticOnly ? ', domestic sites only' : ''}';
      log('$how of ${c.name} (${c.label}): $result', level: ms == -1 ? LogLevel.warn : LogLevel.info, tag: LogTag.test);
      // A WireGuard server that fails here and works elsewhere: one more try with the core's own words
      // written to the log of the app, so that the reason can be read (and sent to the developers).
      if (ms == -1 && c.protocol == 'wireguard' && _real) {
        for (final url in [null, domesticDelayUrl]) {
          final report = await probeLog(c, url: url);
          if (report == null) break;
          log('What the core said in a test of ${c.name} with ${url ?? delayTestUrl}:',
              level: LogLevel.warn, tag: LogTag.core);
          for (final line in report.split('\n')) {
            log('  $line', level: LogLevel.debug, tag: LogTag.core);
          }
        }
      }
    } finally {
      testing.remove(c);
      _save();
      notifyListeners();
    }
  }

  bool get canTestReal => _real;

  /// Whether [c] can be tested from its menu now. While connected no test core can be run: the server in use is
  /// measured through the connection, a TCP ping still works for a server with a TCP port, and anything else
  /// (a real delay of another server, any test of another server that runs over UDP) has to wait.
  bool canTestNow(ProxyConfig c, {required bool real}) {
    if (_real || (connected && identical(c, selected))) return true;
    return !real && (c.isOpenVpn || !udpProtocols.contains(c.protocol));
  }

  /// In automatic mode: the answering server with the lowest ping, which is the one
  /// the automatic group starts with.
  ProxyConfig? get autoPick {
    ProxyConfig? best;
    for (final c in all) {
      if (!c.canSingBox || !c.isAlive || c.domesticOnly) continue;
      if (best == null || c.latencyMs! < best.latencyMs!) best = c;
    }
    return best;
  }

  // ---------------------------------------------------------------- collector

  /// Downloads a fresh public list. Nothing is tested: the user pings when they want.
  Future<void> refreshCollector() async {
    const key = 'collector';
    final gen = _begin(key);
    working.add(collector.id);
    refreshing.add(collector.id);
    final cancel = _cancels[key] = Completer<void>();
    await _job((t) => t.fetchingList, () async {
      try {
        final result = await Future.any(<Future<FetchResult?>>[
          fetchCollectorLists(),
          cancel.future.then((_) => null),
        ]);
        if (result == null || _stale(key, gen)) return;
        final parsed =
            await parseLinksInBackground(result.links, secure: !collectorAllowInsecure);
        if (_stale(key, gen)) return;
        final fresh = parsed.toList();
        collector.configs
          ..clear()
          ..addAll(fresh);
        collectorSource = result.source;
        collector.updatedAt = DateTime.now().millisecondsSinceEpoch;
        _saveSettings();
        _keepSelected();
        message = (t) => t.listLoaded(fresh.length);
      } on AllSourcesFailed {
        message = (t) => t.allSourcesFailed;
      } catch (e) {
        message = (t) => t.fetchFailed(e);
      }
    });
    // Also when it was given up (a disconnect ends the downloads); only a newer download of the list keeps the marks.
    if (identical(_cancels[key], cancel)) {
      _cancels.remove(key);
      working.remove(collector.id);
      refreshing.remove(collector.id);
    }
    tests.remove(collector.id);
    notifyListeners();
  }

  /// Whether servers of the public list may skip the check of their TLS certificate. Off by
  /// default; changing it parses the saved list again (the pings stay).
  Future<void> setCollectorInsecure(bool allow) async {
    if (collectorAllowInsecure == allow) return;
    collectorAllowInsecure = allow;
    final pings = {for (final c in collector.configs) c.link: c};
    final chosen = selected?.link;
    final wasSelected = collector.configs.any((c) => identical(c, selected));
    final again = await parseLinksInBackground(
        [for (final c in collector.configs) c.link],
        shuffle: false, secure: !allow);
    for (final c in again) {
      _keepDelay(c, pings[c.link]);
    }
    collector.configs
      ..clear()
      ..addAll(again);
    if (wasSelected) selected = again.where((c) => c.link == chosen).firstOrNull;
    _saveSettings();
    _save();
    notifyListeners();
    if (connected && wasSelected) await _reconnect();
    _syncStandby();
  }

  /// How many servers of the public list ask for their certificate not to be checked.
  int get collectorInsecureCount =>
      collector.configs.where((c) => asksInsecure(c.link)).length;

  // ---------------------------------------------------------------- subscriptions

  Future<void> refreshSubscription(ServerGroup g, {bool naming = false}) async {
    if (g.url == null) return;
    _lastAttempt[g.id] = DateTime.now().millisecondsSinceEpoch;
    final key = 'sub-${g.id}';
    final gen = _begin(key);
    working.add(g.id);
    refreshing.add(g.id);
    final cancel = _cancels[key] = Completer<void>();
    await _job((t) => t.fetchingList, () async {
      try {
        final fetched = await Future.any(<Future<Fetched?>>[
          fetchSubscription(g.url!,
              allowInsecure: allowInsecure,
              lookupName: naming,
              userAgent: g.userAgent,
              headers: g.headers),
          cancel.future.then((_) => null),
        ]);
        if (fetched == null || _stale(key, gen)) return;
        final n = await _applyFetched(
            g, fetched, DateTime.now().millisecondsSinceEpoch, naming: naming);
        message =
            n == 0 ? (t) => t.noValidConfig : (t) => t.subscriptionUpdated(n);
      } catch (e) {
        message = (t) => t.fetchFailed(e);
        // The certificate did not check out: say where the switch for such servers is.
        if (e is HandshakeException && !allowInsecure) _notice('subCertError', {'name': g.name});
      }
    });
    if (identical(_cancels[key], cancel)) {
      _cancels.remove(key);
      working.remove(g.id);
      refreshing.remove(g.id);
    }
    notifyListeners();
  }

  /// Stops the download of a group's list; whatever it brings back is dropped.
  void cancelRefresh(ServerGroup g) {
    final key = g.kind == GroupKind.collector ? 'collector' : 'sub-${g.id}';
    _begin(key);
    final cancel = _cancels.remove(key);
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    working.remove(g.id);
    refreshing.remove(g.id);
    message = null;
    notifyListeners();
  }

  Future<void> editSubscription(ServerGroup g, String name, String url,
      {String? userAgent, Map<String, String> headers = const {}}) async {
    final ua = cleanUserAgent(userAgent);
    final changed = g.url != url || g.userAgent != ua || !_sameHeaders(g.headers, headers);
    if (name != g.name) g.autoName = false;
    g.name = name;
    g.url = url;
    g.userAgent = ua;
    g.headers = Map.unmodifiable(headers);
    _save();
    notifyListeners();
    if (changed) await refreshSubscription(g);
  }

  static bool _sameHeaders(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

  /// What went with a removed subscription, for [restoreSubscription] (the Undo button).
  final _removedWith = <ServerGroup, ({ChainRule? chain, Map<String, String>? freeSocks, ProxyConfig? selected})>{};

  void removeSubscription(ServerGroup g) {
    _removedWith
      ..clear() // only the last one can be put back
      ..[g] = (
        chain: chains.groups[g.id],
        freeSocks: _freeSocksKeep[g.id],
        selected: g.configs.any((c) => identical(c, selected)) ? selected : null,
      );
    // A download that is still going must not bring the list back, and the copy the background job
    // left for it goes too.
    cancelRefresh(g);
    _lastAttempt.remove(g.id);
    for (final name in ['subcache/${g.id}.json', 'subcache/${g.id}.json.bak']) {
      VpnChannel.deleteFile(name).catchError((_) {});
    }
    subscriptions.remove(g);
    if (_freeSocksKeep.remove(g.id) != null) _saveFreeSocksKeep();
    if (chains.groups.containsKey(g.id)) {
      chains.groups.remove(g.id);
      _saveSettings();
    }
    if (selected != null && !all.contains(selected)) selected = null;
    _save();
    notifyListeners();
  }

  // ---------------------------------------------------------------- configs

  /// Replaces [old] by the config in [newLink]. Returns false if the link is not valid.
  Future<bool> editConfig(
      ServerGroup g, ProxyConfig old, String newLink) async {
    final updated = parseLink(newLink.trim());
    if (updated == null) return false;
    final i = g.configs.indexOf(old);
    if (i < 0) return false;
    // The way of WARP the server stands for (known before it is replaced).
    final wayId = identical(g, warpGroup) ? warp.methodOf(old) : null;
    // A server that is already in the list is not added a second time (two rows with the same
    // link would also share one key in the list).
    final same = g.configs.where((c) => !identical(c, old) && c.key == updated.key).firstOrNull;
    if (same != null) {
      g.configs.removeAt(i);
      if (identical(selected, old)) selected = same;
    } else {
      g.configs[i] = updated;
      if (identical(selected, old)) selected = updated;
      // The chain set for this server stays with it under its new link.
      if (chains.configs.containsKey(old.link)) {
        chains.moveConfig(old.link, updated.link);
        _saveSettings();
      }
    }
    _save();
    notifyListeners();
    // The servers of WARP are made again from the account at each change, so a name written by hand in the TLS hello of a
    // MASQUE one is kept by WARP itself, for that way only (else the next rebuild would put the default back).
    if (wayId != null && updated.protocol == 'masque') {
      final sni = Uri.tryParse(updated.link)?.queryParameters['sni'];
      if (sni != null) unawaited(warp.setMasqueSni(wayId, sni));
    }
    return true;
  }

  /// Puts [config] alone in the WARP group (null empties it); see [setWarpServers].
  void setWarpServer(ProxyConfig? config, {bool choose = false}) =>
      setWarpServers(config == null ? const [] : [config], active: config, choose: choose);

  /// Puts [configs] in the WARP group, one server per way of connecting (empty empties it). [active] is the way
  /// in use: it becomes the chosen server when a WARP server was the chosen one, or with [choose]. The delay
  /// measured of a server stays with the new one of the same name, so a rebuild does not wipe the pings.
  void setWarpServers(List<ProxyConfig> configs, {ProxyConfig? active, bool choose = false}) {
    final old = warpGroup.configs.toList();
    final wasChosen = old.any((c) => identical(selected, c));
    final delays = {for (final c in old) c.name: c};
    warpGroup.configs
      ..clear()
      ..addAll(configs);
    for (final c in configs) {
      _keepDelay(c, delays[c.name]);
    }
    if (configs.isEmpty) {
      if (wasChosen) selected = null;
    } else if (choose || wasChosen) {
      selected = active ?? configs.first;
    }
    _save();
    notifyListeners();
  }

  /// Puts the WARP server in its group at the start of the app; see [restoreWarpServers].
  void restoreWarpServer(ProxyConfig config) => restoreWarpServers([config]);

  /// Puts the WARP servers in their group at the start of the app. A copy that an earlier version kept
  /// among the configs added by hand is taken out of there (and the choice moves to the new one).
  void restoreWarpServers(List<ProxyConfig> configs) {
    if (configs.isEmpty) return;
    var changed = false;
    if (warpGroup.configs.isEmpty) warpGroup.configs.addAll(configs);
    for (final old in manual.configs.where((c) => configs.any((n) => n.link == c.link)).toList()) {
      if (identical(selected, old)) {
        selected = warpGroup.configs.where((c) => c.link == old.link).firstOrNull ?? warpGroup.configs.first;
      }
      manual.configs.remove(old);
      changed = true;
    }
    if (changed) _save();
  }

  /// Puts [configs] in the Firefox VPN group (empty empties it). [active] is the server in use: it becomes the
  /// chosen one when a Firefox VPN server was the chosen one, or with [choose]. The delay measured of a server
  /// stays with the new one of the same name, so a renewed pass does not wipe the pings.
  void setMozillaServers(List<ProxyConfig> configs, {ProxyConfig? active, bool choose = false}) {
    final old = mozillaGroup.configs.toList();
    final wasChosen = old.any((c) => identical(selected, c));
    final delays = {for (final c in old) c.name: c};
    mozillaGroup.configs
      ..clear()
      ..addAll(configs);
    for (final c in configs) {
      _keepDelay(c, delays[c.name]);
    }
    if (configs.isEmpty) {
      if (wasChosen) selected = null;
    } else if (choose || wasChosen) {
      selected = active ?? configs.first;
    }
    _save();
    notifyListeners();
  }

  /// Puts the Firefox VPN servers in their group at the start of the app.
  void restoreMozillaServers(List<ProxyConfig> configs) {
    if (configs.isEmpty || mozillaGroup.configs.isNotEmpty) return;
    mozillaGroup.configs.addAll(configs);
  }

  /// True while the VPN Gate list is being downloaded.
  final vpnGateBusy = ValueNotifier<bool>(false);

  /// Downloads the VPN Gate list (OpenVPN servers) into its group, in place of an earlier copy of it (the server that is
  /// chosen stays). Returns how many were added.
  Future<int> addVpnGate() async {
    vpnGateBusy.value = true;
    working.add(vpnGateGroup.id);
    notifyListeners();
    try {
      final parsed = parseLinks(await fetchVpnGate()).where((c) => c.isOpenVpn).map(withVpnGateLogin).toList();
      if (parsed.isEmpty) return 0;
      vpnGateUpdated = DateTime.now().millisecondsSinceEpoch;
      showVpnGate = true; // what was just fetched is shown
      _saveSettings();
      vpnGateGroup.configs.removeWhere((c) => !identical(c, selected));
      _merge(vpnGateGroup, parsed);
      _save();
      notifyListeners();
      return parsed.length;
    } finally {
      vpnGateBusy.value = false;
      working.remove(vpnGateGroup.id);
      notifyListeners();
    }
  }

  /// Puts the configs of [links] in the clean-IP group, in place of an earlier scan's (the server that is
  /// chosen stays). Returns how many were added.
  int addCleanIps(List<String> links) {
    final parsed = parseLinks(links);
    if (parsed.isEmpty) return 0;
    cleanGroup.configs.removeWhere((c) => !identical(c, selected));
    _merge(cleanGroup, parsed);
    _save();
    notifyListeners();
    return parsed.length;
  }

  /// Removes the configs of the clean-IP group.
  List<RemovedConfig> clearCleanIps() {
    if (tests[cleanGroup.id]?.running ?? false) cancelPing(cleanGroup);
    final removed = removeConfigs([for (final c in cleanGroup.configs.toList()) (group: cleanGroup, config: c)]);
    log('Removed ${removed.length} clean-IP configs');
    return removed;
  }

  /// Removes every config that was added by hand.
  /// What was removed is returned, for [restoreConfigs] (the Undo button).
  List<RemovedConfig> clearManual() {
    if (tests[manual.id]?.running ?? false) cancelPing(manual);
    final removed = removeConfigs([for (final c in manual.configs.toList()) (group: manual, config: c)]);
    log('Removed all ${removed.length} configs added manually');
    return removed;
  }

  void removeConfig(ServerGroup g, ProxyConfig c) {
    g.configs.remove(c);
    if (selected == c) selected = null;
    _save();
    notifyListeners();
  }

  /// Takes [items] out of their groups and says where each was, for [restoreConfigs].
  List<RemovedConfig> removeConfigs(Iterable<({ServerGroup group, ProxyConfig config})> items) {
    final out = <RemovedConfig>[];
    for (final it in items) {
      final at = it.group.configs.indexOf(it.config);
      if (at < 0) continue;
      it.group.configs.removeAt(at);
      final wasSelected = identical(selected, it.config);
      if (wasSelected) selected = null;
      out.add((group: it.group, config: it.config, index: at, wasSelected: wasSelected));
    }
    if (out.isNotEmpty) {
      _save();
      notifyListeners();
    }
    return out;
  }

  /// Puts back what [removeConfigs] took out, each where it was.
  void restoreConfigs(List<RemovedConfig> removed) {
    for (final r in removed.reversed) {
      final list = r.group.configs;
      if (list.contains(r.config)) continue;
      list.insert(r.index.clamp(0, list.length), r.config);
      if (r.wasSelected && selected == null) selected = r.config;
    }
    _save();
    notifyListeners();
  }

  /// Puts back a subscription removed with [removeSubscription], at [index] among them. (What the
  /// background job had kept of it is gone: the next update brings it back.)
  void restoreSubscription(ServerGroup g, int index) {
    if (subscriptions.contains(g)) return;
    subscriptions.insert(index.clamp(0, subscriptions.length), g);
    final had = _removedWith.remove(g);
    if (had != null) {
      if (had.chain != null) {
        chains.groups[g.id] = had.chain!;
        _saveSettings();
      }
      if (had.freeSocks != null) {
        _freeSocksKeep[g.id] = had.freeSocks!;
        _saveFreeSocksKeep();
      }
      if (had.selected != null && selected == null && canSelect && !connected) selected = had.selected;
    }
    _save();
    notifyListeners();
  }

  /// What the last [importText] has to tell the user (the screen shows it): why an AmneziaWG server was refused, or how far
  /// the series of Amnezia's QR codes has come. Null when there is nothing to say.
  Message? importNote;

  /// Adds pasted or scanned text: a subscription URL, or one or more share links.
  /// Works while other downloads or tests are running.
  /// Returns a subscription that was just added and whose provider gave it no name,
  /// so the screen can ask the user for one.
  Future<ServerGroup?> importText(String text) async {
    var input = text.trim();
    importNote = null;
    if (input.isEmpty) return null;
    // A part of the series of QR codes Amnezia's app shows: it waits for the others; the last one makes the whole link.
    final part = amneziaQrParts.feed(input);
    if (part != null) {
      final link = part.link;
      if (link == null) {
        importNote = (t) => trFor(t.languageCode, 'awgQrPart', {'have': part.have, 'total': part.total});
        message = importNote;
        return null;
      }
      input = link;
    }
    // Links other clients hand out (clash://install-config?url=..., hiddify://import/..., sub://...)
    // hold the real address and sometimes a name.
    final deep = subscriptionDeepLink(input.split(RegExp(r'\s')).first);
    if (deep != null) input = deep.url;
    final typed = input.split(RegExp(r'\s')).first;
    // An http(s) address is a subscription, unless it is an HTTP proxy (a port, no path, and a login or an IP
    // address: see isHttpProxyLink), which is added as a server below.
    if ((typed.startsWith('http://') || typed.startsWith('https://')) && !isHttpProxyLink(typed)) {
      // A #name at the end of the address is the name the user wants for the subscription (and
      // is not part of the address that is downloaded).
      final hash = typed.indexOf('#');
      final first = hash < 0 ? typed : typed.substring(0, hash);
      String? fragment;
      if (hash >= 0 && hash + 1 < typed.length) {
        try {
          fragment = Uri.decodeComponent(typed.substring(hash + 1)).trim();
        } catch (_) {
          fragment = typed.substring(hash + 1).trim();
        }
        if (fragment.isEmpty) fragment = null;
      }
      var g = subscriptions.where((s) => s.url == first).firstOrNull;
      final isNew = g == null;
      // Without https the list of servers can be read, or changed, by anyone on the way.
      if (isNew && first.startsWith('http://')) _notice('subHttp', {'name': Uri.tryParse(first)?.host ?? first});
      if (g == null) {
        g = ServerGroup('sub-${DateTime.now().microsecondsSinceEpoch}',
            GroupKind.subscription,
            name: fragment ?? deep?.name ?? Uri.tryParse(first)?.host ?? first, url: first)
          ..autoName = false;
        subscriptions.add(g);
      }
      await refreshSubscription(g, naming: isNew);
      // A new subscription always goes to the screen, which asks for its name (the name the
      // provider or the link gave is filled in; empty when there was none).
      return isNew && g.configs.isNotEmpty ? g : null;
    }
    await _job((t) => t.adding, () async {
      try {
        awgProblem = null;
        final parsed =
            parseLinks(await extractSubscriptionLinksInBackground(input));
        if (parsed.isEmpty) {
          // An AmneziaWG server that was refused says why (a setting the core would not start with).
          final why = awgProblem;
          if (why == null) {
            message = (t) => t.noValidConfig;
          } else {
            importNote = (t) => t.importFailed('AmneziaWG: ${why.text(t.languageCode)}');
            message = importNote;
          }
          return;
        }
        final before = manual.configs.length;
        _merge(manual, parsed);
        final n = manual.configs.length - before; // (the ones that were there already are not added again)
        message = (t) => t.addedConfigs(n);
      } catch (e) {
        message = (t) => t.importFailed(e);
      }
    });
    return null;
  }

  void renameSubscription(ServerGroup g, String name) {
    final n = name.trim();
    if (n.isEmpty) return;
    g.name = n;
    g.autoName = false;
    _save();
    notifyListeners();
  }

  // ---------------------------------------------------------------- OpenVPN

  OvpnRunner? _ovpn;

  /// Set when the chosen OpenVPN server needs a user name and password: the home screen asks for them.
  final ovpnLoginRequest = ValueNotifier<ProxyConfig?>(null);

  /// Starts OpenVPN for [c] and returns the name of its adapter, which sing-box sends through. Null when
  /// it could not (the user is told why).
  ///
  /// With [socks] it reaches the server through that SOCKS5 port of the core (the servers before it in a chain).
  Future<String?> _startOpenVpn(ProxyConfig c, bool Function() cancelled,
      {({int port, String user, String pass})? socks}) async {
    if (!Platform.isWindows) {
      _notice('ovpnUnsupported');
      return null;
    }
    final dir = DesktopVpn.instance.openvpnDir;
    final runner = _ovpn ??= OvpnRunner(
      binary: '$dir\\openvpn.exe',
      tapctl: '$dir\\tapctl.exe',
      workDir: await VpnChannel.dataDir(),
      driverDir: '$dir\\driver',
    );
    runner.onInstallingDriver = () => _notice('ovpnInstallingDriver');
    runner.onLost = (why) {
      // The program ended or was killed while connected: the tunnel is no use any more.
      if (connected) {
        _notice('ovpnLost');
        VpnChannel.stop();
      }
    };
    _ovpnStarting = true;
    try {
      return await runner.start(c.ovpn!, socks: socks);
    } on OvpnConnectException catch (e) {
      log('OpenVPN: $e');
      // The user stopped it while it was starting: nothing to tell.
      if (cancelled()) return null;
      switch (e.failure) {
        case OvpnFailure.noBinary:
          _notice('ovpnNoBinary', {'detail': e.detail});
        case OvpnFailure.noDriver:
          _notice('ovpnNoDriver', {'detail': _short(e.detail)});
        case OvpnFailure.needsLogin || OvpnFailure.needsKeyPassword:
          _notice(e.failure == OvpnFailure.needsLogin ? 'ovpnNeedsLogin' : 'ovpnNeedsKey');
          ovpnLoginRequest.value = c;
        case OvpnFailure.authFailed:
          _notice('ovpnAuthFailed');
          ovpnLoginRequest.value = c;
        case OvpnFailure.timeout:
          // The server answered (its first packet came) but the secure handshake never ended: the usual
          // sign of a network that cuts OpenVPN.
          if (e.detail.contains('TLS: Initial packet') && !e.detail.contains('Peer Connection Initiated')) {
            _notice('ovpnHandshake');
          } else {
            _notice('ovpnTimeout', {'detail': _short(e.detail.split('\n').reversed.take(3).toList().reversed.join('\n'))});
          }
        case OvpnFailure.exited:
          _notice('ovpnExited', {'detail': _short(e.detail.split('\n').reversed.take(3).toList().reversed.join('\n'))});
        case OvpnFailure.unsupported:
          _notice('ovpnUnsupported');
      }
      return null;
    } finally {
      _ovpnStarting = false;
    }
  }

  /// Android: starts the OpenVPN service for [c]. It reports its state like the sing-box service does.
  Future<void> _startOpenVpnAndroid(ProxyConfig c, bool Function() handOver) async {
    final s = c.ovpn!;
    if (s.needsLogin || s.needsKeyPassword) {
      _notice(s.needsLogin ? 'ovpnNeedsLogin' : 'ovpnNeedsKey');
      ovpnLoginRequest.value = c;
      _show(VpnStatus.stopped);
      return;
    }
    // The servers before it in its chain (see core/chain.dart): one program of their own carries them (Xray; kumo-dns for a server
    // of its own), on a SOCKS5 port with a login that OpenVPN is told to go through.
    final plan = chainPlanOf(c, xray: false);
    String? upConfig;
    int? upPort;
    XrayAuth? upAuth;
    if (plan.entry.isNotEmpty) {
      // (Two ports: Xray may take the next one for a relay of its own.)
      upPort = await _helperPort(2);
      upAuth = _newXrayAuth();
      upConfig = ovpnUpstreamConfig(plan.entry, upPort, auth: upAuth, options: net);
      log('OpenVPN goes through ${plan.entry.map((h) => h.name).join(' › ')}', tag: LogTag.connection);
    }
    if (!handOver()) return;
    try {
      await VpnChannel.startOpenVpn(
        upstreamConfig: upConfig,
        upstreamPort: upPort,
        upstreamUser: upAuth?.user,
        upstreamPass: upAuth?.pass,
        config: withLogin(s),
        username: s.username,
        password: s.password,
        keyPassword: s.keyPassword,
        name: c.name,
        showSpeed: showSpeed,
        showVolume: showVolume,
        showName: showName,
        killSwitch: net.killSwitch,
        include: net.appMode == AppMode.only ? net.apps : const [],
        exclude: net.appMode == AppMode.except ? net.apps : const [],
      );
    } catch (e) {
      log('OpenVPN: $e');
      _notice('ovpnExited', {'detail': _short('$e')});
      _show(VpnStatus.stopped);
    }
  }

  /// The service's own words for why OpenVPN ended (`ovpn:kind|detail`): the user is told, and the text
  /// for the line under the status is returned.
  String _ovpnFailed(String error) {
    final parts = error.substring('ovpn:'.length).split('|');
    final blocked = parts.length > 1 && parts.last == 'blocked';
    if (blocked) parts.removeLast();
    final kind = parts.first;
    final detail = _short(parts.skip(1).join('\n'));
    switch (kind) {
      case 'auth':
        _notice('ovpnAuthFailed');
        if (selected?.isOpenVpn ?? false) ovpnLoginRequest.value = selected;
      case 'handshake':
        _notice('ovpnHandshake');
      case 'timeout':
        _notice('ovpnTimeout', {'detail': detail});
      case 'nobinary':
        _notice('ovpnNoBinary', {'detail': 'libopenvpn.so'});
      case 'permission':
        message = (t) => t.vpnPermissionDenied;
      default:
        _notice('ovpnExited', {'detail': detail});
    }
    return detail.isEmpty ? kind : '$kind: $detail';
  }

  /// True while OpenVPN is being started (the tap that stops a connection must stop that too).
  bool _ovpnStarting = false;

  /// The first lines of what a program said, on one line (for a notice).
  static String _short(String text) {
    final lines = text.split(RegExp(r'\r?\n')).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final one = lines.take(3).join(' | ');
    return one.length > 200 ? '${one.substring(0, 200)}...' : one;
  }

  /// Ends the OpenVPN program, if one runs (also when the app is closed).
  Future<void> stopOpenVpn() async {
    final r = _ovpn;
    if (r != null) await r.stop();
  }

  /// Gives an OpenVPN server its login: the link of the server is written again with it.
  Future<void> setOvpnLogin(ProxyConfig c, {String? username, String? password, String? keyPassword}) async {
    final server = c.ovpn;
    if (server == null) return;
    final link = ovpnLink(server.profile,
        username: username ?? server.username,
        password: password ?? server.password,
        keyPassword: keyPassword ?? server.keyPassword,
        name: c.name);
    final group = groups.where((g) => g.configs.contains(c)).firstOrNull;
    if (group != null) await editConfig(group, c, link);
  }

  /// Gives an OpenVPN server another name; its login, its chain and its measured delay stay. An empty name changes nothing.
  Future<void> renameOvpn(ProxyConfig c, String name) async {
    final server = c.ovpn;
    final wanted = name.trim();
    if (server == null || wanted.isEmpty || wanted == c.name) return;
    final group = groups.where((g) => g.configs.contains(c)).firstOrNull;
    if (group == null) return;
    final at = group.configs.indexOf(c);
    final link = ovpnLink(server.profile,
        username: server.username, password: server.password, keyPassword: server.keyPassword, name: wanted);
    if (!await editConfig(group, c, link) || at >= group.configs.length) return;
    final renamed = group.configs[at];
    if (renamed.link != link) return;
    _keepDelay(renamed, c);
    final note = safetyOf(c);
    if (note != null) safety[pingKey(link)] = note;
    notifyListeners();
  }

  // ---------------------------------------------------------------- vpn

  /// True from the tap until the start request reached the service.
  bool _preparing = false;
  var _startId = 0;

  void _show(VpnStatus s) {
    vpn = VpnState(s);
    notifyListeners();
  }

  /// When the disconnect was asked for (for the time it took, in the log).
  DateTime? _stopAsked;

  /// The connection is shown as ended without the program having said so (see [_settleStop]): the
  /// reason is noted as for any other end, so that it is in the log and the next end of a connection is
  /// not taken for this one's. When the program does say it later, the state is already the same and
  /// nothing is noted twice.
  void _showEnded(VpnState s) {
    _noteDisconnect(s);
    _show(s.status);
    _warmLookup(const Duration(seconds: 3));
  }

  /// After [after], a screen still on "Disconnecting..." takes the state the VPN really has: on the
  /// desktop the stop has done all it waits for by then; on Android the service is asked.
  /// With [last] a service that says it is still up is shown so: the disconnect can then be asked for again.
  void _settleStop(Duration after, {bool last = false}) {
    final asked = _stopAsked;
    Timer(after, () async {
      if (vpn.status != VpnStatus.stopping || _stopAsked != asked) return;
      if (isDesktop) {
        _showEnded(const VpnState(VpnStatus.stopped));
        return;
      }
      final real = await VpnChannel.currentStatus();
      if (vpn.status != VpnStatus.stopping || _stopAsked != asked) return;
      if (real == VpnStatus.stopped || real == VpnStatus.error) {
        _showEnded(VpnState(real!));
      } else if (last && real == VpnStatus.started) {
        log('The VPN service did not disconnect', level: LogLevel.warn, tag: LogTag.connection);
        _show(VpnStatus.started);
      }
    });
  }

  /// The server(s) a connection would use: the picked one, or in automatic mode the fastest few.
  /// Automatic mode only groups sing-box servers (and the AmneziaWG ones, which kumo-awg carries on a computer, a SOCKS
  /// port each); the ones only Xray can carry (XHTTP, mKCP ...) need their own Xray process, so they are used when
  /// picked by hand (or when nothing else is available).
  List<ProxyConfig> _chosenServers() {
    // A server whose Reality key the core would refuse is left out: one of them stops the whole core.
    // A server the safety check found changing what passes through it is left out too.
    // A server with a pinned certificate is left out as well: only Xray checks the pin, and this group runs
    // on sing-box, which would take any certificate for it. Such a server is used when it is picked by hand.
    final plain =
        all.where((c) => (c.canSingBox || c.viaAwgHelper) && !c.badRealityKey && !isDangerous(c) && !c.pinned && !XrayLearned.has(c.link)).toList();
    // A server that reaches domestic sites only is not one to pick for the user.
    final alive = plain.where((c) => c.isAlive && !c.domesticOnly).toList()
      ..sort((a, b) => _rank(a).compareTo(_rank(b)));
    final auto = (alive.isNotEmpty ? alive : plain).take(_autoGroupSize).toList();
    if (selected != null) return [selected!];
    if (auto.isNotEmpty) return auto;
    // Nothing the automatic group may hold: one server alone (it goes through Xray when it needs to), and
    // one that is not refused before one that is. [all] is not empty here (the callers check).
    return [all.firstWhere((c) => !c.badRealityKey && !isDangerous(c), orElse: () => all.first)];
  }

  // ---------------------------------------------------------------- standby proxy

  Timer? _standbyTimer;

  /// Whether the standby proxy (the local proxy kept up while the VPN is off) is running.
  bool get standbyUp => isDesktop ? DesktopVpn.instance.standby.value : vpn.standby;

  /// Brings the standby proxy in line with the setting and the connection state, a moment after
  /// the last change (a reconnect passes through "stopped" for a short while).
  void _syncStandby([Duration wait = const Duration(milliseconds: 800), bool force = true]) {
    _standbyTimer?.cancel();
    _standbyTimer = Timer(wait, () {
      // The phone's service starts the proxy by itself when the tunnel stops.
      if (!force && !isDesktop && standbyUp) return;
      _applyStandby();
    });
  }

  // What the standby core was started for: its servers, and a key of everything that shapes its
  // configuration. While they still fit, the core is left alone (restarting it would cut the
  // programs that use it), and a connection can even be made of it.
  String? _standbyKey;
  List<ProxyConfig>? _standbyChosen;

  /// Whether those are the servers of the automatic mode (and not one that was picked by hand).
  bool _standbyAuto = false;
  int? _standbyXrayPort;
  int _standbyApi = 0;
  XrayAuth? _standbyXrayAuth;
  String? _standbySecret;

  String _standbyKeyOf(List<ProxyConfig> chosen, ProviderRouting? routing) {
    final o = NetOptions()
      ..load(net.toJson())
      ..tun = false
      ..killSwitch = false;
    // (A server a helper carries has no outbound of its own: its link tells it from the others.)
    return jsonEncode([
      for (final c in chosen) c.canSingBox ? '${c.outbound}' : c.link,
      o.toJson(),
      routing?.toJson(),
      for (final p in chainPlans(chosen)) p.signature,
    ]);
  }

  /// The servers the standby core runs, when it is up and they are all still in the lists.
  List<ProxyConfig>? get _standbyServers {
    final c = _standbyChosen;
    if (!isDesktop || !standbyUp || c == null || !c.every(all.contains)) return null;
    return c;
  }

  Future<void> _applyStandby() async {
    if (!net.keepProxy) {
      await VpnChannel.stopStandby();
      await VpnChannel.releaseProxy();
      return;
    }
    // On the phone the service gives the proxy up by itself when a tunnel starts; on the desktop
    // the standby core stays up while connected.
    if (!_idle || _preparing || all.isEmpty) return;
    try {
      // In automatic mode the servers the core already runs are kept, so the order of the latest
      // pings does not restart it.
      final auto = selected == null;
      final chosen = (auto && _standbyAuto ? _standbyServers : null) ?? _chosenServers();
      if (chosen.any((c) => c.isOpenVpn)) {
        await VpnChannel.stopStandby();
        return;
      }
      // (Each chain that cannot be made is told in the log; with none left the proxy is not kept.)
      if (_chainsBlock(chosen, chainPlans(chosen))) {
        await VpnChannel.stopStandby();
        return;
      }
      // A chain in which a program of its own goes through other servers, or is a hop, is only made by a connection (the proxy
      // kept alone has no way to give the program its way out).
      if (_helperChain(chosen)) {
        await VpnChannel.stopStandby();
        return;
      }
      final routing = routingFor(chosen);
      final key = _standbyKeyOf(chosen, routing);
      if (isDesktop && standbyUp && key == _standbyKey) return;
      final tags = routing?.ruleSetTags ?? const <String>[];
      final sets = net.bypass.isNotEmpty || net.blockAds || tags.isNotEmpty
          ? await ensureRuleSets(await VpnChannel.dataDir(), net.bypass,
              ads: net.blockAds,
              adsLevel: net.adsLevel,
              loadBase: _loadAdBase,
              loadBundled: _loadBundledRules,
              tags: tags,
              wait: false,
              refresh: false)
          : <String, String>{};
      final viaXray = chosen.length == 1 && chosen.first.useXray(net.core);
      await _checkLan();
      // (Or AmneziaWG servers in a group: kumo-awg takes the port and the ones after it.)
      final awgGroup = _awgGroupOf(chosen);
      final xrayPort = viaXray || awgGroup.isNotEmpty ? await _helperPort(awgGroup.length) : null;
      final resolved = await _resolveAhead(chosen);
      // On a computer this core goes on beside a tunnel, or becomes the connection: it takes the other servers along too.
      var pool = isDesktop && selected != null && chosen.length == 1 && xrayPort == null ? _poolFor(chosen.first, routing) : null;
      var parts = _standbyParts(chosen, routing, sets, xrayPort, resolved: resolved, api: await _helperPort(0), pool: pool);
      // Something changed while this was being prepared.
      if (!net.keepProxy || !_idle || _preparing) return;
      Future<bool> start() => VpnChannel.startStandby(parts.config,
          xrayConfig: parts.xrayConfig,
          xrayPort: xrayPort,
          apiPort: parts.api,
          apiSecret: parts.secret,
          proxyPort: net.proxyPort);
      var ok = await start();
      if (!ok && pool != null) {
        // One of the other servers may be what the core refused: once more with the chosen one alone.
        pool = null;
        parts = _standbyParts(chosen, routing, sets, xrayPort, resolved: resolved, api: await _helperPort(0));
        if (!net.keepProxy || !_idle || _preparing) return;
        ok = await start();
        if (ok) _sparesRefused = true;
      }
      _standbyLive = ok ? pool : null;
      if (ok) {
        _standbyKey = key;
        _standbyChosen = chosen;
        _standbyAuto = auto;
        // (The ports of a group of AmneziaWG servers are not a SOCKS port to send the app's own requests through.)
        _standbyXrayPort = viaXray ? xrayPort : null;
        _standbyXrayAuth = viaXray ? parts.xrayAuth : null;
        _standbyApi = parts.api;
        _standbySecret = parts.secret;
      } else {
        log('The proxy could not be kept running');
      }
    } catch (e) {
      log('The proxy could not be kept running: $e');
    }
  }
  final _nameResolver = NameResolver();

  /// The ad list built into the app (see core/ad_lists.dart).
  static Future<Uint8List?> _loadAdBase() async {
    try {
      final data = await rootBundle.load(adBaseAsset);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return null;
    }
  }

  /// The country list the app carries for [tag] (assets/rules), null when it carries none.
  static Future<Uint8List?> _loadBundledRules(String tag) async {
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(tag)) return null;
    try {
      final data = await rootBundle.load('assets/rules/$tag.srs');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return null;
    }
  }

  /// The rule-set lists of the connection now (the subscription's routing asks for some).
  List<String> _connectedTags = const [];
  Timer? _listsTimer;

  /// How the lists are fetched now (Settings > Network > Download the lists), or null when the setting
  /// is "only through the connection" and none is up.
  ///
  /// Through the connection means: where the app's own traffic goes by itself (inside the tunnel on
  /// the phone, and on a computer with the tunnel mode) a plain download is enough. Where it does not,
  /// the download is handed to the connection: Xray's SOCKS port on the phone (with Xray the app is
  /// kept out of the tunnel), the local proxy on a computer in the proxy mode.
  ListFetch? _listFetch() {
    final route = net.listsRoute;
    if (route == 'direct') return fetchDirect;
    if (!connected) return route == 'tunnel' ? null : fetchDirect;
    if (Platform.isAndroid) {
      final port = _xrayPort;
      return port == null ? fetchDirect : fetchViaSocks(port, auth: _xrayAuth);
    }
    if (net.tun) return fetchDirect;
    // A local proxy with a login is not asked: its answer would be "login needed".
    if (net.proxyUser.isNotEmpty && net.proxyPassword.isNotEmpty) return fetchDirect;
    return fetchViaProxy(net.proxyPort);
  }

  /// How the speed test reaches the internet now: straight when no VPN is up (the speed of the network
  /// itself), and through the connection when one is (see [_listFetch] for the three ways). Null where the
  /// connection cannot be used for it: a local proxy with a login, which a plain request does not pass.
  SpeedRoute? speedRoute() {
    if (!connected) return const SpeedRoute();
    if (Platform.isAndroid) {
      final port = _xrayPort;
      return port == null ? const SpeedRoute(viaVpn: true) : SpeedRoute(viaVpn: true, socksPort: port, auth: _xrayAuth);
    }
    if (net.tun) return const SpeedRoute(viaVpn: true);
    if (net.proxyUser.isNotEmpty && net.proxyPassword.isNotEmpty) return null;
    return SpeedRoute(viaVpn: true, proxyPort: net.proxyPort);
  }

  /// A line in the log for something that failed and went on (the places that used to say nothing).
  void _logQuiet(String where, Object error) => log('$where: $error');

  /// A while after a connection is up, the lists are fetched again where they are old or missing
  /// (through the tunnel, so a filter on the way does not stop it), and the big ones are made binary
  /// for the next connection. The connection itself never waits for any of this.
  void _refreshListsSoon() {
    _listsTimer?.cancel();
    if (net.bypass.isEmpty && !net.blockAds && _connectedTags.isEmpty) return;
    _listsTimer = Timer(const Duration(seconds: 8), () async {
      if (!connected) return;
      final fetch = _listFetch();
      if (fetch == null) return;
      try {
        final dir = await VpnChannel.dataDir();
        await ensureRuleSets(dir, net.bypass,
            ads: net.blockAds,
            adsLevel: net.adsLevel,
            tags: _connectedTags,
            loadBase: _loadAdBase,
            loadBundled: _loadBundledRules,
            fetch: fetch,
            limit: const Duration(minutes: 5));
        await compileRuleSets(dir, VpnChannel.compileRuleSet);
        // A connection the tile, the widget or an automation started has rules this run never saw the tags of:
        // what the saved configurations name stays, or the next start from them would find a file missing.
        await cleanRuleSets(dir, net.bypass,
            ads: net.blockAds,
            adsLevel: net.adsLevel,
            tags: _connectedTags,
            inUse: await ruleFilesInUse(dir));
      } catch (e) {
        _logQuiet('Refreshing the lists', e);
      }
    });
  }

  /// Fetches the ad lists again now (Settings > Update now). True when the main list is there after.
  /// False too when the setting says "only through the connection" and none is up ([listsNeedConnection]).
  Future<bool> refreshAdLists() async {
    final fetch = _listFetch();
    if (fetch == null) return false;
    final dir = await VpnChannel.dataDir();
    final found = await ensureRuleSets(dir, const [],
        ads: true,
        adsLevel: net.adsLevel,
        loadBase: _loadAdBase,
        fetch: fetch,
        force: true,
        limit: const Duration(minutes: 3));
    notifyListeners();
    compileRuleSets(dir, VpnChannel.compileRuleSet).catchError((Object e) {
      _logQuiet('Making the lists binary', e);
      return 0;
    });
    return found.containsKey(mainAdTag(net.adsLevel));
  }

  /// True when the lists cannot be fetched now because the setting wants the connection and none is up.
  bool get listsNeedConnection => net.listsRoute == 'tunnel' && !connected;

  /// [chosen] with the names of the servers already looked up over encrypted DNS (and by the system's
  /// resolver when that does not answer), or [chosen] itself when that is off or not possible.
  Future<List<ProxyConfig>> _resolveAhead(List<ProxyConfig> chosen) async {
    if (!net.encryptedLookup || net.strictDns) return chosen;
    try {
      return await resolveServers(chosen, _nameResolver);
    } catch (_) {
      return chosen;
    }
  }

  /// The configuration of the proxy that stays up without the tunnel: the same options without
  /// the tunnel, the kill switch and the system proxy, with the login when one is set.
  ({String config, String? xrayConfig, int api, String secret, XrayAuth? xrayAuth}) _standbyParts(List<ProxyConfig> chosen,
      ProviderRouting? routing, Map<String, String> sets, int? xrayPort,
      {List<ProxyConfig>? resolved, int? api, _LivePool? pool}) {
    final o = NetOptions()
      ..load(net.toJson())
      ..tun = false
      ..killSwitch = false;
    if (_lanOff) o.shareLan = false;
    final plans = chainPlans(chosen);
    // A port for a helper: Xray (or kumo-awg) for the one server, or kumo-awg for the AmneziaWG servers of a group.
    final awgGroup = _awgGroupOf(chosen);
    final viaXray = xrayPort != null && awgGroup.isEmpty;
    final viaHelper = xrayPort != null;
    // The port of the control API is only used on the desktop, but the core listens on it everywhere and does not start when
    // it is taken: the caller gives one that could be listened on a moment ago (a blind draw sometimes met a port in use).
    final apiPort = api ?? 20000 + Random().nextInt(20000);
    final secret = _randomSecret();
    final xrayAuth = viaHelper ? _newXrayAuth() : null;
    final config = buildSingBoxConfig(resolved ?? chosen,
        spares: pool?.spares ?? const [],
        sparePlans: pool?.sparePlans ?? const [],
        spareMark: pool?.mark ?? '',
        xrayPort: xrayPort,
        xrayAuth: xrayAuth,
        options: o,
        ruleSets: sets,
        apiPort: apiPort,
        apiSecret: secret,
        windows: isDesktop,
        chains: plans,
        viaXray: viaXray,
        routing: routing,
        localLogin: true,
        awgPort: awgGroup.isEmpty ? null : xrayPort);
    return (
      config: config,
      xrayConfig: !viaHelper
          ? null
          : awgGroup.isNotEmpty
              ? buildAwgGroupConfig(awgGroup, xrayPort, auth: xrayAuth)
              : buildXrayConfig(chosen.first, xrayPort, options: o, auth: xrayAuth, chain: plans.first),
      api: apiPort,
      secret: secret,
      xrayAuth: xrayAuth,
    );
  }

  /// Never blocks: a tap while connecting cancels, a tap while connected disconnects.
  Future<void> toggle() async {
    if (vpn.status == VpnStatus.stopping) return;
    if (connected || vpn.status == VpnStatus.starting) {
      _startId++;
      // Downloads that were riding the tunnel are abandoned, not left to fail later.
      for (final k in _generations.keys.toList()) {
        _generations[k] = _generations[k]! + 1;
      }
      for (final c in _cancels.values) {
        if (!c.isCompleted) c.complete();
      }
      // The question about the port is not waited for any more.
      final ask = portConflict.value;
      if (ask != null && !ask.answer.isCompleted) ask.answer.complete(false);
      // While OpenVPN is starting there is no core to answer a stop: the state is put back at once.
      if (_preparing || _ovpnStarting) {
        _preparing = false;
        _show(VpnStatus.stopped);
        await stopOpenVpn();
        return;
      }
      _show(VpnStatus.stopping);
      _expectStop = true;
      _stopAsked = DateTime.now();
      log('Disconnecting');
      await VpnChannel.stop();
      // A stop with nothing running (a core that never started, a service that was already gone) gives
      // no answer: the screen must not stay on "Disconnecting...". On the desktop the program itself
      // says "stopped" within 2.5 s, so this comes after that.
      if (isDesktop) {
        _settleStop(const Duration(seconds: 4));
        _settleStop(const Duration(seconds: 8));
      } else {
        _settleStop(const Duration(seconds: 2));
        _settleStop(const Duration(seconds: 6), last: true);
      }
      return;
    }
    final id = ++_startId;
    _preparing = true;
    _show(VpnStatus.starting);
    bool cancelled() => id != _startId;
    // Right before a program is started: until here a tap only drops the preparation (nothing runs yet), from here it ends what
    // runs. False when the connection was given up meanwhile.
    bool handOver() {
      if (cancelled()) return false;
      _preparing = false;
      return true;
    }

    // A Firefox VPN server carries a pass that runs out: a fresh one is taken before the link is read.
    final pick = selected;
    if (pick != null && mozillaGroup.configs.any((c) => identical(c, pick))) {
      await mozilla.ensureFresh();
      if (cancelled()) return;
    }
    if (all.isEmpty) {
      if (showCollector) await refreshCollector();
      if (cancelled()) return;
      if (all.isEmpty) {
        _preparing = false;
        _show(VpnStatus.stopped);
        return;
      }
    }
    // With the proxy kept running, the connection goes on the servers that core already runs.
    final standbyServers = isDesktop && net.keepProxy ? _standbyServers : null;
    final keptGroup = selected == null && _standbyAuto ? standbyServers : null;
    var chosen = keptGroup ?? _chosenServers();
    // Automatic mode: the group is ordered by pings that may be old, and the core dials the first server of
    // it until its own test answers. The servers are tried with a TCP connect first (at the same time as the
    // permission of the system is asked for), and the ones that answer are put first.
    final prepared = VpnChannel.prepare();
    List<ProxyConfig>? racedResolved;
    if (selected == null && keptGroup == null && chosen.length > 1) {
      final raced = await raceGroup(chosen, await _resolveAhead(chosen));
      if (cancelled()) return;
      chosen = raced.group;
      racedResolved = raced.resolved;
      if (raced.answered > 0 && raced.group.isNotEmpty) {
        log('Race: ${raced.answered} of ${raced.total} servers answered; first is ${raced.group.first.name}');
      }
    }
    final granted = await prepared;
    if (cancelled()) return;
    if (!granted) {
      message = (t) => t.vpnPermissionDenied;
      _preparing = false;
      _show(VpnStatus.stopped);
      return;
    }
    // A server that cannot be used with its chain stays out; with none left nothing is connected (going out without the
    // chain would show the real address). Each one is told in the log, and the card of it in the list shows why.
    if (_chainsBlock(chosen, chainPlans(chosen))) {
      _preparing = false;
      _show(VpnStatus.stopped);
      return;
    }

    _connectAsked = DateTime.now();
    final target = selected;
    log(
        'Connecting to ${target == null ? 'the fastest servers (${chosen.length}: ${chosen.take(6).map((c) => c.name).join(', ')})' : '${target.name} (${target.label})'}'
        ' · ${net.tun ? 'whole device' : 'proxy only'}',
        level: LogLevel.info,
        tag: LogTag.connection);
    // The names let the notification show which server is in use.
    final names = chosen.map((c) => c.name).toList();
    _xrayPort = null;
    _xrayAuth = null;
    _activeName = null;
    _live = null;
    _groupNames = chosen.length > 1 ? [for (final c in chosen) if (c.canSingBox || c.viaAwgHelper) c.name] : const [];
    try {
      final routing = routingFor(chosen);
      // The core that keeps the proxy stays beside the tunnel only while it is on the same server with the same settings. Else the
      // tunnel's core takes the proxy over: what uses it would go on over the server that was left.
      final keepStandby = standbyServers != null && net.tun && _standbyKeyOf(chosen, routing) == _standbyKey;
      // In the proxy mode the core that already runs the proxy becomes the connection: nothing is
      // restarted, so what goes through it is not cut. (A login cannot be used here: the system
      // proxy has none.)
      if (standbyServers != null &&
          !net.tun &&
          (net.proxyUser.isEmpty || net.proxyPassword.isEmpty) &&
          _standbyKeyOf(chosen, routing) == _standbyKey) {
        if (!handOver()) return;
        final adopted = await VpnChannel.adoptStandby(systemProxyPort: net.proxyPort);
        if (cancelled()) return;
        if (adopted) {
          _xrayPort = _standbyXrayPort;
          _xrayAuth = _standbyXrayAuth;
          apiPort = _standbyApi;
          apiSecret = _standbySecret ?? '';
          _live = _standbyLive;
          return;
        }
      }
      // On the phone the OpenVPN program is the whole connection (its own service, no sing-box), when nothing is after it and the
      // servers before it, if any, can be carried beside it (see ovpnServiceCarries). Otherwise the core takes the tunnel and OpenVPN
      // is its helper, below. That service is a tunnel of the whole phone: with the tunnel off (a local proxy only) OpenVPN is the
      // core's helper too, and only what is set to use the proxy goes through it.
      if (Platform.isAndroid && net.tun && chosen.length == 1 && chosen.first.isOpenVpn) {
        final p = chainPlanOf(chosen.first, xray: false);
        if (p.exit.isEmpty && ovpnServiceCarries(p.entry)) {
          await _startOpenVpnAndroid(chosen.first, handOver);
          return;
        }
      }
      // The program of a chain (one server alone): the server itself, or a hop of its chain (see core/chain.dart). When servers are
      // before it, it is told to go through them, over a SOCKS5 port of the core ([upstream]).
      final plans = chainPlans(chosen);
      // (OpenVPN on the phone without a chain, in the proxy mode: the core's helper all the same, the server itself.)
      if (Platform.isAndroid && chosen.length == 1 && chosen.first.isOpenVpn && plans.first.helperAt < 0 && !plans.first.blocked) {
        plans[0] = ChainPlan(entry: plans.first.entry, exit: plans.first.exit, issues: plans.first.issues, helperAt: plans.first.entry.length);
      }
      // (A group: the program its servers share in the servers before them, see planChain; it runs once for all of them.)
      final hpAt = chosen.length == 1
          ? 0
          : plans.indexWhere((p) => p.helperAt >= 0 && p.helperAt < p.entry.length && !p.blocked);
      final hp = hpAt >= 0 ? plans[hpAt] : ChainPlan.none;
      final helperNode = hp.helperAt >= 0 ? hp.path(chosen[hpAt])[hp.helperAt] : null;
      final needsUp = hp.helperUpstream;
      final HelperUpstream? upstream = needsUp ? (port: await _helperPort(0), auth: _newXrayAuth()) : null;
      // The other programs of the chain (the phone), nearer you than the first: a port each, and the way through the servers before
      // each (see ChainPlan.leads).
      final leadNodes = [for (final i in hp.leads) hp.path(chosen[hpAt])[i]];
      final taken = <int>{if (upstream != null) upstream.port};
      Future<int> freshPort() async {
        var p = await _helperPort(0);
        while (taken.contains(p)) {
          p = await _helperPort(0);
        }
        taken.add(p);
        return p;
      }

      final leadUpstreams = <HelperUpstream?>[
        for (final i in hp.leads) i > 0 ? (port: await freshPort(), auth: _newXrayAuth()) : null,
      ];
      final leadPorts = [for (final _ in leadNodes) await freshPort()];
      final leadAuths = [for (final _ in leadNodes) _newXrayAuth()];
      final leadConfigs = [
        for (var j = 0; j < leadNodes.length; j++)
          leadNodes[j].isOpenVpn
              ? ovpnHelperConfig(leadNodes[j], leadPorts[j], auth: leadAuths[j], upstream: leadUpstreams[j])
              : buildXrayConfig(leadNodes[j], leadPorts[j], options: net, auth: leadAuths[j], upstream: leadUpstreams[j]),
      ];
      for (final n in leadNodes.where((n) => n.isOpenVpn)) {
        final s = n.ovpn!;
        if (s.needsLogin || s.needsKeyPassword) {
          _notice(s.needsLogin ? 'ovpnNeedsLogin' : 'ovpnNeedsKey');
          ovpnLoginRequest.value = n;
          _show(VpnStatus.stopped);
          return;
        }
      }
      // An OpenVPN server is carried by the OpenVPN program, which is started first; sing-box then sends
      // everything out through its adapter. (When it goes through servers before it, the core is what it reaches them by: the
      // core is started first, with the adapter Kumo always makes, and OpenVPN after it.)
      // (On the phone OpenVPN is a helper like kumo-dns: its tunnel is a SOCKS5 port of kumo-dns, see OvpnHelper.kt.)
      final ovpnHelper = Platform.isAndroid && helperNode != null && helperNode.isOpenVpn ? helperNode : null;
      if (ovpnHelper != null) {
        final s = ovpnHelper.ovpn!;
        if (s.needsLogin || s.needsKeyPassword) {
          _notice(s.needsLogin ? 'ovpnNeedsLogin' : 'ovpnNeedsKey');
          ovpnLoginRequest.value = ovpnHelper;
          _show(VpnStatus.stopped);
          return;
        }
      }
      final ovpnNode = ovpnHelper != null
          ? null
          : helperNode != null && helperNode.isOpenVpn
              ? helperNode
              : (chosen.length == 1 && chosen.first.isOpenVpn ? chosen.first : null);
      final ovpnAfterCore = ovpnNode != null && upstream != null;
      String? ovpnInterface = ovpnAfterCore ? ovpnAdapterName : null;
      if (ovpnNode != null && !ovpnAfterCore) {
        ovpnInterface = await _startOpenVpn(ovpnNode, cancelled);
        if (cancelled()) {
          await stopOpenVpn();
          if (vpn.status != VpnStatus.stopped) _show(VpnStatus.stopped);
          return;
        }
        if (ovpnInterface == null) {
          _show(VpnStatus.stopped);
          return;
        }
      }
      final tags = routing?.ruleSetTags ?? const <String>[];
      _connectedTags = tags;
      // No download holds the connection back: the lists there are used (missing ones are stood in for
      // by the ones the app carries) and they are refreshed once it is up. Only lists a subscription's
      // rules ask for and that nobody has yet are waited for, a little.
      final sets = net.bypass.isNotEmpty || net.blockAds || tags.isNotEmpty
          ? await ensureRuleSets(await VpnChannel.dataDir(), net.bypass,
              ads: net.blockAds,
              adsLevel: net.adsLevel,
              loadBase: _loadAdBase,
              loadBundled: _loadBundledRules,
              tags: tags,
              wait: false,
              refresh: false,
              // The lists a subscription's rules ask for are the only ones waited for, and only when the
              // setting allows a download before the connection is up.
              waitForTags: net.listsRoute != 'tunnel',
              fetch: fetchDirect,
              limit: const Duration(seconds: 10))
          : <String, String>{};
      if (cancelled()) return;
      apiPort = await _freePort();
      apiSecret = _randomSecret();
      await _ensureProxyPort(cancelled);
      if (cancelled()) return;
      await _checkLan();
      if (cancelled()) return;
      // One chosen server runs on Xray when only Xray can carry it, or when Xray is the default
      // core and can. A group of servers (automatic mode) is always sing-box. (Not when a hop of its chain is carried by a program of
      // its own: that program is the one helper of the connection, and the server is on sing-box.)
      final viaXray = chosen.length == 1 && chosen.first.useXray(net.core) && !hp.helperHop;
      // That program, when it is kumo-dns or kumo-awg (OpenVPN is started on its own), or OpenVPN on the phone (also when it is the
      // server itself, with servers after it).
      final hopHelper = ovpnHelper ?? (hp.helperHop && helperNode != null && !helperNode.isOpenVpn ? helperNode : null);
      final runsHelper = viaXray || hopHelper != null;
      // The AmneziaWG servers of a group on a computer are carried by kumo-awg: a SOCKS port each (see buildAwgGroupConfig).
      final awgGroup = _awgGroupOf(chosen);
      // Xray's local port asks for a login of its own, so no other program here can use it.
      final xrayAuth = runsHelper || awgGroup.isNotEmpty ? _newXrayAuth() : null;
      // The names of the chosen servers are looked up first (encrypted DNS, then the system's).
      final resolved = racedResolved ?? await _resolveAhead(chosen);
      if (cancelled()) return;
      final pool = selected != null && chosen.length == 1 && !runsHelper && ovpnNode == null && plans.first.helperAt < 0
          ? _poolFor(chosen.first, routing)
          : null;
      String config(int? xray, {int? awg}) => buildSingBoxConfig(resolved,
          spares: pool?.spares ?? const [],
          sparePlans: pool?.sparePlans ?? const [],
          spareMark: pool?.mark ?? '',
          xrayPort: xray,
          xrayAuth: xrayAuth,
          options: _netNow,
          ruleSets: sets,
          apiPort: apiPort,
          apiSecret: apiSecret,
          windows: isDesktop,
          chains: plans,
          viaXray: viaXray,
          routing: routing,
          ovpnInterface: ovpnInterface,
          awgPort: awg,
          upstream: upstream,
          leadPorts: leadPorts,
          leadAuths: leadAuths,
          leadUpstreams: leadUpstreams);
      final proxyPort =
          isDesktop && !net.tun ? net.proxyPort : null;
      var xrayPortNew = runsHelper ? await _helperPort(0) : null;
      // (Two ports drawn one after the other may be the same one: the helper's is drawn again.)
      while (xrayPortNew != null && (taken.contains(xrayPortNew))) {
        xrayPortNew = await _helperPort(0);
      }
      final awgPortNew = awgGroup.isEmpty ? null : await _helperPort(awgGroup.length);
      // The phone keeps the proxy alone after the tunnel stops; the desktop does it from here. (Not for a chain that only a
      // connection makes.)
      final standby = !isDesktop && net.keepProxy && !_helperChain(chosen)
          ? _standbyParts(chosen, routing, sets, viaXray ? xrayPortNew : null,
              resolved: resolved, api: await _helperPort(0), pool: pool)
          : null;
      if (!handOver()) return;
      if (awgPortNew != null) {
        // kumo-awg has a login on its ports, which the SOCKS outbounds of the group know. (_xrayPort stays empty: the app's own
        // requests go through the proxy like everyone's.)
        await VpnChannel.start(
          config(null, awg: awgPortNew),
          serverNames: names,
          xrayConfig: buildAwgGroupConfig(awgGroup, awgPortNew, auth: xrayAuth),
          xrayPort: awgPortNew,
          showSpeed: showSpeed,
          showVolume: showVolume,
          showName: showName,
          apiPort: apiPort,
          apiSecret: apiSecret,
          systemProxyPort: proxyPort,
          killSwitch: net.killSwitch,
          keepStandby: keepStandby,
          holdProxy: isDesktop && net.keepProxy && !net.tun,
          standbyConfig: standby?.config,
          proxyPort: net.proxyPort,
        );
      } else if (runsHelper) {
        final port = xrayPortNew!;
        // The app's own requests go straight to the helper only when it is the server itself; with a hop of the chain as the
        // helper they go through the proxy like everyone's (the whole path).
        _xrayPort = hopHelper == null ? port : null;
        _xrayAuth = hopHelper == null ? xrayAuth : null;
        await VpnChannel.start(
          config(port),
          serverNames: names,
          xrayConfig: hopHelper != null && hopHelper.isOpenVpn
              ? ovpnHelperConfig(hopHelper, port, auth: xrayAuth!, upstream: upstream)
              : hopHelper != null
              ? buildXrayConfig(hopHelper, port, options: net, auth: xrayAuth, upstream: upstream)
              : buildXrayConfig(chosen.first, port, options: net, auth: xrayAuth, chain: plans.first, upstream: upstream),
          xrayPort: port,
          leadConfigs: leadConfigs,

          leadPorts: leadPorts,
          showSpeed: showSpeed,
          showVolume: showVolume,
          showName: showName,
          apiPort: apiPort,
          apiSecret: apiSecret,
          systemProxyPort: proxyPort,
          killSwitch: net.killSwitch,
          keepStandby: keepStandby,
          holdProxy: isDesktop && net.keepProxy && !net.tun,
          standbyConfig: standby?.config,
          standbyXrayConfig: standby?.xrayConfig,
          proxyPort: net.proxyPort,
        );
      } else {
        final text = config(null);
        _live = pool
          ?..config = text
          ..standbyConfig = standby?.config;
        await VpnChannel.start(text,
            leadConfigs: leadConfigs,
            leadPorts: leadPorts,
            directPrograms: ovpnInterface == null ? const [] : const ['openvpn'],
            serverNames: names,
            showSpeed: showSpeed,
            showVolume: showVolume,
            showName: showName,
            apiPort: apiPort,
            apiSecret: apiSecret,
            systemProxyPort: proxyPort,
            killSwitch: net.killSwitch,
            keepStandby: keepStandby,
            holdProxy: isDesktop && net.keepProxy && !net.tun,
            standbyConfig: standby?.config,
            proxyPort: net.proxyPort);
        // OpenVPN that goes through servers before it: started now that the core, which reaches them, runs.
        if (ovpnAfterCore) {
          final up = upstream;
          final started =
              await _startOpenVpn(ovpnNode, cancelled, socks: (port: up.port, user: up.auth.user, pass: up.auth.pass));
          if (started == null || cancelled()) {
            await stopOpenVpn();
            await VpnChannel.stop();
            if (vpn.status != VpnStatus.stopped) _show(VpnStatus.stopped);
          }
        }
      }
    } catch (e) {
      if (cancelled()) return; // the state is that of the disconnect, or of a newer connection
      log('Could not start the connection: $e', level: LogLevel.error, tag: LogTag.connection);
      _show(VpnStatus.stopped);
    } finally {
      if (!cancelled()) _preparing = false;
    }
  }

  /// Why [port] cannot be listened on at 127.0.0.1, or null when it can: `forbidden` is a port the system keeps for itself (Windows
  /// keeps ranges for Hyper-V, WSL and Docker: "forbidden by its access permissions", 10013; Android and Linux answer EACCES or
  /// EPERM), `busy` is one that another program, or a core left over from the last connection, holds.
  /// ([everywhere]: at every address of the device, as the port for the other devices of the network is.)
  Future<String?> _portProblem(int port, {bool everywhere = false}) async {
    try {
      final s = await ServerSocket.bind(everywhere ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4, port);
      await s.close();
      return null;
    } on SocketException catch (e) {
      final code = e.osError?.errorCode;
      return code == 10013 || code == 13 || code == 1 ? 'forbidden' : 'busy';
    } catch (_) {
      return null;
    }
  }

  /// The proxy port of the core is moved to a free one when the system forbids it, or (on a computer) another program holds it, once:
  /// the new port is saved and the user is told, so that a connection never fails on a port again and again. (On the phone a busy
  /// port may be the proxy kept running by Kumo itself, so only a forbidden one is moved there.)
  Future<void> _ensureProxyPort(bool Function() cancelled) async {
    if (isDesktop && DesktopVpn.instance.holdsPort(net.proxyPort)) return;
    var problem = await _portProblem(net.proxyPort);
    // The port the user chose is kept when its holder can be closed (see [_freeProxyPort]); only then is another one taken.
    if (problem == 'busy' && isDesktop && await _freeProxyPort()) problem = await _portProblem(net.proxyPort);
    if (cancelled() || problem == null || (problem == 'busy' && !isDesktop)) return;
    final old = net.proxyPort;
    final random = Random();
    for (var i = 0; i < 60; i++) {
      final port = 20000 + random.nextInt(28000);
      if (port == net.lanPort || await _portProblem(port) != null) continue;
      net.proxyPort = port;
      _saveSettings();
      _notice(problem == 'forbidden' ? 'proxyPortMoved' : 'proxyPortBusy', {'old': old, 'port': port});
      return;
    }
  }

  /// True while the port for the other devices of the network cannot be listened on: the connection is then made without it,
  /// instead of failing.
  bool _lanOff = false;
  int? _lanTold;

  /// The settings as this connection can have them (see [_lanOff]).
  NetOptions get _netNow => _lanOff
      ? (NetOptions()
        ..load(net.toJson())
        ..shareLan = false)
      : net;

  /// Looks whether the port for the other devices of the network is free, and tells the user (once for a port) when it is not.
  Future<void> _checkLan() async {
    _lanOff = false;
    if (!net.shareLan || net.lanPassword.isEmpty || net.lanPort == net.proxyPort) return;
    // (Held by Kumo itself, for the proxy that is kept running.)
    if (standbyUp || (isDesktop && DesktopVpn.instance.holdsPort(net.lanPort))) return;
    // The core of the last connection may hold it for a moment yet.
    final until = DateTime.now().add(Duration(milliseconds: isDesktop ? 800 : 3000));
    while (await _portProblem(net.lanPort, everywhere: true) != null) {
      if (DateTime.now().isAfter(until)) {
        _lanOff = true;
        if (_lanTold != net.lanPort) _notice('lanPortBusy', {'port': net.lanPort});
        _lanTold = net.lanPort;
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    _lanTold = null;
  }

  /// Set when another program holds the proxy port and the user is asked whether to close it: the home screen shows the question
  /// and answers [PortConflict.answer].
  final portConflict = ValueNotifier<PortConflict?>(null);

  /// Frees the proxy port the user chose, on a computer: a Kumo core left over from before (or the always-on proxy) is stopped; another
  /// program is closed only when the user agrees. True when the port is free now.
  Future<bool> _freeProxyPort() async {
    final port = net.proxyPort;
    final owner = await portOwner(port);
    if (owner == null) return false;
    Future<bool> freed() async {
      for (var i = 0; i < 30; i++) {
        if (await _portProblem(port) == null) return true;
        await Future.delayed(const Duration(milliseconds: 100));
      }
      return false;
    }

    if (isKumoProgram(owner.name)) {
      // (The always-on proxy of this app is stopped the proper way first, then the program if it is still there.)
      await VpnChannel.stopStandby();
      if (await freed()) return true;
      log('Port $port: stopping ${owner.name} (${owner.pid})', tag: LogTag.connection);
      return await closePortOwner(owner) && await freed();
    }
    if (!closablePortOwner(owner)) return false;
    final ask = PortConflict(port, owner.name, owner.pid);
    portConflict.value = ask;
    final agreed = await ask.answer.future.timeout(const Duration(seconds: 90), onTimeout: () => false);
    if (identical(portConflict.value, ask)) portConflict.value = null;
    if (!agreed) return false;
    log('Port $port: closing ${owner.name} (${owner.pid}), as the user agreed', tag: LogTag.connection);
    if (await closePortOwner(owner) && await freed()) {
      _notice('proxyPortFreed', {'name': owner.name, 'port': port});
      return true;
    }
    return false;
  }

  Future<int> _freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return port;
  }

  /// The AmneziaWG servers of a group that kumo-awg carries (a computer's automatic group), in the order of the group; none
  /// for one server alone (that one has the helper to itself, as an Xray one does).
  List<ProxyConfig> _awgGroupOf(List<ProxyConfig> chosen) =>
      chosen.length > 1 ? [for (final c in chosen) if (c.viaAwgHelper) c] : const [];

  /// A port for a helper that takes [count] ports (one for [count] 0 and 1).
  Future<int> _helperPort(int count) async {
    final n = count < 1 ? 1 : count;
    final random = Random();
    // A port that can be listened on right now, and not one drawn blindly: a random one was often held by another program or kept by
    // the system (Windows reserves ranges), and the helper then failed to start on it.
    for (var i = 0; i < 40; i++) {
      final base = 30000 + random.nextInt(30000 - n);
      var free = true;
      for (var k = 0; k < n && free; k++) {
        free = await _portProblem(base + k) == null;
      }
      if (free) return base;
    }
    return 30000 + random.nextInt(30000 - n);
  }

  XrayAuth _newXrayAuth() => (user: 'k${_randomSecret().substring(0, 8)}', pass: _randomSecret());

  String _randomSecret() {
    final r = Random.secure();
    return List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join();
  }

  // ---------------------------------------------------------------- failover

  Timer? _watch;

  /// The names of the servers in the automatic group, in the order the core knows them (server-0 ...),
  /// and the one the group uses now (asked from the core), so that the usage is filed under the
  /// server that carried it.
  List<String> _groupNames = const [];
  String? _activeName;

  Future<void> _refreshActive() async {
    if (!connected || selected != null || _groupNames.length < 2) {
      _activeName = null;
      return;
    }
    final j = await api?.get('/proxies/proxy');
    final now = j is Map ? '${j['now']}' : '';
    final m = RegExp(r'^server-(\d+)$').firstMatch(now);
    final i = m == null ? -1 : int.parse(m[1]!);
    _activeName = i >= 0 && i < _groupNames.length ? _groupNames[i] : null;
  }
  var _misses = 0;
  var _healthDown = 0;
  var _failingOver = false;
  var _probing = false;

  /// In automatic mode only: checks that traffic still flows. After two failures in a row it
  /// moves to the best other server. A server the user picked is never switched.
  Future<void> _healthTick() async {
    if (!connected || !net.failover || _failingOver || _preparing || _probing) return;
    if (selected != null) return;
    // Data that came in since the last check already proves the server works; a probe on top of
    // it would only keep the radio busy.
    final received = traffic.value.downTotal;
    final flowing = received - _healthDown > 2048;
    _healthDown = received;
    if (flowing) {
      _misses = 0;
      return;
    }
    _probing = true;
    final int ms;
    try {
      ms = await tunnelDelay(
          socksPort: _xrayPort,
          socksAuth: _xrayAuth,
          proxyPort: net.tun ? null : net.proxyPort,
          // Longer on a slow network, and never shorter than a few times what this connection measured:
          // a server that only needs longer must not be given up.
          timeout: healthTimeout(liveDelay));
    } finally {
      _probing = false;
    }
    if (!connected) return;
    if (ms >= 0) {
      _misses = 0;
      return;
    }
    if (++_misses < 2) return;
    _misses = 0;
    // The server the core really uses, when it is known: the best by the pings may be another one.
    final active = _activeName;
    final current = (active == null ? null : all.where((c) => c.name == active).firstOrNull) ?? autoPick;
    if (current == null) return;
    current.latencyMs = -1;
    final next = autoPick;
    if (next == null) return;
    _failingOver = true;
    log('Server ${current.name} stopped answering, switching to ${next.name}');
    _forcedReason = (key: 'reasonServer', args: {'name': current.name});
    _save();
    notifyListeners();
    try {
      await _reconnect();
    } finally {
      _failingOver = false;
    }
  }

  /// The local proxy port that tools must use to go through the VPN: set while connected
  /// without the tunnel, null otherwise (the tunnel already carries everything).
  int? get localProxyPort => connected && !net.tun ? net.proxyPort : null;

  /// Tests every server of every list, one list after the other.
  Future<void> pingAll({required bool real}) async {
    if (real && !_real) return;
    _pingAllStopped = false;
    for (final g in List.of(groups)) {
      if (_pingAllStopped) break;
      if (g.configs.isEmpty) continue;
      await ping(g, real: real);
    }
  }

  bool _pingAllStopped = false;

  /// Whether any list is being tested now.
  bool get anyTesting => tests.values.any((t) => t.running);

  // The servers of each running test and the ones whose result is in.
  final _pingRuns = <String, ({List<ProxyConfig> list, Set<ProxyConfig> done})>{};

  /// Stops the test of one list; the results so far stay. With [removeUntested] the servers that
  /// were not tested yet are deleted from the list (they stay by default).
  void cancelPing(ServerGroup g, {bool removeUntested = false}) {
    final run = _pingRuns[g.id];
    _begin('ping-${g.id}');
    tests[g.id]?.running = false;
    if (removeUntested && run != null) {
      final untested = run.list.where((c) => !run.done.contains(c)).toSet();
      g.configs.removeWhere(untested.contains);
      if (selected != null && untested.contains(selected)) selected = null;
      log('Removed ${untested.length} servers that were not tested from ${_title(g)}');
      _save();
    }
    notifyListeners();
  }

  /// Stops every test that is running, and the ones of a test-all that have not started.
  void cancelAllPings({bool removeUntested = false}) {
    _pingAllStopped = true;
    for (final g in groups) {
      if (tests[g.id]?.running ?? false) cancelPing(g, removeUntested: removeUntested);
    }
  }

  /// Forgets all ping results.
  void clearTestResults() {
    // (A test that runs would write its results after this.)
    cancelAllPings();
    for (final c in _everyConfig) {
      c.latencyMs = null;
      c.domesticOnly = false;
    }
    tests.clear();
    _save();
    notifyListeners();
  }

  /// Downloads every subscription again.
  Future<void> updateAllSubscriptions() async {
    for (final g in List.of(subscriptions)) {
      await refreshSubscription(g);
    }
  }

  /// Applies changed network options to a running connection.
  Future<void> reconnectIfConnected() async {
    if (connected) await _reconnect();
  }

  /// Asks a public service which address and country it sees (through the tunnel or the local
  /// proxy when connected). Returns null when the request fails.
  Future<({String ip, String country, String? webrtc})?> checkLeak() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    if (connected && !net.tun) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:${net.proxyPort}';
    }
    try {
      final req = await client
          .getUrl(Uri.parse('https://www.cloudflare.com/cdn-cgi/trace'))
          .timeout(const Duration(seconds: 10));
      final res = await req.close().timeout(const Duration(seconds: 10));
      final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
      final map = {
        for (final l in body.split('\n'))
          if (l.contains('=')) l.split('=').first: l.substring(l.indexOf('=') + 1),
      };
      // The address a browser's WebRTC would show: a UDP request does not use the local proxy,
      // so with the tunnel off it shows the network's own address.
      final webrtc = await stunAddress();
      return (ip: map['ip'] ?? '?', country: map['loc'] ?? '?', webrtc: webrtc);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  // ---------------------------------------------------------------- backup

  /// The text of a backup file holding the servers, subscriptions and settings.
  Future<String> exportBackup(String password) async {
    // What was just changed may still be waiting to be written.
    await flushStore();
    await flushUsage();
    final payload = jsonEncode({
      'servers': await VpnChannel.readFile(_storeFile) ?? '{}',
      'settings': await VpnChannel.readFile(_settingsFile) ?? '{}',
      'usage': await VpnChannel.readFile(_usageFile),
    });
    return sealBackup(payload, password);
  }

  /// Restores a backup. Returns false when the password is wrong or the file is damaged.
  Future<bool> importBackup(String text, String password) async {
    final payload = await openBackup(text, password);
    if (payload == null) return false;
    try {
      final j = jsonDecode(payload) as Map<String, dynamic>;
      final servers = j['servers'] as String;
      final settings = j['settings'] as String;
      final usage = j['usage'];
      // Look before writing anything: each part must be what this app saves, or the files in
      // place stay as they are.
      if (jsonDecode(servers) is! Map || jsonDecode(settings) is! Map) return false;
      if (usage is String && jsonDecode(usage) is! Map) return false;
      // A save that is waiting would write the old lists over the restored ones.
      _saveTimer?.cancel();
      await _store(_storeFile, servers, locked: _storeLocked);
      await _store(_settingsFile, settings, locked: _settingsLocked);
      _storeLocked = _settingsLocked = false;
      if (usage is String) {
        await VpnChannel.writeFile(_usageFile, usage);
      }
      collector.configs.clear();
      manual.configs.clear();
      cleanGroup.configs.clear();
      vpnGateGroup.configs.clear();
      subscriptions.clear();
      selected = null;
      // The restored numbers replace the current ones, they are not added to them.
      dayUsage.clear();
      serverUsage.clear();
      publicUsage[0] = publicUsage[1] = 0;
      warpUsage[0] = warpUsage[1] = 0;
      mozillaUsage[0] = mozillaUsage[1] = 0;
      peakDown = peakUp = 0;
      await _loadSettings();
      await _loadServers();
      await _loadUsage();
      delayTestUrl = delayUrl;
      // What the settings drive outside this object.
      VpnChannel.scheduleSubUpdates(autoUpdateSubs).catchError((_) {});
      VpnChannel.setIdleNotification(idleNotification);
      _syncStandby();
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------- sync with another device

  /// The text that goes to another device (see device_sync.dart): the user's own lists of servers, clean IPs and
  /// subscriptions, and with [settings] the settings that are safe to carry (how the app looks and behaves).
  Future<String> syncPayload({required bool settings}) async {
    // What is in memory goes to the file first, and is read from there: the file is what the lists are.
    await _writeServers();
    final text = await VpnChannel.readFile(_storeFile) ?? '{}';
    final servers = jsonDecode(text);
    return buildSyncPayload(servers is Map ? Map<String, dynamic>.from(servers) : <String, dynamic>{},
        settings ? _settingsMap() : null);
  }

  /// Takes what another device sent. By default what is there is kept and what is new is added ([replace] false);
  /// with [replace] the lists become those of the other device. Settings come only when [settings] is true, and only
  /// the ones of [syncSettingsKeys]. Null when [text] is not a payload.
  Future<({int servers, int subscriptions})?> applySync(String text,
      {required bool replace, required bool settings}) async {
    final payload = readSyncPayload(text);
    final preview = previewSyncPayload(text);
    if (payload == null || preview == null) return null;
    try {
      final incoming = Map<String, dynamic>.from(payload['servers'] as Map);
      await _writeServers();
      final raw = jsonDecode(await VpnChannel.readFile(_storeFile) ?? '{}');
      final current = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
      final Map<String, dynamic> result;
      var servers = preview.servers + preview.cleanIps;
      var subs = preview.subscriptions.length;
      if (replace) {
        result = replaceSyncServers(current, incoming);
      } else {
        final m = mergeSyncServers(current, incoming);
        result = m.merged;
        servers = m.servers;
        subs = m.subscriptions;
      }
      await _store(_storeFile, jsonEncode(result), locked: _storeLocked);
      _storeLocked = false;
      collector.configs.clear();
      manual.configs.clear();
      cleanGroup.configs.clear();
      vpnGateGroup.configs.clear();
      subscriptions.clear();
      selected = null;
      await _loadServers();
      if (settings && payload['settings'] is Map) {
        final incomingSettings = pickSyncSettings(Map<String, dynamic>.from(payload['settings'] as Map));
        await _store(_settingsFile, jsonEncode({..._settingsMap(), ...incomingSettings}), locked: _settingsLocked);
        _settingsLocked = false;
        await _loadSettings();
        delayTestUrl = delayUrl;
        VpnChannel.scheduleSubUpdates(autoUpdateSubs).catchError((_) {});
        VpnChannel.setIdleNotification(idleNotification);
      }
      _syncStandby();
      notifyListeners();
      return (servers: servers, subscriptions: subs);
    } catch (_) {
      return null;
    }
  }
}

/// What [AppState.removeConfigs] took out of where.
typedef RemovedConfig = ({ServerGroup group, ProxyConfig config, int index, bool wasSelected});

/// A short key for the ping of a link in the saved servers: 32 bits of FNV-1a of the link, in hex. Two
/// links with the same key would only share a ping that is measured again at the next test.
String pingKey(String link) {
  var h = 0x811c9dc5;
  for (final unit in link.codeUnits) {
    h = ((h ^ unit) * 0x01000193) & 0xFFFFFFFF;
  }
  return h.toRadixString(16).padLeft(8, '0');
}

/// [parseLinks], on another isolate when there are many links (a few hundred take long enough to stop the
/// screen for a moment at the start of the app). The same on the spot when they are few, or when the
/// result cannot be handed back.
Future<List<ProxyConfig>> parseLinksOff(List<String> links, {bool secure = false}) async {
  if (links.length < 300) return parseLinks(links, secure: secure);
  try {
    return await Isolate.run(() => parseLinks(links, secure: secure));
  } catch (_) {
    return parseLinks(links, secure: secure);
  }
}

/// The servers one core can be moved between while it runs (see core/live_switch.dart): the one it was started on first.
class _LivePool {
  _LivePool(this.servers, this.plans, this.routing);

  final List<ProxyConfig> servers;

  /// The chain each of them was given.
  final List<ChainPlan> plans;
  final ProviderRouting? routing;

  /// Told apart from the servers of every other connection (see `spareMark` of buildSingBoxConfig).
  final String mark = '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-';

  List<ProxyConfig> get spares => servers.sublist(1);
  List<ChainPlan> get sparePlans => plans.sublist(1);

  String tagOf(int i) => 'server-$mark$i';

  /// The server in use.
  late String tag = tagOf(0);

  /// What the core was started with, and what the phone starts the kept proxy with after the tunnel.
  String config = '';
  String? standbyConfig;
}
