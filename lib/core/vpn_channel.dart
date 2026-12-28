import 'dart:convert' show jsonDecode;

import 'package:flutter/services.dart';

import 'core_failure.dart' show explainCoreFailure;
import 'freesocks_script.dart' show freeSocksScriptFor;
import 'desktop_vpn.dart';
import 'xray_delay.dart';
import 'platform.dart';

enum VpnStatus { stopped, starting, started, stopping, error }

class VpnState {
  const VpnState(this.status, [this.error, this.standby = false]);
  final VpnStatus status;
  final String? error;

  /// Android: only the local proxy is running (the tunnel is off).
  final bool standby;
}

/// Live speed and totals since the connection started, in bytes.
class Traffic {
  const Traffic(this.up, this.down, this.upTotal, this.downTotal);
  static const zero = Traffic(0, 0, 0, 0);
  final int up, down, upTotal, downTotal;
}

/// Bridge to the native sing-box VPN: the Android service (see BoxVpnService.kt), or the
/// child process managed by [DesktopVpn] on Windows.
class VpnChannel {
  static const _control = MethodChannel('kumo/control');
  static const _events = EventChannel('kumo/status');

  static const _traffic = EventChannel('kumo/traffic');

  static final bool _win = isDesktop;

  static Stream<Traffic> get traffic => _win
      ? DesktopVpn.instance.traffic
      : _traffic.receiveBroadcastStream().map((e) {
        final l = (e as List).map((v) => (v as num).toInt()).toList();
        return Traffic(l[0], l[1], l[2], l[3]);
      });

  static Stream<VpnState> get states => _win
      ? DesktopVpn.instance.states
      : _events.receiveBroadcastStream().map((e) {
        final m = Map<String, dynamic>.from(e as Map);
        final error = m['error'] as String?;
        return VpnState(
          VpnStatus.values.firstWhere((s) => s.name == m['status'],
              orElse: () => VpnStatus.stopped),
          error == null ? null : explainCoreFailure(error),
          m['standby'] == true,
        );
      });

  /// Shows the system VPN consent dialog if needed. Returns false when refused.
  static Future<bool> prepare() async => _win
      ? true
      : (await _control.invokeMethod<bool>('prepare')) ?? false;

  /// [serverNames] are the display names of the servers in [configJson], in order
  /// (the notification uses them to show the server that is in use).
  ///
  /// [xrayConfig] (with the SOCKS [xrayPort] sing-box connects to) starts the Xray process
  /// that XHTTP servers need. [leadConfigs] start the other helpers on [leadPorts], nearer you in a chain than the
  /// first, nearest first (see ChainPlan.leads).
  static Future<void> start(
    String configJson, {
    List<String> serverNames = const [],
    String? xrayConfig,
    int? xrayPort,
    List<String> leadConfigs = const [],
    List<int> leadPorts = const [],
    bool showSpeed = true,
    bool showVolume = false,
    bool showName = true,
    int? apiPort,
    String? apiSecret,
    int? systemProxyPort,
    bool killSwitch = false,
    bool keepStandby = false,
    String? standbyConfig,
    String? standbyXrayConfig,
    int? proxyPort,
    bool holdProxy = false,
    List<String> directPrograms = const [],
  }) =>
      _win
      ? DesktopVpn.instance.start(configJson,
          directPrograms: directPrograms,
          holdProxy: holdProxy,
          xrayConfig: xrayConfig,
          xrayPort: xrayPort,
          leadConfigs: leadConfigs,
          leadPorts: leadPorts,
          apiPort: apiPort ?? 9090,
          apiSecret: apiSecret,
          systemProxyPort: systemProxyPort,
          killSwitch: killSwitch,
          keepStandby: keepStandby)
      : _control.invokeMethod('start', {
        'config': configJson,
        'names': serverNames,
        'xrayConfig': xrayConfig,
        'showSpeed': showSpeed,
        'showVolume': showVolume,
        'showName': showName,
        'killSwitch': killSwitch,
        'standbyConfig': standbyConfig,
        'standbyXrayConfig': standbyXrayConfig,
        'xrayPort': xrayPort,
        'leadConfigs': leadConfigs,
        'leadPorts': leadPorts,
        'proxyPort': proxyPort,
      });

