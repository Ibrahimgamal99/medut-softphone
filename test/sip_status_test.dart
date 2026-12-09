import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/sip/sip_status.dart';

void main() {
  test('reads the code and phrase of a SIP status', () {
    expect(sipStatus('180 Ringing'), (180, 'Ringing'));
    expect(sipStatus(' 486 Busy Here '), (486, 'Busy Here'));
    expect(sipStatus('486 Busy Here,Q.850;cause=17'), (486, 'Busy Here')); // a Reason header's tail
    expect(sipStatus('Network unreachable'), isNull);
    expect(sipStatus(null), isNull);
    expect(sipStatus('1800 tokens'), isNull);
  });

  test('only a 180 means the far end rings', () {
    expect(farEndRinging('180 Ringing'), isTrue);
    expect(farEndRinging(null), isTrue);
    expect(farEndRinging(''), isTrue);
    expect(farEndRinging('183 Session Progress'), isFalse);
  });

  test('rang, then timed out, is no answer', () {
    expect(rangOut(true, 480), isTrue);
    expect(rangOut(true, 408), isTrue);
    expect(rangOut(true, 503), isTrue);
    expect(rangOut(false, 480), isFalse);
    expect(rangOut(true, 486), isFalse);
    expect(rangOut(true, 603), isFalse);
  });
}
