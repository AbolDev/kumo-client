import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import 'app_log.dart' show coreLogLine;
import 'core_failure.dart' show explainCoreFailure, windowsExitHint, windowsOlderThan10;
import 'latency_tester.dart' show socksWarmDelay;
import 'probe_fetch.dart' show probeFetch;
import 'proxy_holder.dart';
import 'socks_get.dart' show socksSpeed;
import 'system_proxy.dart';
import 'usage/crash_hub.dart' show coreNotRunnableMark;
import 'vpn_channel.dart' show AppEntry, Traffic, VpnState, VpnStatus;
import 'win_autostart.dart';
import 'win_dpapi.dart';
import 'win_job.dart';
import 'win_tools.dart';

/// Whether a core's start failed because the tunnel adapter could not be made (Windows, wintun): "open interface
/// take too much time to finish" or "configure tun interface: (create adapter: ... | open existing adapter: ...)".
/// The words of the system's own error come in the language of Windows, so only the core's words are read.
/// "set ipv4 address: The object already exists" is the same: the adapter of the last tunnel still has the address.
bool isTunAdapterFailure(String text) =>
    text.contains('open interface take too much time') ||
    text.contains('set ipv4 address') ||
    (text.contains('configure tun interface') && text.contains('adapter'));

/// Whether the programs of Kumo run from an AppImage (a read-only FUSE mount in /tmp that root cannot enter).
bool runsFromAppImage(String exePath, Map<String, String> env) =>
    (env['APPIMAGE'] ?? '').isNotEmpty || exePath.startsWith('/tmp/.mount_');

/// Whether a core's start failed because the tunnel adapter would not take its IPv6 address ("configure tun interface:
/// set ipv6 address: Element not found", Windows with IPv6 turned off or a broken stack; "add address .../126: permission
/// denied", Linux with IPv6 turned off: the tunnel's IPv6 address is the one of 126 bits).
bool tunIpv6Failure(String text) =>
    text.contains('set ipv6 address') || (text.contains('/126: permission denied') && text.contains('add address'));

/// Whether this Linux has IPv6 turned off for new interfaces (or not at all): the tunnel cannot take an IPv6 address then.
bool linuxIpv6Off({String root = ''}) {
  try {
    final flag = File('$root/proc/sys/net/ipv6/conf/default/disable_ipv6');
    return !flag.existsSync() || flag.readAsStringSync().trim() == '1';
  } catch (_) {
    return false;
  }
}

/// Takes the IPv6 addresses out of the tunnel inbound of a sing-box configuration (the tunnel then lives on IPv4
/// alone). The other inbounds and every other setting stay as they are.
void dropTunIpv6(Map<String, dynamic> cfg) {
  final inbounds = cfg['inbounds'];
  if (inbounds is! List) return;
  for (final i in inbounds) {
    if (i is! Map || i['type'] != 'tun') continue;
    final address = i['address'];
    if (address is List) i['address'] = address.where((a) => !'$a'.contains(':')).toList();
    final routes = i['route_address'];
    if (routes is List) i['route_address'] = routes.where((a) => !'$a'.contains(':')).toList();
    final excluded = i['route_exclude_address'];
    if (excluded is List) i['route_exclude_address'] = excluded.where((a) => !'$a'.contains(':')).toList();
  }
}

/// Adds [text] to what a program wrote, keeping its last words: the line that says why it ended is the last one.
void keepLastWords(StringBuffer output, String text, {int max = 4000}) {
  output.write(text);
  if (output.length <= max * 2) return;
  final all = output.toString();
  output
    ..clear()
    ..write(all.substring(all.length - max));
}

/// How long a helper (Xray, kumo-dns ...) may take to open its port. The first start after the computer was turned on can take
/// long: the security program of Windows reads the whole program first.
const helperStartLimit = Duration(seconds: 20);

/// The text without the colour codes a core writes for a terminal (the "FATAL" of sing-box is red).
String stripAnsi(String text) => text.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '');

/// What to tell when the core did not answer on its control port: what it wrote, and when it wrote nothing,
/// whether it had stopped (with its exit code) or was still running and silent for [waited].
String coreStartMessage(String output,
    {int? exitCode, required bool exited, required int apiPort, required Duration waited, String name = 'sing-box'}) {
  final text = output.trim();
  if (text.isNotEmpty) return text;
  if (exited) {
    final hint = exitCode == null ? '' : windowsExitHint(exitCode);
    return '$name did not start: it stopped at once with no output (exit code ${exitCode ?? '?'}'
        '${hint.isEmpty ? '' : ': $hint'})';
  }
  return '$name did not start: it was running but its control port $apiPort did not answer in ${waited.inSeconds} s '
      '(a firewall or security program may hold it back)';
}

/// What to tell when Xray (or another helper) did not open its port: the same words as [coreStartMessage], led by the
/// words the reports of the app have always had ("xray failed to start") so that they can still be found.
String helperStartMessage(String output,
    {int? exitCode, required bool exited, required int port, required Duration waited, String name = 'xray'}) {
  final text = output.trim();
  if (text.isNotEmpty) return '$name failed to start: $text';
  return '$name failed to start: ${coreStartMessage('', exitCode: exitCode, exited: exited, apiPort: port, waited: waited, name: name)}';
}

/// What to tell when the system refused to run the core program. On Linux the packages give `kumo-core` to
/// the group "kumo" only (it holds the network capability), so a user outside that group gets "Permission
/// denied"; the way out is told instead of the bare error.
String coreSpawnProblem(ProcessException e, String exe) {
  final denied = e.errorCode == 13 || e.message.toLowerCase().contains('permission denied');
  if (!denied) return '${e.message} (${e.executable})';
  return '$coreNotRunnableMark ($exe: permission denied). The package gives it to the group "kumo": '
      'run  sudo usermod -aG kumo \$USER  and sign out and in again.';
}

/// The VPN on the desktop: the same sing-box core as on Android, run as a child process
/// (kumo-core, with its TUN device made by wintun.dll on Windows). Xray (kumo-xray) is started
/// next to it for the servers it carries. The tunnel needs administrator rights on Windows (the
/// app asks for them at launch); on Linux and macOS the app works as a local proxy (also set as
/// the system proxy) and starts the tunnel with a password prompt (pkexec / osascript), or with no
/// prompt where the core has been given the network capability by the package.
class DesktopVpn {
  DesktopVpn._();
  static final instance = DesktopVpn._();

  // Cores left over from a run that was killed would hold the tunnel and the ports.
  late final Future<void> _ready = _killStale().then((_) => _proxy.restore());

  /// The port the system proxy was pointed at, while it is set. It is cleared only after the setting
  /// was taken away again.
  int? _sysPort;
  late final SystemProxy _proxy = SystemProxy.forPlatform(dataDir);

  final _states = StreamController<VpnState>.broadcast();
  final _traffic = StreamController<Traffic>.broadcast();
  VpnState _state = const VpnState(VpnStatus.stopped);

  Process? _core;
  Process? _xray;

  /// The other helpers of a chain, nearer you than [_xray] (see ChainPlan.leads).
  List<Process> _leads = [];
  HttpClient? _stats;
  int _gen = 0;

  /// Linux / macOS: the tunnel runs as root through a small script; it stops when this file
  /// appears, when the app ends, or when the core ends.
  bool _elevated = false;
  Timer? _beat;