  /// Android: a connection carried by the OpenVPN program (see OvpnVpnService.kt). [config] is the
  /// configuration Kumo wrote from the user's file; the login goes with the request and is not saved.
  /// [include] / [exclude] are the apps that go through it / stay out of it.
  ///
  /// With [upstreamConfig] (the servers before it in a chain) the service first starts that program (Xray, or kumo-dns) on
  /// [upstreamPort] and has OpenVPN go through it, with the login [upstreamUser] / [upstreamPass].
  static Future<void> startOpenVpn({
    required String config,
    String? upstreamConfig,
    int? upstreamPort,
    String? upstreamUser,
    String? upstreamPass,
    String? username,
    String? password,
    String? keyPassword,
    String name = '',
    bool showSpeed = true,
    bool showVolume = false,
    bool showName = true,
    bool killSwitch = false,
    List<String> include = const [],
    List<String> exclude = const [],
  }) =>
      _control.invokeMethod('startOpenVpn', {
        'config': config,
        'upstreamConfig': upstreamConfig,
        'upstreamPort': upstreamPort,
        'upstreamUser': upstreamUser,
        'upstreamPass': upstreamPass,
        'username': username,
        'password': password,
        'keyPassword': keyPassword,
        'name': name,
        'showSpeed': showSpeed,
        'showVolume': showVolume,
        'showName': showName,
        'killSwitch': killSwitch,
        'include': include,
        'exclude': exclude,
      });

  /// Real delay in ms: fetches [url] through a temporary core built from [configJson]
  /// (which must hold an outbound tagged `proxy`). -1 when it fails.
  static Future<int> delay(String configJson, String url,
          {int timeoutMs = 8000}) async =>
      _win
          ? DesktopVpn.instance.delay(configJson, url, timeoutMs)
          : (await _control.invokeMethod<int>(
          'delay', {'config': configJson, 'url': url, 'timeout': timeoutMs})) ??
      -1;

  /// How fast data goes through the server of [configJson], in Mbit/s: a download from [url], or an upload of
  /// [bytes] to it. -1 on failure, -2 when skipped because the tunnel is being started or stopped.
  static Future<double> speed(String configJson, String url,
          {required bool upload, int bytes = 4000000, int timeoutMs = 30000}) async =>
      _win
          ? DesktopVpn.instance.speed(configJson, url, upload: upload, bytes: bytes, timeoutMs: timeoutMs)
          : (await _control.invokeMethod<double>(
                  'speed', {'config': configJson, 'url': url, 'upload': upload, 'size': bytes, 'timeout': timeoutMs})) ??
              -1;

  /// The safety check of a server: fetches the addresses of [requestsJson] (a JSON list of `{"url": ...}`)
  /// through a temporary core built from [configJson] and answers a JSON list of what came, one for each (see
  /// config_inspector.dart). Null when it was skipped (the tunnel is being started or stopped), and an empty
  /// text when it failed.
  static Future<String?> inspect(String configJson, String requestsJson, {int timeoutMs = 25000}) async =>
      _win
          ? DesktopVpn.instance.inspect(configJson, requestsJson, timeoutMs)
          : _control
              .invokeMethod<String>('inspect', {'config': configJson, 'requests': requestsJson, 'timeout': timeoutMs})
              .timeout(Duration(milliseconds: timeoutMs + 15000), onTimeout: () => '');

