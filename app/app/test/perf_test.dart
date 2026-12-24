import 'package:flutter_test/flutter_test.dart';
import 'package:xtune_client/state/app_state.dart';

void main() {
  test('jsonEquals diffs nested status maps so an unchanged poll can skip a rebuild', () {
    final a = {
      'running': true,
      'up': 10,
      'outbounds': [
        {'id': 'a', 'alive': true, 'delayMs': 40},
      ],
    };
    final same = {
      'running': true,
      'up': 10,
      'outbounds': [
        {'id': 'a', 'alive': true, 'delayMs': 40},
      ],
    };
    final changed = {
      'running': true,
      'up': 11,
      'outbounds': [
        {'id': 'a', 'alive': true, 'delayMs': 40},
      ],
    };
    expect(jsonEquals(a, same), isTrue);
    expect(jsonEquals(a, changed), isFalse);
    expect(jsonEquals(a, {'running': true}), isFalse);
    expect(statusPollInterval, const Duration(seconds: 2));
  });
}
