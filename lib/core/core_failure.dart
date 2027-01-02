// Why a core did not start, in words the user can act on, and which failures are the user's own system or
// network (not a fault of the app, so no crash report).

typedef _Rule = ({bool Function(String t) match, String message, bool userSide});

bool _any(String t, List<String> marks) => marks.any(t.contains);

final _rules = <_Rule>[
  // The password prompt of the tunnel (Linux: pkexec; macOS: the administrator prompt) closed or refused.
  (
    match: (String t) =>
        _any(t, ['request dismissed', 'not authorized', 'this incident has been reported', 'error executing command as another user', 'textual authentication agent', 'user cancelled', '(-128)']),
    message: 'The password prompt for the tunnel was closed or refused, so the tunnel did not start. Try again and enter your password, or use the proxy-only mode.',
    userSide: true,
  ),
  // macOS older than the one the cores are built for (Go 1.27 needs macOS 13).
  (
    match: (String t) => _any(t, ['dyld: symbol not found', 'dyld: library not loaded']),
    message: 'This Mac has a system that is too old for Kumo: macOS 13 (Ventura) or newer is needed.',
    userSide: true,
  ),
  // Windows security software took the core away.
  (
    match: (String t) => t.contains('contains a virus or potentially unwanted'),
    message: 'Windows security software has removed a Kumo program (kumo-core.exe or kumo-xray.exe) as "unwanted". Restore it from the quarantine of your antivirus, add the Kumo folder to its exceptions, and connect again.',
    userSide: true,
  ),
  (
    match: (String t) => t.contains('is not a valid win32 application'),
    message: 'A Kumo program does not fit this Windows (the wrong type of computer, or a damaged download). Download the Kumo file for your system again (x64 or ARM64) and install it over this one.',
    userSide: true,
  ),
  // Kumo run from inside an archive: the cores were not extracted.
  (
    match: (String t) =>
        t.contains('cannot find the file specified') &&
        _any(t, ['rar\$', r'\temp\', '.zip']) &&
        _any(t, ['kumo-core', 'kumo-xray', 'kumo-awg', 'kumo-dns']),
    message: 'Kumo was started from inside an archive (a zip or rar window), so its programs are not there. Extract the whole archive to a folder first and start Kumo from that folder.',
    userSide: true,
  ),
  (
    match: (String t) =>
        (t.contains('cannot find the file specified') || t.contains('no such file or directory') || t.contains('-core: not found')) &&
        _any(t, ['kumo-core', 'kumo-xray', 'kumo-awg', 'kumo-dns']),
    message: 'A Kumo program is missing (an antivirus may have removed it, or the installation is incomplete). Install Kumo again.',
    userSide: true,
  ),
  // A /tmp that does not allow programs to run.
  (
    match: (String t) => t.contains(': permission denied') && t.contains('/tmp/'),
    message: 'The system does not let the VPN core run from its temporary folder (/tmp is mounted noexec, or the AppImage cannot be read by the administrator). Use the .deb or .rpm package, or the proxy-only mode.',
    userSide: true,
  ),
  // The network stack of the tunnel that Windows does not let open a port on the tunnel's own address ("starting tun stack:
  // listen tcp4 ...: ... forbidden by its access permissions"): not the proxy port, and another stack does not need it.
  (
    match: (String t) => t.contains('starting tun stack') && t.contains('forbidden by its access permissions'),
    message: 'Windows did not let the tunnel open a port of its own. Choose gVisor as the network stack of the tunnel in Settings > Network and connect again, or use the proxy-only mode.',
    userSide: true,
  ),
  // The routes of another tunnel are in the way (another VPN, or the last tunnel, which has not gone yet).
  (
    match: (String t) => t.contains('set routes') && t.contains('file exists'),
    message: 'The routes of another tunnel are still in place. Turn off other VPN programs, wait a few seconds and connect again.',
    userSide: true,
  ),
  (
    match: (String t) => t.contains('configure tun interface') && t.contains('set ipv4 address'),
    message: 'The tunnel could not take its address: another VPN program, or the last tunnel, still has it. Turn off other VPN programs, wait a few seconds and connect again.',
    userSide: true,
  ),
  // A port another program (or the last connection's core) holds, or one the system keeps for itself.
  (
    match: (String t) =>
        _any(t, ['only one usage of each socket address', 'address already in use', 'forbidden by its access permissions']),
    message: 'The port Kumo needs is held by another program, or is reserved by the system. Close the other program (or restart the computer) and connect again; the proxy port can be changed in the network settings.',
    userSide: true,
  ),
  // The tunnel adapter of Windows that did not come up in time or has no usable address.
  (
    match: (String t) => _any(t, ['take too much time to finish', 'requested address is not valid in its context']),
    message: 'The tunnel adapter of Windows did not come up. Try again; if it keeps failing, restart the computer, or use the proxy-only mode.',
    userSide: true,
  ),
  (
    match: (String t) => _any(t, ['the application is not prepared or is revoked', 'android: missing vpn permission']),
    message: 'Android has taken the VPN permission away from Kumo. Connect again and allow it.',
    userSide: true,
  ),
  (
    match: (String t) => t.contains('needs windows 10 or newer'),
    message: 'The whole-device mode needs Windows 10 or newer. Use the proxy-only mode on this Windows.',
    userSide: true,
  ),
  // The name of the WireGuard server could not be looked up (DNS cut).
  (
    match: (String t) => t.contains('resolve endpoint domain'),
    message: 'The address of this WireGuard server could not be looked up (the DNS may be blocked). Try again, or use the server with its IP address.',
    userSide: true,
  ),
  // The Go runtime of Xray lost its stack. Older builds of the app did it on every 32-bit ARM phone for a WireGuard server (Xray
  // wrote past a buffer, see tools/xray_patch); a build with the patch that still does it is a bug to report.
  (
    match: (String t) => _any(t, ['traceback did not unwind completely', 'fatal error: unknown caller pc']),
    message: 'The helper program that carries this kind of server crashed. Choose another kind of server, and update Kumo if it is an old version (old versions crashed on every WireGuard server of a phone with a 32-bit processor).',
    userSide: false,
  ),
  // WireGuard asks for an IPv6 port on a computer where IPv6 is off or broken.
  (
    match: (String t) => t.contains('unable to update bind') && t.contains('listen udp6'),
    message: 'This computer cannot open an IPv6 port, which this WireGuard server asked for. Turn IPv6 on in the network settings of the system, or use another server.',
    userSide: true,
  ),
  // Android does not let the helper program of Xray open its local port (not understood yet: so still reported, but only
  // once an hour).
  (
    match: (String t) => t.contains('failed to listen tcp on') && t.contains('operation not permitted'),
    message: 'Android did not let the helper program of this server open its local port. Try again, restart the phone, or choose another kind of server.',
    userSide: false,
  ),
  // A Reality server whose link has no key, or a wrong one: the link is incomplete (the key is the "pbk" of the link), not a fault
  // of the app. Told to the user; the server stays out of the automatic group (see ProxyConfig.badRealityKey).
  (
    match: (String t) =>
        _any(t, ['invalid public_key', 'decode public_key']) || (t.contains('failed to build reality config') && t.contains('empty "password"')),
    message: 'The link of this server has no valid Reality key (the "pbk" part is missing or wrong), so the core cannot use it. Ask the provider for a new link, or pick another server.',
    userSide: true,
  ),
  // A key in the link that is not base64 (cut off, or with a character too many).
  (
    match: (String t) => t.contains('decode key:') && t.contains('base64'),
    message: 'The link of this server has a damaged key, so the core cannot use it. Ask the provider for a new link, or pick another server.',
    userSide: true,
  ),
  // OpenVPN that never got through: a server that is down, or a network that blocks it.
  (
    match: (String t) => t.contains('openvpn did not connect in time'),
    message: 'The OpenVPN server did not answer in time. Try again, or pick another server.',
    userSide: true,
  ),
  // A server the core refuses (not the user's system: the app may be handing it a setting it should not, so these are
  // reported, but only now and then).
  (
    match: (String t) =>
        _any(t, ['invalid ech configs', 'is not supported with anytls', 'missing unit in duration', 'unknown field']),
    message: 'The core did not accept the settings of this server. Edit the server or pick another one.',
    userSide: false,
  ),
];

_Rule? _ruleFor(String raw) {
  final t = raw.toLowerCase();
  for (final r in _rules) {
    if (r.match(t)) return r;
  }
  return null;
}

/// The last line of [raw] with the spaces folded, cut to [max] characters: what the core said, kept next to the
/// explanation for whoever has to look at it.
String _detail(String raw, {int max = 240}) {
  final lines = raw.split(RegExp(r'[\r\n]+')).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  if (lines.isEmpty) return '';
  final line = lines.last.replaceAll(RegExp(r'\s+'), ' ');
  return line.length <= max ? line : '${line.substring(0, max)}…';
}

/// [raw] (what a core wrote when it did not start) as a sentence of plain words with the core's own last line after it, when
/// the failure is a known one; [raw] as it is when it is not.
String explainCoreFailure(String raw) {
  final rule = _ruleFor(raw);
  if (rule == null) return raw;
  final detail = _detail(raw);
  return detail.isEmpty ? rule.message : '${rule.message}\n($detail)';
}

/// True when [raw] (a failure to start, or a core's last words) is the user's own system or network, a thing told to
/// them in words and nothing the app can mend: no crash report.
/// (A reason that was already put into words is known by those words: its detail line alone may not say what the whole text did.)
bool isUserSideCoreFailure(String raw) =>
    _rules.any((r) => r.userSide && raw.contains(r.message)) || (_ruleFor(raw)?.userSide ?? false);

/// True when [raw] (what a core wrote before it stopped, after it had been running) is only the noise of connections
/// that were cut: lines of the log with no FATAL, no panic. Nothing of it says the core itself failed.
///
/// With [starting] (the core did not come up) only the lines that are plainly about one connection count: a line of
/// the log that starts with ERROR or WARN may be what stopped the core from starting.
bool isCoreLogNoise(String raw, {bool starting = false}) {
  final t = raw.toLowerCase();
  if (_any(t, ['fatal', 'panic', 'segmentation', 'stack overflow', 'out of memory'])) return false;
  final connection =
      _any(t, [
        'dns: exchange failed',
        'open connection to',
        'process connection from',
        'connection upload closed',
        'connection download closed',
        // Xray's own lines about a connection it took ("from tcp:... accepted tcp:example.com:443 [socks-in >> proxy]"): the core was
        // running and answering, and what it last said is not why it stopped (the system or a security program ended it).
        ' accepted tcp:',
        ' accepted udp:',
      ]);
  if (starting) return connection;
  return connection || RegExp(r'(^|\n)\s*(error|warn|info|debug)<?').hasMatch(t);
}

/// What an exit code of a program says on Windows when it ends at once with no output: the codes of a missing or a
/// mismatched system library are the usual ones. Empty when there is nothing to say.
String windowsExitHint(int code) {
  switch (code & 0xFFFFFFFF) {
    case 0xC0000135:
      return 'a system library is missing (update Windows, or install the Visual C++ runtime)';
    case 0xC000007B:
      return 'a program or library does not fit this Windows (x64 and ARM64 mixed up)';
    case 0xC0000142:
      return 'a program could not start (a security program may have stopped it)';
    case 0xC0000005:
      return 'the program crashed on start';
    case 0xC0000409:
      return 'the program was stopped by a security check of Windows';
    case 0xC0000022:
      return 'Windows refused the program access (a security program may hold it back)';
  }
  return '';
}

/// True for a Windows older than 10 ([version] is `Platform.operatingSystemVersion`, such as `"Windows 10 Pro" 10.0 (Build
/// 19045)` or `"Windows 8.1" 6.3 (Build 9600)`): the cores are built with a Go that does not run its tunnel there.
bool windowsOlderThan10(String version) {
  final m = RegExp(r'(\d+)\.(\d+) \(Build').firstMatch(version);
  if (m == null) return false;
  return int.parse(m[1]!) < 10;
}
