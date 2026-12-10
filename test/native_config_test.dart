import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDb extends ChangeNotifier implements LocalDb {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // At start-up the settings go to the engine before the translations have
  // loaded, and again once they have. The first send copies the ringtone out
  // (slow), so it could land last and put the call screen back in English.
  test('settings to the engine: an older send that finishes late never wins', () async {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final dir = Directory.systemTemp.createTempSync('medut_config');
    addTearDown(() => dir.deleteSync(recursive: true));
    m.setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    final sent = <Map<Object?, Object?>>[];
    m.setMockMethodCallHandler(const MethodChannel('medut/native'), (c) async {
      if (c.method == 'setConfig') sent.add(c.arguments as Map<Object?, Object?>);
      return null;
    });
    var first = true;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (c) async {
      if (first) {
        first = false;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      return dir.path;
    });
    SharedPreferences.setMockInitialValues({});
    final settings = await AppSettings.load();
    final sip = SipService(store: await AccountStore.load(), settings: settings, db: _FakeDb());

    // Read before the first wait, as the translations are.
    settings.traceSip = false;
    final older = sip.pushConfig();
    settings.traceSip = true;
    final newer = sip.pushConfig();
    await Future.wait([older, newer]);

    expect(sent, isNotEmpty);
    expect(sent.last['traceSip'], isTrue);
  });
}