  Stream<VpnState> get states async* {
    yield _state;
    yield* _states.stream;
  }

  Stream<Traffic> get traffic => _traffic.stream;

  // ------------------------------------------------------------------ files

  static String get _sep => Platform.pathSeparator;

  static String get _exeDir => File(Platform.resolvedExecutable).parent.path;

  /// The folder the portable marker sits in: next to the program, or on macOS next to the
  /// `.app` (the program is Kumo.app/Contents/MacOS/Kumo).
  static String get _portableRoot {
    if (!Platform.isMacOS) return _exeDir;
    return File(Platform.resolvedExecutable).parent.parent.parent.parent.path;
  }

  /// The portable build has a file named `portable` next to the program: everything it saves then
  /// stays in a data folder beside it, so the folder can be moved or put on a USB drive.
  static final bool portable = File('$_portableRoot${_sep}portable').existsSync();

  /// Tests keep their files in a folder of their own instead of the user's.
  @visibleForTesting
  static String? dataDirOverride;

  String get dataDir {
    final override = dataDirOverride;
    if (override != null) return override;
    if (portable) {
      // Windows keeps the name it had from the start; the Linux bundle has its own `data` folder.
      return '$_portableRoot$_sep${Platform.isWindows ? 'data' : 'kumo-data'}';
    }
    final env = Platform.environment;
    if (Platform.isWindows) {
      return '${env['APPDATA'] ?? Directory.systemTemp.path}\\Kumo';
    }
    if (Platform.isMacOS) {
      return '${env['HOME'] ?? Directory.systemTemp.path}/Library/Application Support/Kumo';
    }
    final config = env['XDG_CONFIG_HOME'] ?? '${env['HOME'] ?? Directory.systemTemp.path}/.config';
    return '$config/Kumo';
  }

  /// The file name of a program that sits next to the app (kumo-core.exe on Windows).
  static String _program(String name) => Platform.isWindows ? '$name.exe' : name;

  String _exePath(String name) => '$_exeDir$_sep${_program(name)}';

  /// Servers, settings (proxy login) and cached subscriptions are kept encrypted for the Windows
  /// user. Not in the portable build, whose folder is meant to move to other computers.
  static bool _sealed(String name) => Platform.isWindows && !portable && _holdsSecret(name);

  /// The files that hold server credentials or the proxy login.
  static bool _holdsSecret(String name) =>
      name.startsWith('servers') || name.startsWith('settings') || name.startsWith('subcache/');

  /// The text of a file, null when there is none. Throws when the file is there but cannot be read
  /// (damaged, or encrypted for another Windows account): that is not the same as "no file", and
  /// the caller must not write over it as if it were new.
  Future<String?> readFile(String name) async {
    final f = File('$dataDir$_sep$name');
    if (!await f.exists()) return null;
    final text = await f.readAsString();
    // A file written by an older version is plain text; it is encrypted the next time it is saved.
    if (Platform.isWindows && WinDpapi.isSealed(text)) {
      final plain = WinDpapi.open(text);
      if (plain == null) throw FileSystemException('cannot decrypt', f.path);
      return plain;
    }
    return text;
  }

  /// Saves a file whole or not at all: the new text is written next to it and then moved over it,
  /// so a power cut or a kill in the middle cannot leave half a file. The last good copy of a
  /// JSON file stays as `<name>.bak`.
  Future<void> writeFile(String name, String content) {
    // Two saves of the same file at once would share the one `.tmp` file, and the second would find it already moved
    // ("Cannot rename file ... No such file or directory"): the saves of a file go one after the other.
    final before = _writing[name] ?? Future<void>.value();
    final done = before.catchError((Object _) {}).then((_) => _writeFileNow(name, content));
    _writing[name] = done.catchError((Object _) {});
    return done;
  }

  final _writing = <String, Future<void>>{};

  Future<void> _writeFileNow(String name, String content) async {
    final f = File('$dataDir$_sep$name');
    await f.parent.create(recursive: true);
    await _lockDown(dataDir, directory: true);
    final text = _sealed(name) ? (WinDpapi.seal(content) ?? content) : content;
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(text, flush: true);
    if (_holdsSecret(name)) await _lockDown(tmp.path);
    if (name.endsWith('.json') && await f.exists()) {
      try {
        jsonDecode(await readFile(name) ?? '');
        await f.copy('${f.path}.bak');
      } catch (_) {
        // the file in place is already damaged: the older .bak is the one worth keeping
      }
    }
    await tmp.rename(f.path);
  }

  /// Sets a damaged or unreadable file aside (`<name>.broken`) so a fresh one can be written
  /// without losing it.
  Future<void> moveAside(String name) async {
    final f = File('$dataDir$_sep$name');
    if (!await f.exists()) return;
    final target = File('${f.path}.broken');
    if (await target.exists()) await target.delete();
    await f.rename(target.path);
  }

  Future<void> deleteFile(String name) async {
    final f = File('$dataDir$_sep$name');
    if (await f.exists()) await f.delete();
  }

  /// Linux and macOS: the folder and the files in it belong to this user alone (they hold server
  /// credentials and the key of the local control API).
  static final _lockedDirs = <String>{};

  static Future<void> _lockDown(String path, {bool directory = false}) async {
    if (Platform.isWindows) return;
    if (directory && !_lockedDirs.add(path)) return;
    try {
      await Process.run('chmod', [directory ? '700' : '600', path]);
    } catch (_) {}
  }

  // ------------------------------------------------------------------ helpers

  /// A core configuration (it holds server credentials and the key of the control API), readable by
  /// this user alone on Linux and macOS.
  static Future<void> _writeConfig(String path, String text) async {
    final f = File(path);
    await f.writeAsString(text, flush: true);
    await _lockDown(path);
  }

  /// Counts the changes of the state: the app counts the totals of the traffic anew after each (see [_watchTraffic]).
  int _epoch = 0;

  void _emit(VpnStatus s, [String? error]) {
    _epoch++;
    _state = VpnState(s, error == null ? null : explainCoreFailure(stripAnsi(error)));
    _states.add(_state);
  }

  // The cores this app started and that are still running, written to a file so that a run that was
  // killed can clean up after itself at the next start. (They are no longer found by their name: that
  // would also end the cores of another user or session on the same computer.)
  final _pids = <int>{};
  File get _pidFile => File('$dataDir${_sep}cores.pid');

  Future<void> _pidWrite = Future<void>.value();

  /// One write after the other: two at once could leave a mix of both in the file.
  Future<void> _writePids() => _pidWrite = _pidWrite.then((_) async {
        try {
          await Directory(dataDir).create(recursive: true);
          await _pidFile.writeAsString(_pids.join(','));
        } catch (_) {}
      });

  void _track(Process p) {
    _pids.add(p.pid);
    _writePids();
    p.exitCode.then((_) {
      _pids.remove(p.pid);
      _writePids();
    });
  }

