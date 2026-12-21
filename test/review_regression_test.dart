import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/core/people.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/desktop/call_links.dart';
import 'package:medut_phone/desktop/contact_import.dart';
import 'package:medut_phone/desktop/engine.dart' show DesktopEngine;
import 'package:medut_phone/desktop/engine_config.dart' show EngineConfig;
import 'package:medut_phone/sip/native_bridge.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => NativeBridge.instance.host = null);

  test('mixed digits in address book, rules and search', () {
    for (final n in ['201', '۲۰۱', '٢٠١', '2۰1']) {
      expect(ContactsService.normalize(n), '201');
      expect(numberKey(n), '201');
      expect(sameNumber(n, '201'), isTrue);
      expect(matchesQuery('كيان ۲۰۱', ['کیان $n']), isTrue);
      expect(parseContactsFile('Name,Phone\nKian,$n').single.numbers, ['201']);
      expect(parseContactsFile('BEGIN:VCARD\nFN:Kian\nTEL:$n\nEND:VCARD').single.numbers, ['201']);
      expect(const DialRule(pattern: '۲XX', accountId: 'a').matches(n), isTrue);
    }
    expect(numberKey('sara@pbx2.example.com'), isNot('2'));
    expect(LaunchRequest.target('sip:user%xx@host'), isNull);
    expect(LaunchRequest.target('sip:۲%30۱@pbx2'), '201@pbx2');
    expect(LaunchRequest.target('sip:201@pbx2.test'), '201@pbx2.test');
  });

  test('provisioning parses addresses, never guesses a transport from a name', () {
    const json = '{"uri":"201@[2001:db8::1]:5061","name":"transport"}';
    final c = SipAccountConfig.parseProvisioning(json)!;
    expect(c.domain, '[2001:db8::1]');
    expect(c.port, 5061);
    expect(SipAccountConfig.transportSpecified(json), isFalse);
    expect(SipAccountConfig.parseProvisioning('sips:x@[::1]')!.transport, 'tls');
    for (final s in [
      'sip:x:p%4@host',
      'sip:x@host:0',
      'sip:x@host:65536',
      'sip:x@host;transport=bogus',
      '{"uri":"x@host:no"}',
      '{"uri":"x@host","transport":"ws","media_enc":"sdes","server_url":"ws://host/ws"}',
      '{"uri":"x@host","transport":"wss","server_url":"ws://host/ws"}',
    ]) {
      expect(SipAccountConfig.parseProvisioning(s), isNull, reason: s);
    }
  });

  test('a rejected write keeps the previous in-memory list', () async {
    NativeBridge.instance.host = (method, args) async {
      if (method == 'getAccounts') return <Object?>[];
      throw StateError('locked');
    };
    final store = await AccountStore.load();
    expect(await store.save(SipAccountConfig.parseProvisioning('sips:a@host')!), isFalse);
    expect(store.accounts, isEmpty);
  });

  test('cold desktop config uses persisted network settings', () async {
    SharedPreferences.setMockInitialValues({'regExpires': 600, 'keepaliveSec': 48});
    final settings = await AppSettings.load();
    final c = EngineConfig(await SipService.engineSettings(settings));
    expect(c.regExpires, 600);
    expect(c.keepaliveSec, 48);
    expect(c.traceSip, isFalse);
    final engine = DesktopEngine.instance;
    final original = engine.config;
    addTearDown(() => engine.config = original);
    engine.config = c;
    final first = engine.medutConfig();
    expect(first.regExpires, 600);
    expect(first.keepaliveIntervalMs, 48000);
    expect(first.traceSip, isFalse);
  });

  const vault = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(vault, null));

  test('overnight hours use the starting weekday even after midnight', () async {
    SharedPreferences.setMockInitialValues({
      'officeHours': true,
      'officeDays': '1',
      'officeStart': '22:00',
      'officeEnd': '06:00',
    });
    final s = await AppSettings.load();
    final c = EngineConfig(await SipService.engineSettings(s));
    for (final at in [DateTime(2026, 1, 5, 23), DateTime(2026, 1, 6, 5)]) {
      expect(s.effectiveStatus(at), MyStatus.available);
      expect(c.effectiveStatus(at), 'available');
    }
    expect(s.effectiveStatus(DateTime(2026, 1, 6, 6)), MyStatus.dnd);
    expect(c.effectiveStatus(DateTime(2026, 1, 5, 5)), 'dnd');
  });

  test('dialled extensions normalize Persian digits, named SIP users retain their form', () {
    final pbx = SipAccountConfig.parseProvisioning('sips:a@pbx')!;
    expect(SipService.uriFor(pbx, '۲۰۱'), '201@pbx');
    expect(SipService.uriFor(pbx, 'Sara۱@pbx2'), 'Sara۱@pbx2');
    expect(SipAccountConfig.parseProvisioning('sips:Sara۱@pbx')!.user, 'Sara۱');
  });

  test('TURN migration verifies secure data before forgetting preferences', () async {
    const raw = '[{"url":"turn:example.test","user":"test","pass":"fixture-turn"}]';
    SharedPreferences.setMockInitialValues({'iceServers': raw});
    final prefs = await SharedPreferences.getInstance();
    String? stored;
    var ignoreWrites = true;
    messenger.setMockMethodCallHandler(vault, (call) async {
      if (call.method == 'write' && !ignoreWrites) stored = call.arguments['value'] as String;
      if (call.method == 'read') return stored;
      return null;
    });
    final s = await AppSettings.load();
    expect(s.serversUnavailable, isTrue);
    expect(prefs.getString('iceServers'), raw);
    ignoreWrites = false;
    await s.loadServers();
    expect(s.serversUnavailable, isFalse);
    expect(prefs.containsKey('iceServers'), isFalse);
    expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('fixture-turn')));
    final after = await AppSettings.load();
    expect(after.iceServers.single['id'], isNotEmpty);
    expect(after.iceServers.single['pass'], 'fixture-turn');
  });

  test('a missing native channel never enables the legacy writer at application startup', () async {
    final store = await AccountStore.load(requireNative: true);
    expect(store.readFailed, isTrue);
    expect(await store.save(SipAccountConfig.parseProvisioning('sips:a@pbx')!), isFalse);
    expect((await SharedPreferences.getInstance()).containsKey('accounts'), isFalse);
  });

  test('a locked repository blocks writes until a successful read', () async {
    var locked = true;
    NativeBridge.instance.host = (method, args) async {
      if (locked) throw StateError('keyring unavailable');
      return <Object?>[];
    };
    final store = await AccountStore.load();
    expect(store.readFailed, isTrue);
    expect(await store.remove('test'), isFalse);
    locked = false;
    await store.retryRead();
    expect(store.readFailed, isFalse);
  });

  test('legacy accounts survive a false acknowledgement from the platform', () async {
    const old = '[{"id":"one","name":"test","user":"a","domain":"pbx.test"}]';
    SharedPreferences.setMockInitialValues({'accounts': old});
    messenger.setMockMethodCallHandler(vault, (call) async => 'fixture');
    NativeBridge.instance.host = (method, args) async => method == 'getAccounts' ? <Object?>[] : null;
    final store = await AccountStore.load();
    expect(store.readFailed, isTrue);
    expect((await SharedPreferences.getInstance()).getString('accounts'), old);
  });
}
