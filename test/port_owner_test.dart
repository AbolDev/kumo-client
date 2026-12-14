import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/port_owner.dart';

void main() {
  const netstat = '''
Active Connections

  Proto  Local Address          Foreign Address        State           PID
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       1100
  TCP    127.0.0.1:2080         0.0.0.0:0              LISTENING       4321
  TCP    127.0.0.1:2080         127.0.0.1:50234        ESTABLISHED     4321
  TCP    [::]:8080              [::]:0                 ABHÖREN         777
  TCP    192.168.1.5:3000       0.0.0.0:0              LISTENING       999
''';

  test('the listener of a port is read by its columns, whatever language the state is written in', () {
    expect(parseNetstatOwner(netstat, 2080), 4321);
    expect(parseNetstatOwner(netstat, 135), 1100);
    expect(parseNetstatOwner(netstat, 8080), 777);
    // A connection is not a listener, and a listener on another address does not hold 127.0.0.1.
    expect(parseNetstatOwner(netstat, 50234), isNull);
    expect(parseNetstatOwner(netstat, 3000), isNull);
    expect(parseNetstatOwner(netstat, 9999), isNull);
  });

  test('the program name is read from tasklist and lsof', () {
    expect(parseTasklistName('"chrome.exe","4321","Console","1","120,000 K"\r\n'), 'chrome.exe');
    expect(parseTasklistName('INFO: No tasks are running which match the specified criteria.'), isNull);
    final o = parseLsofOwner('p4321\ncnode\n');
    expect(o!.pid, 4321);
    expect(o.name, 'node');
    expect(parseLsofOwner(''), isNull);
  });

  test('Kumo\'s own programs are told apart, and the system\'s are never offered to be closed', () {
    expect(isKumoProgram('kumo-core.exe'), isTrue);
    expect(isKumoProgram('KUMO-XRAY.EXE'), isTrue);
    expect(isKumoProgram('chrome.exe'), isFalse);
    expect(closablePortOwner((pid: 4321, name: 'chrome.exe')), isTrue);
    expect(closablePortOwner((pid: 4, name: 'System')), isFalse);
    expect(closablePortOwner((pid: 800, name: 'svchost.exe')), isFalse);
    expect(closablePortOwner((pid: 800, name: '')), isFalse);
  });
}