  Future<void> _killStale() async {
    try {
      final file = _pidFile;
      if (!await file.exists()) return;
      final old = (await file.readAsString()).split(',').map(int.tryParse).whereType<int>();
      for (final id in old) {
        if (Platform.isWindows) {
          // Only a process that is still one of ours (the number may have been given to another
          // program since).
          final r = await Process.run(winTool('tasklist'), ['/FI', 'PID eq $id', '/FO', 'CSV', '/NH']);
          final text = '${r.stdout}'.toLowerCase();
          if (text.contains('kumo-core.exe') || text.contains('kumo-xray.exe') || text.contains('kumo-awg.exe') || text.contains('kumo-dns.exe') || text.contains('kumo-slipstream.exe')) {
            await Process.run(winTool('taskkill'), ['/F', '/PID', '$id']);
          }
        } else {
          final r = await Process.run('ps', ['-p', '$id', '-o', 'comm=']);
          // (macOS gives the whole path of the program, Linux its name.)
          final name = '${r.stdout}'.trim().split('/').last;
          if (name == 'kumo-core' || name == 'kumo-xray' || name == 'kumo-awg' || name == 'kumo-dns' || name == 'kumo-slipstream') Process.killPid(id);
        }
      }
      await file.delete();
    } catch (_) {}
  }

