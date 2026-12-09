import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/state/mozilla_controller.dart';

void main() {
  test('the Firefox VPN is offered to people', () {
    // It was off while it was too slow; the HTTP/2 version is offered. Turning it off again changes this test with it.
    expect(mozillaAvailable, isTrue);
  });
}
