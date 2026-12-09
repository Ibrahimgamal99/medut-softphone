import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/sip/recovery.dart';

void main() {
  test('the reconnect ladder stretches to five minutes and stays', () {
    expect([for (var i = 0; i < 6; i++) rungDelay(i).inSeconds], [20, 45, 120, 300, 300, 300]);
    expect(rungDelay(-1).inSeconds, 20);
  });

  test('connection resets are spaced out', () {
    final t = DateTime(2026, 12, 9, 12);
    expect(flushAllowed(null, t), isTrue);
    expect(flushAllowed(t, t.add(const Duration(seconds: 14))), isFalse);
    expect(flushAllowed(t, t.add(const Duration(seconds: 15))), isTrue);
  });

  test('a wrong password is not retried harder', () {
    for (final code in [401, 403, 404, 407]) {
      expect(escalates(code), isFalse, reason: '$code');
    }
    for (final code in [0, 408, 480, 503]) {
      expect(escalates(code), isTrue, reason: '$code');
    }
  });

  test('a call with no audio for a minute is gone', () {
    final t = DateTime(2026, 12, 9, 12);
    expect(lostTooLong(null, t), isFalse);
    expect(lostTooLong(t, t.add(const Duration(seconds: 59))), isFalse);
    expect(lostTooLong(t, t.add(const Duration(seconds: 60))), isTrue);
  });
}
