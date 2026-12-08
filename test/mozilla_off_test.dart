import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/state/mozilla_controller.dart';

void main() {
  test('the Firefox VPN is not offered to people in this release', () {
    // Turn it on again (in lib/state/mozilla_controller.dart) when it is fast enough, and change this test with it.
    expect(mozillaAvailable, isFalse);
  });
}
