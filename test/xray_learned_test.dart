import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/core/proxy_config.dart';
import 'package:kumo/core/xray_learned.dart';

const _key = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO_-';
const _link = 'vless://11111111-2222-3333-4444-555555555555@h.example.com:443?encryption=none&security=reality&sni=a.example.com&fp=chrome&pbk=$_key&sid=ab12&type=tcp';

void main() {
  tearDown(() {
    XrayLearned.clear();
    XrayLearned.onChange = null;
  });

  test('a Reality server runs on sing-box until a test finds that only Xray reaches it', () {
    final c = parseLink('$_link#one')!;
    expect(c.usesReality, isTrue);
    expect(c.preferXray, isFalse);
    expect(c.useXray('singbox'), isFalse);

    XrayLearned.learn(c.link);
    expect(c.preferXray, isTrue);
    expect(c.useXray('singbox'), isTrue);
    // The same server under another name is the same server; another one is not.
    expect(parseLink('$_link#two')!.preferXray, isTrue);
    expect(parseLink(_link.replaceFirst('h.example.com', 'g.example.com'))!.preferXray, isFalse);
    // The key of the server (used to drop duplicates) does not change.
    expect(c.key, parseLink(_link)!.key);
  });

  test('what was learned is kept and taken back, and kept only when it is new', () {
    final saved = <String>[];
    XrayLearned.onChange = saved.add;
    XrayLearned.learn('$_link#one');
    XrayLearned.learn('$_link#two');
    expect(saved, hasLength(1));
    XrayLearned.clear();
    expect(XrayLearned.has(_link), isFalse);
    XrayLearned.restore(saved.single);
    expect(XrayLearned.has(_link), isTrue);
    XrayLearned.restore('not json');
    XrayLearned.restore(null);
    expect(XrayLearned.has(_link), isTrue);
  });
}