  /// Real delay of a server only Xray can carry, -1 on failure (see [runXrayDelay]).
  static Future<int> xrayDelay(String Function(int port) config, String url,
      {int timeoutMs = 8000, bool awg = false, bool dns = false}) async {
    final dir = await dataDir();
    if (_win) {
      return runXrayDelay(
          exe: awg ? DesktopVpn.instance.awgExecutable : (dns ? DesktopVpn.instance.dnsExecutable : DesktopVpn.instance.xrayExecutable),
          dataDir: dir,
          config: config,
          url: url,
          timeoutMs: timeoutMs,
          spawn: DesktopVpn.instance.spawnQuiet);
    }
    final exe = await _control.invokeMethod<String>('xrayPath', {'helper': dns ? 'dns' : 'xray'});
    if (exe == null) return -1;
    return runXrayDelay(
        exe: exe, dataDir: dir, config: config, url: url, timeoutMs: timeoutMs, resolveNames: true);
  }

  /// Desktop: keeps the local proxy running while the VPN is off (see [DesktopVpn.startStandby]).
  static Future<bool> startStandby(String configJson,
          {String? xrayConfig, int? xrayPort, required int apiPort, String? apiSecret, int? proxyPort}) =>
      _win
          ? DesktopVpn.instance.startStandby(configJson,
              xrayConfig: xrayConfig, xrayPort: xrayPort, apiPort: apiPort, apiSecret: apiSecret, holdProxy: true)
          : _control
              .invokeMethod<bool>('startStandby', {
                'config': configJson,
                'xrayConfig': xrayConfig,
                'xrayPort': xrayPort,
                'proxyPort': proxyPort,
              })
              .then((v) => v ?? false);

  /// Desktop: the standby core becomes the connection (false when it is not running).
  static Future<bool> adoptStandby({required int systemProxyPort}) => _win
      ? DesktopVpn.instance.adoptStandby(systemProxyPort: systemProxyPort)
      : Future.value(false);

  /// Desktop: the proxy is not kept any more, so the app gives its proxy ports back.
  static Future<void> releaseProxy() async {
    if (_win) await DesktopVpn.instance.releaseProxy();
  }

  static Future<void> stopStandby() async {
    if (_win) {
      await DesktopVpn.instance.stopStandby();
    } else {
      await _control.invokeMethod('stopStandby');
    }
  }

  static Future<void> stop() =>
      _win ? DesktopVpn.instance.stop() : _control.invokeMethod('stop');

