import 'dart:io';

import 'win_tools.dart';

/// The program that listens on a port of this computer.
typedef PortOwner = ({int pid, String name});

/// Who listens on [port] at 127.0.0.1 (a listener on every address holds it too), or null when that cannot be told (nobody does,
/// the tool is missing, or the system does not say).
Future<PortOwner?> portOwner(int port) async {
  try {
    if (Platform.isWindows) {
      final r = await Process.run(winTool('netstat'), ['-ano', '-p', 'TCP']);
      final pid = parseNetstatOwner('${r.stdout}', port);
      if (pid == null) return null;
      final t = await Process.run(winTool('tasklist'), ['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH']);
      return (pid: pid, name: parseTasklistName('${t.stdout}') ?? '');
    }
    final r = await Process.run('lsof', ['-nP', '-iTCP:$port', '-sTCP:LISTEN', '-Fpc']);
    return parseLsofOwner('${r.stdout}');
  } catch (_) {
    return null;
  }
}

/// The process id of the listener on [port] in the output of `netstat -ano -p TCP`. Read by columns (a listener has no foreign
/// address, `0.0.0.0:0`), not by the word LISTENING, which Windows writes in the language of the system.
int? parseNetstatOwner(String output, int port) {
  for (final line in output.split('\n')) {
    final p = line.trim().split(RegExp(r'\s+'));
    if (p.length < 5 || p[0].toUpperCase() != 'TCP') continue;
    final local = p[1], foreign = p[2];
    if (!foreign.endsWith(':0')) continue;
    final at = local.lastIndexOf(':');
    if (at < 0 || int.tryParse(local.substring(at + 1)) != port) continue;
    final host = local.substring(0, at);
    if (host != '127.0.0.1' && host != '0.0.0.0' && host != '[::]') continue;
    final pid = int.tryParse(p.last);
    if (pid != null) return pid;
  }
  return null;
}

/// The program name in the output of `tasklist /FO CSV /NH` (`"kumo-core.exe","1234",...`), or null.
String? parseTasklistName(String output) {
  final m = RegExp(r'^"([^"]+)"', multiLine: true).firstMatch(output.trim());
  return m?.group(1);
}

/// The first listener in the output of `lsof -Fpc` (`p1234`, `cname` lines).
PortOwner? parseLsofOwner(String output) {
  int? pid;
  for (final line in output.split('\n')) {
    final l = line.trim();
    if (l.startsWith('p')) {
      pid = int.tryParse(l.substring(1));
    } else if (l.startsWith('c') && pid != null) {
      return (pid: pid, name: l.substring(1));
    }
  }
  return null;
}

/// The programs that are Kumo's own (a core, a helper), left running by an earlier connection or kept as the always-on proxy.
bool isKumoProgram(String name) {
  final n = name.toLowerCase().replaceAll('.exe', '');
  return n == 'kumo-core' || n == 'kumo-xray' || n == 'kumo-awg' || n == 'kumo-dns' || n == 'kumo-slipstream';
}

/// Whether the user may be offered to close [owner]: not Kumo itself, and not a program the system lives on.
bool closablePortOwner(PortOwner owner) {
  if (owner.pid <= 4 || owner.pid == pid) return false;
  final n = owner.name.toLowerCase().replaceAll('.exe', '');
  const system = {'', 'system', 'svchost', 'services', 'lsass', 'wininit', 'winlogon', 'csrss', 'smss', 'init', 'systemd', 'launchd', 'kernel_task'};
  return !system.contains(n) && n != 'kumo';
}

/// Closes [owner]. False when the system refused (a program of another user, or one that needs more rights).
Future<bool> closePortOwner(PortOwner owner) async {
  try {
    if (Platform.isWindows) {
      final r = await Process.run(winTool('taskkill'), ['/F', '/PID', '${owner.pid}']);
      return r.exitCode == 0;
    }
    return Process.killPid(owner.pid);
  } catch (_) {
    return false;
  }
}