  Future<int> _freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return port;
  }

  /// What the core of the connection wrote and the app has not taken yet (see [takeCoreLog]).
  final _coreLines = <String>[];

  /// The lines the core of the connection wrote since the last call, as `time in ms|level|text` (the level as
  /// sing-box counts it), the oldest first.
  List<String> takeCoreLog() {
    final out = List<String>.of(_coreLines);
    _coreLines.clear();
    return out;
  }

  /// With [keep] what the program writes is also kept line by line for the log of the app (the core of a
  /// connection; not the throw-away cores of the tests).
  Future<Process> _spawn(String exe, List<String> args, StringBuffer output, {bool keep = false}) async {
    final p = await Process.start(_exePath(exe), args, workingDirectory: dataDir);
    if (Platform.isWindows) WinJob.add(p.pid);
    _track(p);
    void addLine(String line) {
      final entry = coreLogLine(line);
      if (entry == null) return;
      if (_coreLines.length >= 400) _coreLines.removeAt(0);
      _coreLines.add('${DateTime.now().millisecondsSinceEpoch}|$entry');
    }

    // What is read ends anywhere, also in the middle of a line or of a character: the rest waits for the next piece.
    void collect(Stream<List<int>> stream) {
      var rest = '';
      stream.transform(const Utf8Decoder(allowMalformed: true)).listen((text) {
        keepLastWords(output, text);
        if (!keep) return;
        final lines = (rest + text).split('\n');
        rest = lines.removeLast();
        lines.forEach(addLine);
      }, onError: (_) {}, onDone: () {
        if (rest.isNotEmpty) addLine(rest);
      });
    }

    collect(p.stdout);
    collect(p.stderr);
    return p;
  }

  Future<bool> _waitHttp(int port, bool Function() abort, Duration limit,
      [String? secret]) async {
    // A core that takes the connection and never answers must not hold the wait past its limit.
    const each = Duration(seconds: 2);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    final end = DateTime.now().add(limit);
    try {
      while (DateTime.now().isBefore(end) && !abort()) {
        try {
          final req = await client.getUrl(
              Uri.parse('http://127.0.0.1:$port/version')).timeout(each);
          if (secret != null) req.headers.set('Authorization', 'Bearer $secret');
          final res = await req.close().timeout(each);
          await res.drain<void>().timeout(each);
          return true;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
    } finally {
      client.close(force: true);
    }
    return false;
  }

  // ------------------------------------------------------------------ elevated tunnel (Linux, macOS)

  String get _stopFile => '$dataDir${_sep}core.stop';
  String get _coreLog => '$dataDir${_sep}core.log';

  /// Whether the core may open a TUN device without a password: it runs as root, or (Linux, from
  /// the .deb package) it was given the network capability.
  Future<bool> _canTunWithoutPrompt() async {
    try {
      final id = await Process.run('id', ['-u']);
      if ('${id.stdout}'.trim() == '0') return true;
      if (Platform.isLinux) {
        final caps = await Process.run('getcap', [_exePath('kumo-core')]);
        if (!'${caps.stdout}'.contains('cap_net_admin')) return false;
        // The packages give the core to the group "kumo" only: someone outside it cannot run it
        // and is asked for a password instead.
        final run = await Process.run('test', ['-x', _exePath('kumo-core')]);
        return run.exitCode == 0;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> _configHasTun(String file) async {
    try {
      final cfg = jsonDecode(await File(file).readAsString()) as Map<String, dynamic>;
      return (cfg['inbounds'] as List).any((i) => (i as Map)['type'] == 'tun');
    } catch (_) {
      return false;
    }
  }

  /// Runs the VPN core as root for the tunnel (`sh -c`, arguments: the core, its configuration
  /// text, the stop file, the app's pid, the log file, the data folder). It ends when the app asks
  /// (the stop file), when the app is gone, or when the core stops by itself.
  static const _rootScript = _rootHead + _rootBody;

  /// The same, for a program that root cannot read where it is (an AppImage is a FUSE mount that only its own user can
  /// enter): the core arrives on the standard input and root runs its own copy of it, named `kumo-core` as the rules
  /// for the programs of Kumo expect.
  static const _rootScriptFed = _rootHead +
      r'''
cat > "$T/kumo-core" || { rm -rf "$T"; exit 1; }
chmod 700 "$T/kumo-core"
set -- "$T/kumo-core" "$2" "$3" "$4" "$5" "$6"
''' +
      _rootBody;

  static const _rootHead = r'''
T=$(mktemp -d) || exit 1
chmod 700 "$T"
''';

  static const _rootBody = r'''
printf '%s' "$2" > "$T/config.json"
cd "$6" 2>/dev/null || cd "$T"
rm -f "$5"
set -C
"$1" run -c "$T/config.json" >"$5" 2>&1 &
P=$!
while kill -0 "$P" 2>/dev/null && [ ! -e "$3" ] && kill -0 "$4" 2>/dev/null; do sleep 0.2 2>/dev/null || sleep 1; done
kill "$P" 2>/dev/null
N=0
while kill -0 "$P" 2>/dev/null && [ "$N" -lt 15 ]; do sleep 0.2 2>/dev/null || sleep 1; N=$((N+1)); done
kill -9 "$P" 2>/dev/null
wait "$P" 2>/dev/null
rm -rf "$T"
''';

  /// Starts the core as root through that script, which stops it again on request. The user is
  /// asked for the password once (pkexec on Linux, the macOS administrator prompt). `started` is false when the password
  /// was not given; on macOS there is no process to hold.
  Future<({Process? process, bool started})> _spawnElevated(String cfgFile, StringBuffer output) async {
    await _deleteQuietly(_stopFile);
    await _deleteQuietly(_coreLog);
    // What root runs is given in the command itself (the script and the configuration), not read
    // from files in this user's folder: another program of this user could change such a file while
    // the password prompt is open. The root side keeps its own copy in a folder only root can enter.
    final fed = Platform.isLinux && runsFromAppImage(_exePath('kumo-core'), Platform.environment);
    final args = [
      fed ? _rootScriptFed : _rootScript,
      'kumo',
      _exePath('kumo-core'),
      await File(cfgFile).readAsString(),
      _stopFile,
      '$pid',
      _coreLog,
      dataDir,
    ];
    if (Platform.isMacOS) {
      String q(String s) => "'${s.replaceAll("'", "'\\''")}'";
      final command = 'sh -c ${args.map(q).join(' ')} >/dev/null 2>&1 &';
      final apple = 'do shell script "${command.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}" '
          'with administrator privileges';
      final r = await Process.run('osascript', ['-e', apple]);
      if (r.exitCode != 0) {
        output.write('${r.stderr}');
        return (process: null, started: false);
      }
      return (process: null, started: true); // no handle: the beat below watches the core
    }
    final p = await Process.start('pkexec', ['sh', '-c', ...args], workingDirectory: dataDir);
    if (fed) {
      // The core goes in through the standard input (the script above reads it); a refused password closes the pipe.
      p.stdin.addStream(File(_exePath('kumo-core')).openRead()).then((_) => p.stdin.close()).catchError((Object _) {});
    }
    p.stdout.listen((_) {}, onError: (_) {});
    p.stderr.listen((d) {
      if (output.length < 4000) output.write(utf8.decode(d, allowMalformed: true));
    }, onError: (_) {});
    return (process: p, started: true);
  }

  /// Ends a core that was started as root for a connection that had been given up meanwhile (the user disconnected while the
  /// password was asked for): nobody else knows of it.
  Future<void> _endElevated(Process? wrapper, int api) async {
    try {
      await File(_stopFile).writeAsString('stop');
    } catch (_) {}
    if (wrapper != null) {
      await wrapper.exitCode.timeout(const Duration(seconds: 8), onTimeout: () {
        wrapper.kill();
        return -1;
      });
    } else {
      // The script looks for the file every 0.2 s (every second on some systems), and then the core closes.
      await Future<void>.delayed(const Duration(seconds: 2));
      await _waitClosed(api, const Duration(seconds: 5));
    }
    await _deleteQuietly(_stopFile);
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  // ------------------------------------------------------------------ connect

  /// [apiPort] / [apiSecret] are the control API the config already opens; with [systemProxyPort]
  /// the system proxy is pointed there while connected.
  Future<void> start(String configJson,
      {String? xrayConfig,
      int? xrayPort,
      List<String> leadConfigs = const [],
      List<int> leadPorts = const [],
      required int apiPort,
      String? apiSecret,
      int? systemProxyPort,
      bool killSwitch = false,
      bool keepStandby = false,
      bool holdProxy = false,
      List<String> directPrograms = const [],
      bool tunRetry = false,
      bool noTunIpv6 = false}) async {
    _killSwitch = killSwitch;
    _secret = apiSecret;
    final gen = ++_gen;
    bool stale() => gen != _gen;
    _emit(VpnStatus.starting);
    // What the helpers wrote, and what the core wrote: a core that said nothing is not told with the words of Xray.
    final helperOutput = StringBuffer();
    final output = StringBuffer();
    // What this call started: a disconnect that came while it was starting could not know of it, so it is ended below.
    final mine = <Process>[];
    ({Process? process, bool started})? root;
    var proxySet = false;
    try {
      await _ready;
      await _settled();
      if (stale()) return;
      final cfg = jsonDecode(configJson) as Map<String, dynamic>;
      // (Known before the start on Linux: a second try there would ask for the password a second time.)
      if (noTunIpv6 || (Platform.isLinux && linuxIpv6Off())) dropTunIpv6(cfg);
      // The standby proxy holds the same port, so it gives way to a core that serves the proxy too.
      // A tunnel core serves no proxy: the standby stays, and its programs are not cut.
      final withStandby = keepStandby && _sbCore != null;
      // With the proxy kept, the proxy ports stay with the app and this core gets ports of its own: the
      // standby core goes only after this one has taken over, so the port is never closed.
      final held = holdProxy && !withStandby ? await _front(cfg) : null;
      if (!withStandby && held == null) {
        await stopStandby();
        // This core listens on the proxy ports itself.
        await _holder.release();
      }
      await Directory(dataDir).create(recursive: true);
      if (stale()) return;
      // The other helpers of a chain first, nearest you first (each may go through the one before, over the core, which starts
      // last), then the helper; each is waited for until its port answers.
      final helpers = [
        for (var i = 0; i < leadConfigs.length && i < leadPorts.length; i++) (leadConfigs[i], leadPorts[i], 'lead_config_$i.json'),
        if (xrayConfig != null && xrayPort != null) (xrayConfig, xrayPort, 'xray_config.json'),
      ];
      for (final (helperConfig, helperPort, name) in helpers) {
        final file = '$dataDir$_sep$name';
        await _writeConfig(file, helperConfig);
        if (stale()) return;
        final xray = await _spawn(helperFor(helperConfig), ['run', '-c', file], helperOutput);
        mine.add(xray);
        if (stale()) return;
        if (name == 'xray_config.json') {
          _xray = xray;
        } else {
          _leads.add(xray);
        }
        var exited = false;
        int? xrayExit;
        xray.exitCode.then((c) {
          exited = true;
          xrayExit = c;
        });
        var listening = false;
        final end = DateTime.now().add(helperStartLimit);
        while (!listening && !exited && !stale() && DateTime.now().isBefore(end)) {
          try {
            (await Socket.connect('127.0.0.1', helperPort,
                    timeout: const Duration(milliseconds: 300)))
                .destroy();
            listening = true;
          } catch (_) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        if (stale()) return;
        if (!listening) {
          throw StateError(helperStartMessage(helperOutput.toString(),
              exitCode: xrayExit, exited: exited, port: helperPort, waited: helperStartLimit));
        }
      }

      final api = _coreApi = apiPort;
      _coreTun = (cfg['inbounds'] as List).any((i) => i is Map && i['type'] == 'tun');
      if (_coreTun && Platform.isWindows && windowsOlderThan10(Platform.operatingSystemVersion)) {
        throw StateError('the whole-device mode needs windows 10 or newer (this is ${Platform.operatingSystemVersion})');
      }
      if (helpers.isNotEmpty) {
        // Xray talks to its server directly: its own traffic must not loop into the tunnel.
        final route = cfg['route'] as Map<String, dynamic>;
        (route['rules'] as List).insert(0, {
          'process_name': [_program('kumo-xray'), _program('kumo-awg'), _program('kumo-dns'), _program('kumo-slipstream')],
          'outbound': 'direct',
        });
        route['find_process'] = true;
      }
      if (directPrograms.isNotEmpty) {
        // OpenVPN talks to its server itself: that traffic must not loop into the tunnel either.
        final route = cfg['route'] as Map<String, dynamic>;
        (route['rules'] as List).insert(0, {
          'process_name': [for (final p in directPrograms) _program(p)],
          'outbound': 'direct',
        });
        route['find_process'] = true;
      }
      if (withStandby) {
        // The proxy ports belong to the standby core, and its own traffic must not loop into the tunnel.
        (cfg['inbounds'] as List).removeWhere((i) => i is Map && (i['tag'] == 'mixed-in' || i['tag'] == 'lan-in'));
        final route = cfg['route'] as Map<String, dynamic>;
        (route['rules'] as List).insert(0, {
          'process_name': [_program('kumo-core'), _program('kumo-xray'), _program('kumo-awg'), _program('kumo-dns'), _program('kumo-slipstream')],
          'outbound': 'direct',
        });
        route['find_process'] = true;
      }
      final file = '$dataDir${_sep}active_config.json';
      await _writeConfig(file, jsonEncode(cfg));

      final asRoot = !Platform.isWindows && await _configHasTun(file) && !await _canTunWithoutPrompt();
      if (stale()) return;
      _elevated = false;
      Process? core;
      if (asRoot) {
        root = await _spawnElevated(file, output);
        if (stale()) return;
        if (!root.started) {
          throw StateError('the password was not given: ${output.toString().trim()}');
        }
        _elevated = true;
        core = _core = root.process;
      } else {
        try {
          core = await _spawn('kumo-core', ['run', '-c', file], output, keep: true);
          mine.add(core);
          if (stale()) return;
          _core = core;
        } on ProcessException catch (e) {
          throw StateError(coreSpawnProblem(e, _exePath('kumo-core')));
        }
      }
      var exited = false;
      int? exitedWith;
      if (core != null) {
        core.exitCode.then((code) {
          exited = true;
          exitedWith = code;
          if (!stale() && identical(_core, core)) {
            var text = output.toString().trim();
            if (_elevated && File(_coreLog).existsSync()) {
              text = File(_coreLog).readAsStringSync().trim();
            }
            // A tunnel adapter that could not be made is tried once more below (the wait for the core's API
            // sees that it ended and the catch of this method starts again): it is not reported yet.
            if (!tunRetry && Platform.isWindows && isTunAdapterFailure(text)) return;
            if (!noTunIpv6 && (Platform.isWindows || Platform.isLinux) && tunIpv6Failure(text)) return;
            _failed(gen, text.isEmpty ? 'sing-box stopped (exit code $code)' : text);
          }
        });
      }
      // The password prompt can take a while.
      final limit = _elevated ? const Duration(seconds: 90) : const Duration(seconds: 25);
      final up = await _waitHttp(api, () => exited || stale(), limit, apiSecret);
      if (stale()) return;
      if (!up) {
        var text = output.toString().trim();
        if (_elevated && File(_coreLog).existsSync()) {
          text = File(_coreLog).readAsStringSync().trim();
        }
        throw StateError(coreStartMessage(text,
            exitCode: exitedWith, exited: exited, apiPort: api, waited: limit));
      }
      if (held != null) {
        _heldRoutes = held;
        for (final r in held) {
          _holder.route(r.$1, r.$2);
        }
        // New connections are on this core now; the standby core that served until here can go.
        await stopStandby();
        if (stale()) return;
      }
      if (systemProxyPort != null) {
        _sysPort = systemProxyPort;
        proxySet = true;
        final made = await _proxy.enable(systemProxyPort);
        if (stale()) return;
        proxyIssue.value = !made;
      } else if (_sysPort != null) {
        // The kill switch had pointed the system proxy at a dead port; this connection does not use the setting.
        await _releaseProxy();
      }
      if (stale()) return;
      _emit(VpnStatus.started);
      _watchTraffic(api, gen);
      if (_elevated && core == null) _beatCore(api, gen);
    } catch (e) {
      if (stale()) return;
      final kill = _pendingStop = _killAll();
      await kill;
      if (stale()) return;
      // Windows: the adapter of the last tunnel may not be gone yet ("create adapter: ... already exists | open
      // existing adapter: not found"): once more, after a moment, with nothing of the first try left running.
      if (!tunRetry && Platform.isWindows && isTunAdapterFailure('$e')) {
        await Future<void>.delayed(const Duration(seconds: 3));
        if (stale()) return;
        return start(configJson,
            xrayConfig: xrayConfig,
            xrayPort: xrayPort,
            leadConfigs: leadConfigs,
            leadPorts: leadPorts,
            apiPort: apiPort,
            apiSecret: apiSecret,
            systemProxyPort: systemProxyPort,
            killSwitch: killSwitch,
            keepStandby: keepStandby,
            holdProxy: holdProxy,
            directPrograms: directPrograms,
            tunRetry: true,
            noTunIpv6: noTunIpv6);
      }
      // A system without an IPv6 stack (turned off, or the adapter cannot take the address): once more with the
      // tunnel on IPv4 alone.
      if (!noTunIpv6 && (Platform.isWindows || Platform.isLinux) && tunIpv6Failure('$e')) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (stale()) return;
        return start(configJson,
            xrayConfig: xrayConfig,
            xrayPort: xrayPort,
            leadConfigs: leadConfigs,
            leadPorts: leadPorts,
            apiPort: apiPort,
            apiSecret: apiSecret,
            systemProxyPort: systemProxyPort,
            killSwitch: killSwitch,
            keepStandby: keepStandby,
            holdProxy: holdProxy,
            directPrograms: directPrograms,
            tunRetry: tunRetry,
            noTunIpv6: true);
      }
      _emit(VpnStatus.error, '$e'.replaceFirst('Bad state: ', ''));
    } finally {
      final asRoot = root != null && root.started;
      if (stale() && (mine.isNotEmpty || asRoot || proxySet)) {
        // The next connection waits for this too (see [_settled]).
        final before = _pendingStop;
        final elevated = root;
        _pendingStop = () async {
          await Future.wait([
            for (final p in mine) _end(p),
            if (asRoot) _endElevated(elevated!.process, apiPort),
            if (before != null) before.catchError((Object _) {}),
          ]);
          // The setting may have been made after the disconnect had taken it away.
          if (proxySet && _sysPort == null) await _proxy.restore(port: systemProxyPort);
        }()
            .catchError((Object _) {});
      }
    }
  }

  /// macOS: the elevated core has no process handle, so its API is asked every few seconds.
  void _beatCore(int port, int gen) {
    _beat?.cancel();
    var misses = 0;
    var asking = false;
    _beat = Timer.periodic(const Duration(seconds: 5), (t) async {
      if (gen != _gen) {
        t.cancel();
        return;
      }
      if (asking) return;
      asking = true;
      final ok = await _waitHttp(port, () => false, const Duration(seconds: 2), _secret);
      asking = false;
      misses = ok ? 0 : misses + 1;
      if (misses >= 3 && gen == _gen) {
        t.cancel();
        _failed(gen, 'sing-box stopped');
      }
    });
  }

  bool _killSwitch = false;
  String? _secret;

  void _failed(int gen, String message) {
    if (gen != _gen) return;
    final now = ++_gen;
    final kill = _pendingStop = _killAll(keepBlocked: _killSwitch);
    kill.then((_) {
      // (Not over a connection that was started, or a disconnect that was asked for, in the meantime.)
      if (now == _gen) _emit(VpnStatus.error, message);
    });
  }

  // ------------------------------------------------------------------ standby proxy

  /// A core that only serves the local proxy (no tunnel, no system proxy), kept running while the
  /// VPN is off so that programs which use the proxy address keep working.
  Process? _sbCore;
  Process? _sbXray;
  int _sbGen = 0;
  int _sbApi = 0;
  String? _sbSecret;

  /// True while the connection is the standby core itself (see [adoptStandby]).
  bool _adopted = false;

  /// True while the standby proxy is up.
  final standby = ValueNotifier<bool>(false);

  /// True when the connection is up but the desktop's proxy setting could not be made, so programs
  /// that follow it do not go through the proxy (the user is told).
  final proxyIssue = ValueNotifier<bool>(false);

  /// Holds the proxy ports while the proxy is kept running (see [ProxyHolder]).
  final _holder = ProxyHolder();

  /// Whether this app itself listens on [port] for the proxy that is kept running: it is not taken by another program, and
  /// [start] keeps it or gives it to the core.
  bool holdsPort(int port) => _holder.ports.contains(port);

  /// (proxy port, port of the core) for the core of the connection and for the standby core.
  var _heldRoutes = <(int, int)>[];
  var _sbRoutes = <(int, int)>[];

  void _unrouteHeld() {
    for (final r in _heldRoutes) {
      _holder.unroute(r.$1, r.$2);
    }
    _heldRoutes = [];
  }

  void _unrouteStandby() {
    for (final r in _sbRoutes) {
      _holder.unroute(r.$1, r.$2);
    }
    _sbRoutes = [];
  }

  /// Makes the app listen on the proxy ports of [cfg] and gives the core ports of its own (the config
  /// is changed). Returns (proxy port, port of the core) for each, or null when a port cannot be held
  /// (taken by another program): the core then listens on the proxy ports itself.
  Future<List<(int, int)>?> _front(Map<String, dynamic> cfg) async {
    final inbounds = [
      for (final i in cfg['inbounds'] as List)
        if (i is Map<String, dynamic> && (i['tag'] == 'mixed-in' || i['tag'] == 'lan-in')) i,
    ];
    if (inbounds.isEmpty) return null;
    final fresh = <int>[];
    for (final i in inbounds) {
      final port = i['listen_port'] as int;
      final had = _holder.ports.contains(port);
      if (!await _holder.bind(port, i['tag'] == 'lan-in' ? '0.0.0.0' : '127.0.0.1')) {
        for (final p in fresh) {
          await _holder.close(p);
        }
        return null;
      }
      if (!had) fresh.add(port);
    }
    await _holder.keepOnly({for (final i in inbounds) i['listen_port'] as int});
    final routes = <(int, int)>[];
    for (final i in inbounds) {
      final own = await _freePort();
      routes.add((i['listen_port'] as int, own));
      i['listen'] = '127.0.0.1';
      i['listen_port'] = own;
    }
    return routes;
  }

  /// The proxy is not kept any more: the ports are given back, unless a connection runs on them now.
  Future<void> releaseProxy() async {
    if (_heldRoutes.isNotEmpty || _sbRoutes.isNotEmpty || _adopted) return;
    await _holder.release();
  }

  Future<bool> _portOpen(int port) async {
    try {
      (await Socket.connect('127.0.0.1', port, timeout: const Duration(milliseconds: 300)))
          .destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Starts the standby proxy. Returns false when it could not (the port is taken ...).
  Future<bool> startStandby(String configJson,
      {String? xrayConfig,
      int? xrayPort,
      List<String> leadConfigs = const [],
      List<int> leadPorts = const [],
      required int apiPort,
      String? apiSecret,
      bool holdProxy = false}) async {
    await stopStandby();
    final gen = ++_sbGen;
    bool stale() => gen != _sbGen;
    final helperOutput = StringBuffer();
    final output = StringBuffer();
    try {
      await _ready;
      await _settled();
      if (stale()) return false;
      await Directory(dataDir).create(recursive: true);
      if (xrayConfig != null && xrayPort != null) {
        final file = '$dataDir${_sep}standby_xray.json';
        await _writeConfig(file, xrayConfig);
        if (stale()) return false;
        final xray = await _spawn(helperFor(xrayConfig), ['run', '-c', file], helperOutput);
        if (stale()) {
          // Given up while it was being started: nobody else knows of it.
          await _end(xray);
          return false;
        }
        _sbXray = xray;
        var exited = false;
        int? xrayExit;
        xray.exitCode.then((c) {
          exited = true;
          xrayExit = c;
        });
        final end = DateTime.now().add(helperStartLimit);
        var listening = false;
        while (!listening && !exited && !stale() && DateTime.now().isBefore(end)) {
          listening = await _portOpen(xrayPort);
          if (!listening) await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (stale()) return false;
        if (!listening) {
          throw StateError(helperStartMessage(helperOutput.toString(),
              exitCode: xrayExit, exited: exited, port: xrayPort, waited: helperStartLimit));
        }
      }
      final file = '$dataDir${_sep}standby_config.json';
      // The port of the proxy stays with the app (see [ProxyHolder]); the core listens on one of its own.
      final cfg = jsonDecode(configJson) as Map<String, dynamic>;
      final held = holdProxy ? await _front(cfg) : null;
      await _writeConfig(file, held == null ? configJson : jsonEncode(cfg));
      if (stale()) return false;
      final core = await _spawn('kumo-core', ['run', '-c', file], output, keep: true);
      if (stale()) {
        await _end(core);
        return false;
      }
      _sbCore = core;
      var exited = false;
      int? exitedWith;
      core.exitCode.then((code) {
        exited = true;
        exitedWith = code;
        if (identical(_sbCore, core)) {
          _unrouteStandby();
          _sbCore = null;
          _sbXray?.kill();
          _sbXray = null;
          standby.value = false;
          // The connection was this core: it ended with it.
          if (_adopted) {
            _adopted = false;
            _gen++;
            _stats?.close(force: true);
            _stats = null;
            final now = _gen;
            final release = _pendingStop = _releaseProxy();
            release.then((_) {
              if (now == _gen) _emit(VpnStatus.error, 'sing-box stopped');
            });
          }
        }
      });
      final up = await _waitHttp(apiPort, () => exited || stale(), const Duration(seconds: 15), apiSecret);
      if (stale()) return false;
      if (!up) {
        final text = output.toString().trim();
        throw StateError(coreStartMessage(text,
            exitCode: exitedWith, exited: exited, apiPort: apiPort, waited: const Duration(seconds: 15)));
      }
      _sbApi = apiPort;
      _sbSecret = apiSecret;
      if (held != null) {
        _sbRoutes = held;
        for (final r in held) {
          _holder.route(r.$1, r.$2);
        }
      }
      standby.value = true;
      unawaited(_watchTraffic(apiPort, gen, standby: true));
      return true;
    } catch (e) {
      if (!stale()) await stopStandby();
      return false;
    }
  }

  /// Makes the core that is already running the connection: nothing is restarted, so the programs
  /// using the proxy are not cut. Only for the proxy mode (the tunnel is a core of its own). The
  /// system proxy is pointed at [systemProxyPort]; false when there is no standby core.
  Future<bool> adoptStandby({required int systemProxyPort}) async {
    if (_sbCore == null || !standby.value) return false;
    final gen = ++_gen;
    _emit(VpnStatus.starting);
    try {
      _sysPort = systemProxyPort;
      proxyIssue.value = !await _proxy.enable(systemProxyPort);
    } catch (_) {
      proxyIssue.value = true;
    }
    if (gen != _gen) {
      // Disconnected meanwhile: the setting may have been made after it had been taken away.
      if (_sysPort == null) {
        try {
          await _proxy.restore(port: systemProxyPort);
        } catch (_) {}
      }
      return false;
    }
    if (_sbCore == null) return false;
    _adopted = true;
    _secret = _sbSecret;
    _emit(VpnStatus.started);
    _watchTraffic(_sbApi, gen);
    return true;
  }

  Future<void> stopStandby() async {
    // Giving the standby core up ends a connection that is that core.
    if (_adopted) await stop();
    _sbGen++;
    _unrouteStandby();
    final procs = [_sbCore, _sbXray].whereType<Process>().toList();
    _sbCore = null;
    _sbXray = null;
    standby.value = false;
    await Future.wait([for (final p in procs) _end(p)]);
  }

  /// Takes this app's system proxy away. It is tried again when the check afterwards shows the
  /// setting is still there, so that disconnecting always leaves the system without our proxy.
  Future<void> _releaseProxy() async {
    proxyIssue.value = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await _proxy.restore(port: _sysPort).timeout(const Duration(seconds: 6));
        break;
      } catch (_) {}
    }
    _sysPort = null;
  }

  Future<void> _blockProxy() async {
    _sysPort = 1;
    proxyIssue.value = false;
    await _proxy.enable(1);
  }

  Future<void> stop() async {
    _gen++;
    if (_state.status == VpnStatus.stopped) {
      // Nothing runs, but a setting left behind (a failed earlier removal) is still taken away.
      if (_sysPort != null) await _releaseProxy();
      return;
    }
    _emit(VpnStatus.stopping);
    final gen = _gen;
    // A tool that is slow to answer (the system proxy setting, a core that does not die at once) must
    // not keep the screen on "Disconnecting": after this short wait the connection is shown as ended,
    // and what is left finishes in the background. The next connection waits for it (_settled).
    final teardown = _teardown();
    _pendingStop = teardown;
    await teardown.timeout(_stopShownAfter, onTimeout: () {});
    if (gen == _gen) _emit(VpnStatus.stopped);
  }

  static const _stopShownAfter = Duration(milliseconds: 2500);

  /// The teardown of the last connection, which may still run after it was shown as ended.
  Future<void>? _pendingStop;

  /// Waits (a while at most) for the teardown of the last connection, so a new connection does not
  /// meet a core that is still dying or a system proxy that is still being put back.
  Future<void> _settled() async {
    final end = DateTime.now().add(const Duration(seconds: 15));
    // (Another teardown may have been added while this one was waited for.)
    while (_pendingStop != null && DateTime.now().isBefore(end)) {
      final p = _pendingStop!;
      await p.timeout(end.difference(DateTime.now()), onTimeout: () {});
      if (identical(_pendingStop, p)) _pendingStop = null;
    }
  }

  Future<void> _teardown() async {
    if (_adopted) {
      // Only the system proxy goes; the core stays, with the programs that use it.
      _adopted = false;
      _stats?.close(force: true);
      _stats = null;
      await _releaseProxy();
      // The core is the standby proxy again: its speed goes on being shown.
      if (_sbCore != null) unawaited(_watchTraffic(_sbApi, _sbGen, standby: true));
    } else {
      await _killAll();
    }
  }

  /// The API port of the core of the connection (see [_waitClosed]).
  int _coreApi = 0;
  bool _coreTun = false;

  /// Ends a core. It is asked to close first; one that has not after a second (open connections, lookups)
  /// is killed, so that its ports are free for the next connection. (On Windows the first is a kill already.)
  /// A core with a tunnel gets three seconds: it takes its routes away as it closes.
  Future<void> _end(Process p, {bool tunnel = false}) async {
    p.kill();
    final closed =
        await p.exitCode.then((_) => true).timeout(Duration(seconds: tunnel ? 3 : 1), onTimeout: () => false);
    if (closed) return;
    p.kill(ProcessSignal.sigkill);
    await p.exitCode.timeout(const Duration(seconds: 3), onTimeout: () => -1);
  }

  /// Waits until nothing listens on [port] any more, [limit] at most.
  Future<void> _waitClosed(int port, Duration limit) async {
    if (port <= 0) return;
    final end = DateTime.now().add(limit);
    while (DateTime.now().isBefore(end) && await _portOpen(port)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// With [keepBlocked] the system proxy is left pointing at a dead port, so programs that follow
  /// it cannot reach the internet until the user disconnects or reconnects.
  Future<void> _killAll({bool keepBlocked = false}) async {
    // The proxy settings are put back while the cores are being stopped, not before: the two
    // are independent and each used to wait for the other.
    final proxy = keepBlocked ? _blockProxy() : _releaseProxy();
    _unrouteHeld();
    _beat?.cancel();
    _beat = null;
    final wasElevated = _elevated;
    // The pkexec wrapper ends by itself when the script sees the stop file: killing it would
    // leave the root core running.
    final wrapper = wasElevated ? _core : null;
    final core = _core;
    final procs = [_core, _xray, ..._leads].whereType<Process>().toList();
    _core = null;
    _xray = null;
    _leads = [];
    _stats?.close(force: true);
    _stats = null;
    if (wasElevated) {
      try {
        await File(_stopFile).writeAsString('stop');
      } catch (_) {}
    }
    await Future.wait([
      proxy,
      for (final p in procs)
        if (identical(p, wrapper))
          p.exitCode.timeout(const Duration(seconds: 8), onTimeout: () {
            p.kill();
            return -1;
          })
        else
          _end(p, tunnel: _coreTun && identical(p, core)),
      // macOS: the root core has no handle here. It is gone when its API no longer answers; the stop file
      // must stay until then (the script looks for it every 0.2 s), and the next core needs its ports.
      if (wasElevated && wrapper == null) _waitClosed(_coreApi, const Duration(seconds: 5)),
    ]);
    if (wasElevated) {
      _elevated = false;
      await _deleteQuietly(_stopFile);
    }
  }

  /// Speed and totals from the core's local API, one line a second.
  ///
  /// [standby]: the proxy that is kept up while there is no connection; its speed is shown too, until a connection takes
  /// the core over (see [adoptStandby]) or a tunnel starts (it has its own core and its own numbers).
  Future<void> _watchTraffic(int port, int gen, {bool standby = false}) async {
    var upTotal = 0, downTotal = 0;
    var failures = 0;
    var epoch = _epoch;
    bool alive() => standby ? gen == _sbGen && _sbCore != null && !_adopted : gen == _gen;
    // The stream is asked for again when it drops while the connection is still up (a hiccup of the
    // core's API), so the speed and the usage do not stop silently.
    while (alive() && failures < 5) {
      final client = HttpClient();
      if (!standby) _stats = client;
      var got = false;
      try {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/traffic'));
        final secret = standby ? _sbSecret : _secret;
        if (secret != null) req.headers.set('Authorization', 'Bearer $secret');
        final res = await req.close();
        await for (final line
            in res.transform(utf8.decoder).transform(const LineSplitter())) {
          if (!alive()) break;
          if (line.trim().isEmpty) continue;
          final j = jsonDecode(line) as Map<String, dynamic>;
          final up = (j['up'] as num).toInt(), down = (j['down'] as num).toInt();
          if (standby && epoch != _epoch) {
            // The app starts its count anew at every change of the state: totals that went on would be counted twice.
            epoch = _epoch;
            upTotal = 0;
            downTotal = 0;
          }
          upTotal += up;
          downTotal += down;
          got = true;
          // A tunnel that runs beside the standby proxy is the connection: its numbers are the ones shown.
          if (standby && _state.status != VpnStatus.stopped) continue;
          _traffic.add(Traffic(up, down, upTotal, downTotal));
        }
      } catch (_) {
        // the connection was closed
      } finally {
        client.close(force: true);
      }
      if (!alive()) return;
      failures = got ? 0 : failures + 1;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  /// Programs running now (their names), for choosing which ones use the tunnel.
  Future<List<AppEntry>> runningProcesses() async {
    final names = <String>{};
    if (Platform.isWindows) {
      final r = await Process.run(winTool('tasklist'), ['/fo', 'csv', '/nh']);
      for (final line in '${r.stdout}'.split('\n')) {
        final m = RegExp(r'^"([^"]+\.exe)"', caseSensitive: false).firstMatch(line.trim());
        if (m != null) names.add(m.group(1)!);
      }
    } else {
      final r = await Process.run('ps', ['-A', '-o', 'comm=']);
      for (final line in '${r.stdout}'.split('\n')) {
        final name = line.trim().split('/').last;
        if (name.isNotEmpty && !name.startsWith('[')) names.add(name);
      }
    }
    final own = {'kumo', 'kumo.exe', 'kumo-core', 'kumo-core.exe', 'kumo-xray', 'kumo-xray.exe', 'kumo-awg', 'kumo-awg.exe', 'kumo-dns', 'kumo-dns.exe', 'kumo-slipstream', 'kumo-slipstream.exe'};
    return [
      for (final n in (names.where((n) => !own.contains(n.toLowerCase())).toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()))))
        AppEntry(n, n),
    ];
  }

  // ------------------------------------------------------------------ real delay

  /// The Xray program next to the app.
  String get xrayExecutable => _exePath('kumo-xray');

  /// The program that carries AmneziaWG servers next to the app (sing-box with the endpoint of AmneziaWG).
  String get awgExecutable => _exePath('kumo-awg');

  /// The program that carries the DNS tunnels and the SSH ones over their own transports (kumo-dns, see tools/dnstunnels).
  String get dnsExecutable => _exePath('kumo-dns');

  /// The program that runs [config], the configuration of a server the core cannot carry itself: sing-box with the endpoint of
  /// AmneziaWG (kumo-awg) when it is a configuration of sing-box (it has endpoints), else Xray.
  static String helperFor(String config) {
    try {
      final c = jsonDecode(config);
      if (c is Map && c['endpoints'] is List) return 'kumo-awg';
      // The configuration of kumo-dns: a tunnel and the SOCKS5 port it opens.
      if (c is Map && c['mode'] is String && c['listen'] is String) return 'kumo-dns';
    } catch (_) {}
    return 'kumo-xray';
  }

  /// The folder of the OpenVPN program (openvpn.exe, tapctl.exe and its libraries) next to the app.
  String get openvpnDir => '$_exeDir${_sep}openvpn';

  Future<Process> spawnQuiet(String exe, List<String> args) async {
    final p = await Process.start(exe, args, workingDirectory: dataDir);
    if (Platform.isWindows) WinJob.add(p.pid);
    _track(p);
    return p;
  }

  /// Writes the JSON rule-set [source] as a binary one at [output] with the core program
  /// (`rule-set compile`), written next to it first and moved into place when whole.
  Future<bool> compileRuleSet(String source, String output) async {
    await _ready;
    final tmp = '$output.tmp';
    try {
      final r = await Process.run(_exePath('kumo-core'), ['rule-set', 'compile', source, '-o', tmp])
          .timeout(const Duration(minutes: 3));
      if (r.exitCode != 0 || !await File(tmp).exists()) return false;
      await File(tmp).rename(output);
      return true;
    } catch (_) {
      try {
        await File(tmp).delete();
      } catch (_) {}
      return false;
    }
  }

  /// Runs a throw-away core that holds only [configJson]'s outbound, with a SOCKS inbound on a port of its
  /// own, gives that port to [use] and ends the core. Null when the core did not come up.
  Future<T?> _withProbeCore<T>(String configJson, Future<T> Function(int port) use, {String inbound = 'socks'}) async {
    await _ready;
    final output = StringBuffer();
    Process? core;
    File? file;
    try {
      final port = await _freePort();
      final cfg = jsonDecode(configJson) as Map<String, dynamic>;
      cfg['inbounds'] = [
        {'type': inbound, 'tag': 'in', 'listen': '127.0.0.1', 'listen_port': port},
      ];
      cfg['route'] = {...?(cfg['route'] as Map<String, dynamic>?), 'final': 'proxy'};
      await Directory('$dataDir${_sep}delay').create(recursive: true);
      file = File('$dataDir${_sep}delay$_sep$port.json');
      await file.writeAsString(jsonEncode(cfg));
      core = await _spawn('kumo-core', ['run', '-c', file.path], output);
      var exited = false;
      core.exitCode.then((_) => exited = true);
      // wait for the inbound to listen
      final end = DateTime.now().add(const Duration(seconds: 8));
      var ready = false;
      while (!exited && DateTime.now().isBefore(end)) {
        try {
          final s = await Socket.connect('127.0.0.1', port, timeout: const Duration(milliseconds: 500));
          s.destroy();
          ready = true;
          break;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      }
      if (!ready) return null;
      return await use(port);
    } catch (_) {
      return null;
    } finally {
      core?.kill();
      try {
        await file?.delete();
      } catch (_) {}
    }
  }

  /// The real delay of the single outbound `proxy` of [configJson] to [url] in ms, -1 on failure:
  /// a throw-away core with a SOCKS inbound, and two requests over one connection through it (see
  /// [socksWarmDelay]).
  Future<int> delay(String configJson, String url, int timeoutMs) async =>
      await _withProbeCore(configJson, (port) => socksWarmDelay(port, Uri.parse(url), Duration(milliseconds: timeoutMs))) ?? -1;

  /// The safety check (see [VpnChannel.inspect]): the addresses are fetched through a throw-away core with an
  /// inbound that takes HTTP requests, here by the app itself. Empty text when the core did not come up.
  Future<String?> inspect(String configJson, String requestsJson, int timeoutMs) async {
    final urls = [for (final r in jsonDecode(requestsJson) as List) '${(r as Map)['url']}'];
    final answer = await _withProbeCore(configJson, (port) async {
      final results = await Future.wait([
        for (final u in urls) probeFetch(Uri.parse(u), proxyPort: port, timeout: const Duration(seconds: 12)),
      ]);
      return jsonEncode([for (final r in results) r.toJson()]);
    }, inbound: 'mixed');
    return answer ?? '';
  }

  /// Erases everything in the data folder (servers, settings, logs, caches, saved logins) and writes [keepSettings]
  /// as the settings, after the connection and the proxy are stopped and the start with the system is turned off
  /// (see AppState.eraseEverything). The program files are not in that folder.
  Future<void> wipeData(String keepSettings) async {
    try {
      await stop();
    } catch (_) {}
    try {
      await stopStandby();
    } catch (_) {}
    try {
      await WinAutostart.set(false);
    } catch (_) {}
    final dir = Directory(dataDir);
    if (await dir.exists()) {
      await for (final entry in dir.list()) {
        try {
          await entry.delete(recursive: true);
        } catch (_) {}
      }
    }
    await writeFile('settings.json', keepSettings);
  }

  /// How fast data goes through [configJson]'s server, in Mbit/s (see [socksSpeed]); -1 when it cannot be had.
  Future<double> speed(String configJson, String url, {required bool upload, required int bytes, required int timeoutMs}) async =>
      await _withProbeCore(configJson,
          (port) => socksSpeed(url, port, upload: upload, bytes: bytes, timeout: Duration(milliseconds: timeoutMs))) ??
      -1;
}
