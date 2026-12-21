import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/desktop/engine_log.dart';
import 'package:medut_phone/features/log_screen.dart';

void main() {
  group('redaction', () {
    test('a digest answer keeps its names, never its values', () {
      final out = EngineLog.redact(
          'Authorization: Digest username="201", realm="pbx", nonce="abc123", response="d41d8cd98f00b204e9800998ecf8427e", cnonce="x9", opaque="o1"');
      expect(out, contains('username="201"'));
      expect(out, contains('response="***"'));
      expect(out, contains('nonce="***"'));
      expect(out, isNot(contains('d41d8cd9')));
      expect(out, isNot(contains('abc123')));
    });

    test('passwords, tokens and bearer keys go', () {
      expect(EngineLog.redact('password=hunter2;user=201'), 'password=***;user=201');
      expect(EngineLog.redact('{"pass":"dummy","turn_pass":"dummy"}'), isNot(contains('dummy')));
      expect(EngineLog.redact('{"token": "abcdef"}'), '{"token": "***"}');
      expect(EngineLog.redact('Authorization: Bearer abcdefghijkl'), 'Authorization: Bearer ***');
      expect(EngineLog.redact('eyJhbGciOi.eyJzdWIiOi.sig-nature'), '<jwt>');
    });

    test("the phone's push token and whole values go", () {
      expect(
        EngineLog.redact('Contact: <sip:201@10.0.0.5;transport=tls;pn-provider=fcm;pn-prid=dQw4w9WgXcQ:APA91bH-x_y;pn-param=medut>'),
        'Contact: <sip:201@10.0.0.5;transport=tls;pn-provider=fcm;pn-prid=***;pn-param=medut>',
      );
      expect(EngineLog.redact('<sip:201@pbx;pn-prid=abc123>'), '<sip:201@pbx;pn-prid=***>');
      expect(EngineLog.redact('password=ab,cd user=201'), 'password=*** user=201');
      expect(EngineLog.redact('{"password": "two words, and a comma", "user": "201"}'), '{"password": "***", "user": "201"}');
      expect(EngineLog.redact(r'{"secret":"a\"b"}'), '{"secret":"***"}');
    });

    test('an ordinary line is left as it is', () {
      const line = '12:04:07  Office: registered (retry 30s)';
      expect(EngineLog.redact(line), line);
    });
  });

  test('failures read red, retries amber, the rest plain', () {
    expect(levelOf('Office: failed — 403 Forbidden'), LogLevel.error);
    expect(levelOf('SIP/2.0 486 Busy Here'), LogLevel.error);
    expect(levelOf('Office: reconnecting (retry 20s)'), LogLevel.warning);
    expect(levelOf('hanging up c1: end & answer'), LogLevel.warning);
    expect(levelOf('Office: registered'), LogLevel.info);
  });

  test('search keeps matching lines, newest first', () {
    expect(filterLog(['a REGISTER', 'b INVITE', 'c register'], 'register'), ['c register', 'a REGISTER']);
    expect(filterLog(['1', '2'], ''), ['2', '1']);
  });

  test('the shared header names accounts, never their passwords', () {
    final cfg = SipAccountConfig(id: 'a1', name: 'Office', user: '201', domain: 'pbx.example.com', password: 's3cret!', transport: 'tls');
    final header = logHeaderFor([(cfg, 'registered', '')], app: '2.3.0', sdk: '2.2.0', os: 'linux', online: true, at: DateTime(2026, 12, 9));
    expect(header, contains('201@pbx.example.com TLS — registered'));
    expect(header, isNot(contains('s3cret')));
  });
}