  /// Writes the JSON rule-set [source] as a binary one at [output] with the core's own compiler
  /// (desktop: the core program; Android: libbox). False when it could not.
  static Future<bool> compileRuleSet(String source, String output) async {
    if (_win) return DesktopVpn.instance.compileRuleSet(source, output);
    try {
      return await _control.invokeMethod<bool>('compileRuleSet', {'source': source, 'output': output}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: the state the VPN service holds now (null on the desktop, or when it cannot be asked).
  /// The screen uses it when an expected change of state never arrived.
  static Future<VpnStatus?> currentStatus() async {
    if (_win) return null;
    try {
      final m = await _control.invokeMethod<Map<Object?, Object?>>('status');
      final s = m?['status'];
      return VpnStatus.values.where((v) => v.name == s).firstOrNull;
    } catch (_) {
      return null;
    }
  }

  /// Turns the background subscription download job on or off.
  static Future<void> scheduleSubUpdates(bool enabled) async =>
      _win ? null : _control.invokeMethod('scheduleSubUpdates', {'enabled': enabled});

  /// Android: the sleep timer ([stopAtMs], epoch ms, 0 = none) and the daily data cap ([capLeftBytes] left for
  /// today, < 0 = none) of the connection that runs. The VPN service holds them, so they work with the screen
  /// closed. The desktop keeps its own in the app.
  static Future<void> setLimits({required int stopAtMs, required int capLeftBytes}) async {
    if (_win) return;
    try {
      await _control.invokeMethod('setLimits', {'stopAt': stopAtMs, 'capLeft': capLeftBytes});
    } catch (_) {}
  }

  /// Android: the connection that runs was moved to the server [name] (see live_switch.dart). The notification shows it, and
  /// [config] is what the tile and the Reconnect button start from now on, [standbyConfig] the proxy kept up after the tunnel.
  static Future<void> serverSwitched(String name, String config, {String? standbyConfig}) async {
    if (_win) return;
    try {
      await _control.invokeMethod('serverSwitched', {'name': name, 'config': config, 'standbyConfig': standbyConfig});
    } catch (_) {}
  }

  /// Android: lets the phone warn about a subscription that is nearly out of data or time.
  static Future<void> checkUsage(
      String id, String name, int used, int total, int expire) async {
    if (_win) return;
    try {
      await _control.invokeMethod('usageCheck', {
        'id': id,
        'name': name,
        'used': used,
        'total': total,
        'expire': expire,
      });
    } catch (_) {}
  }

  /// Android: shows or removes the "not connected" notification (it is only shown while the VPN is off).
  /// Android: the server the widgets show while disconnected and the delay measured through the connection.
  static Future<void> widgetInfo({String? name, int? ping}) async {
    if (_win) return;
    try {
      await _control.invokeMethod('widgetInfo', {'name': name, 'ping': ping});
    } catch (_) {}
  }

  static Future<void> setIdleNotification(bool enabled) async {
    if (_win) return;
    try {
      await _control.invokeMethod('idleNotification', {'enabled': enabled});
    } catch (_) {}
  }

  /// Whether Android already lets the app run without battery restrictions.
  static Future<bool> batteryUnrestricted() async => _win
      ? true
      : (await _control.invokeMethod<bool>('batteryUnrestricted')) ?? true;

  /// Shows the system dialog that lifts the battery restriction.
  static Future<void> requestBatteryExemption() async =>
      _win ? null : _control.invokeMethod('requestBatteryExemption');

  /// Reads a small text file from the app's private storage, null if missing.
  static Future<String?> readFile(String name) => _win
      ? DesktopVpn.instance.readFile(name)
      : _control.invokeMethod<String>('readFile', {'name': name});

  /// What the core wrote when it ended the app the last time (Android, where the core runs inside the app), or
  /// null. See [clearCoreCrash].
  static Future<String?> coreCrash() async {
    if (_win) return null;
    try {
      return await _control.invokeMethod<String>('coreCrash');
    } catch (_) {
      return null;
    }
  }

  /// What the core of the connection said since the last call: lines of `time in ms|level|text`, the oldest first
  /// (the level as sing-box counts it: 2 error, 3 warning, 4 info, 5 debug). They are forgotten once taken.
  static Future<List<String>> takeCoreLog() async {
    if (_win) return DesktopVpn.instance.takeCoreLog();
    try {
      return await _control.invokeListMethod<String>('takeCoreLog') ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// The error the last test core ended with (Android), or null.
  static Future<String?> lastDelayError() async {
    if (_win) return null;
    try {
      return await _control.invokeMethod<String>('lastDelayError');
    } catch (_) {
      return null;
    }
  }

  /// Forgets what [coreCrash] gave, once it has been shown.
  static Future<void> clearCoreCrash() async {
    if (_win) return;
    try {
      await _control.invokeMethod('clearCoreCrash');
    } catch (_) {}
  }

  static Future<void> writeFile(String name, String content) async {
    if (erased) return;
    await (_win
        ? DesktopVpn.instance.writeFile(name, content)
        : _control.invokeMethod<void>('writeFile', {'name': name, 'content': content}));
  }

  /// Everything was erased (see AppState.eraseEverything): nothing is written any more, whoever asks, so that a save that was
  /// waiting does not bring data back.
  static bool erased = false;

  /// Renames a damaged or unreadable file to `<name>.broken`, so a fresh one can be written
  /// without losing it.
  static Future<void> moveAside(String name) => _win
      ? DesktopVpn.instance.moveAside(name)
      : _control.invokeMethod('moveAside', {'name': name});

  /// Android: the usage the VPN service counted while the app's screen was closed (JSON), handed
  /// over once. Null when there is none.
  /// Android: the link, text or file another app opened with Kumo, handed over once (null when none).
  static Future<String?> takeExternal() =>
      _win ? Future.value(null) : _control.invokeMethod<String>('takeExternal');

  /// Android: called when another app opens something with Kumo while it runs.
  static void onExternal(void Function() callback) {
    if (_win) return;
    _control.setMethodCallHandler((call) async {
      if (call.method == 'external') callback();
      return null;
    });
  }

  static Future<String?> takeUsage() =>
      _win ? Future.value(null) : _control.invokeMethod<String>('takeUsage');

  static Future<void> deleteFile(String name) => _win
      ? DesktopVpn.instance.deleteFile(name)
      : _control.invokeMethod('deleteFile', {'name': name});

  /// Android: opens the system VPN settings, where Always-on VPN and blocking can be set.
  static Future<void> openVpnSettings() async {
    if (!_win) await _control.invokeMethod('vpnSettings');
  }

  /// The app's private folder (rule sets and other downloaded files live there).
  static Future<String> dataDir() async => _win
      ? DesktopVpn.instance.dataDir
      : (await _control.invokeMethod<String>('filesDir'))!;

  /// Apps that can be chosen for per-app routing: installed apps on Android, running
  /// programs on Windows.
  static Future<List<AppEntry>> listApps() async {
    if (_win) return DesktopVpn.instance.runningProcesses();
    final raw = await _control.invokeListMethod<Map>('apps') ?? const [];
    return [
      for (final m in raw) AppEntry('${m['id']}', '${m['label']}'),
    ];
  }

  /// Android: the CPU types of this phone, best first (arm64-v8a, armeabi-v7a, ...).
  static Future<List<String>> abis() async {
    if (_win) return const [];
    try {
      return (await _control.invokeListMethod<String>('abis')) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// Android: whether this is a television, used with a remote control.
  static Future<bool> isTelevision() async {
    if (_win) return false;
    try {
      return (await _control.invokeMethod<bool>('isTv')) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: whether Kumo is allowed to install apps.
  static Future<bool> canInstallApk() async {
    try {
      return await _control.invokeMethod<bool>('canInstall') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: opens the system screen where the user allows Kumo to install apps.
  static Future<void> allowInstallApk() async {
    try {
      await _control.invokeMethod<bool>('allowInstall');
    } catch (_) {}
  }

  /// Android: opens the installer for a downloaded APK. Returns ok, permission (the user must
  /// first allow installs from Kumo) or failed.
  static Future<String> installApk(String path) async {
    try {
      return await _control.invokeMethod<String>('installApk', {'path': path}) ?? 'failed';
    } catch (_) {
      return 'failed';
    }
  }

  /// Android: opens a link in the app that handles it. False when no app does.
  static Future<bool> openUrl(String url) async {
    if (_win) return false;
    try {
      return await _control.invokeMethod<bool>('openUrl', {'url': url}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: opens FreeSocks.org in a WebView driven by a script (see FreeSocksActivity.kt). [mode] `create` makes an account
  /// and its key in the chosen [method] (`websocket`, `reality`, `xhttp` or `privacy`) for the [country]; `login` signs in with the
  /// saved [account] number and switches the key to the method. [texts] are the messages shown above the page (title, human,
  /// working, done, error, failed). Answers a map with `url` (the subscription link), `account` (the number of the new account),
  /// `method` and `switched`, or null when the user closed the page with nothing done.
  static Future<Map<String, dynamic>?> freeSocksOpen({
    String mode = 'create',
    String method = 'websocket',
    String country = '',
    String account = '',
    Map<String, String> texts = const {},
  }) async {
    if (_win) return null;
    try {
      final raw = await _control.invokeMethod<String>('freeSocksOpen', {
        'mode': mode,
        'script': freeSocksScriptFor(mode: mode, method: method, country: country, account: account),
        for (final e in texts.entries) 't_${e.key}': e.value,
      });
      if (raw == null || raw.isEmpty) return null;
      final j = jsonDecode(raw);
      return j is Map<String, dynamic> ? j : null;
    } catch (_) {
      return null;
    }
  }

  /// Android: Mozilla's sign-in page in the system's WebView (see MozillaSignInActivity.kt). Answers a map with `status` (`ok`,
  /// `cancel` or `error`), `url` (what the page ended with) and, when [exchangeUrl] was given, `exchangeStatus` and
  /// `exchangeBody` (the answer of the token call the page made: 0 when it did not finish, -1 when none was made). Null where there is no such screen.
  static Future<Map<String, dynamic>?> mozillaSignIn({
    required String url,
    required String redirect,
    required String mode,
    required String state,
    required int proxyPort,
    required String title,
    required String close,
    String exchangeUrl = '',
    String exchangeBody = '',
  }) async {
    if (_win) return null;
    try {
      final r = await _control.invokeMethod<Map<Object?, Object?>>('mozillaSignIn', {
        'url': url,
        'redirect': redirect,
        'mode': mode,
        'state': state,
        'proxyPort': proxyPort,
        'title': title,
        'close': close,
        'exchangeUrl': exchangeUrl,
        'exchangeBody': exchangeBody,
      });
      return r?.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  /// Android: opens the account site's page in a hidden WebView (see MozillaFetchHost.kt) and waits until the edge's check of the
  /// client is passed. False when it was not (or where there is no WebView).
  static Future<bool> mozillaWebOpen(int proxyPort) async {
    if (_win) return false;
    try {
      return await _control.invokeMethod<bool>('mozillaWebOpen', {'proxyPort': proxyPort}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: one call to the account server made by that page. `status` 0 when it did not finish; null where there is no WebView.
  static Future<({int status, String body})?> mozillaWebFetch(
      String method, String url, Map<String, String> headers, String? body) async {
    if (_win) return null;
    try {
      final r = await _control.invokeMethod<Map<Object?, Object?>>(
          'mozillaWebFetch', {'method': method, 'url': url, 'headers': headers, 'body': body});
      if (r == null) return null;
      final status = r['status'];
      return (status: status is int ? status : 0, body: (r['body'] ?? '').toString());
    } catch (_) {
      return null;
    }
  }

  /// Android: closes that page and forgets its cookies and the proxy it went through.
  static Future<void> mozillaWebClose() async {
    if (_win) return;
    try {
      await _control.invokeMethod('mozillaWebClose');
    } catch (_) {}
  }

  /// Android: the name and icon of the app's card in the list of recent apps (an empty [name] puts Kumo's back).
  static Future<void> taskLook(String name, Uint8List? icon) async {
    if (_win) return;
    try {
      await _control.invokeMethod('taskLook', {'name': name, 'icon': icon});
    } catch (_) {}
  }

  /// Android: asks to put a shortcut named [label] with [icon] (PNG bytes) on the home screen. False when the
  /// launcher cannot take one.
  static Future<bool> pinShortcut(String label, Uint8List? icon) async {
    if (_win) return false;
    try {
      return await _control.invokeMethod<bool>('pinShortcut', {'label': label, 'icon': icon}) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Android: erases everything the app keeps, writes [keepSettings] (JSON) as the settings and ends the app.
  static Future<void> wipeApp(String keepSettings) async {
    try {
      await _control.invokeMethod('wipe', {'keep': keepSettings});
    } catch (_) {}
  }

  /// Android: the launcher icon of an installed app as PNG bytes, or null.
  static Future<Uint8List?> appIcon(String id) async {
    if (_win) return null;
    try {
      return await _control.invokeMethod<Uint8List>('appIcon', {'id': id});
    } catch (_) {
      return null;
    }
  }
}

/// An app in the per-app routing list: [id] is the package or process name.
class AppEntry {
  const AppEntry(this.id, this.label);
  final String id;
  final String label;
}
