import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/app.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDb extends ChangeNotifier implements LocalDb {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The call screens (Android, iOS, desktop) are not Flutter widgets: their
/// words reach the engine with the settings. They must be the app's language
/// from the start, and follow it.
void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
  });

  testWidgets('the call screens get the translations once loaded, and the new ones on a language change', (tester) async {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => '/tmp');
    final sent = <Map<Object?, Object?>>[];
    m.setMockMethodCallHandler(const MethodChannel('medut/native'), (c) async {
      if (c.method == 'setConfig') sent.add(c.arguments as Map<Object?, Object?>);
      return null;
    });
    SharedPreferences.setMockInitialValues({});
    final store = await AccountStore.load();
    final settings = await AppSettings.load();
    final db = _FakeDb();
    final sip = SipService(store: store, settings: settings, db: db)..tr = ((k) => k.tr()); // as main.dart

    await tester.pumpWidget(EasyLocalization(
      supportedLocales: const [Locale('en'), Locale('ar'), Locale('fa')],
      path: 'assets/translations',
      startLocale: const Locale('ar'),
      saveLocale: false,
      child: ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => settings),
          accountsProvider.overrideWith((_) => store),
          dbProvider.overrideWith((_) => db),
          contactsProvider.overrideWith((_) => ContactsService()),
          sipProvider.overrideWith((_) => sip),
        ],
        child: const MedutPhoneApp(),
      ),
    ));
    String? excellent() => (sent.lastOrNull?['labels'] as Map?)?['signalExcellent'] as String?;
    // Translations load from the assets: give them time, then a few frames more.
    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 150 && !ok(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
    }

    await until(() => excellent() == 'ممتازة');
    expect(excellent(), 'ممتازة');

    await tester.element(find.byType(Scaffold).first).setLocale(const Locale('fa'));
    await until(() => excellent() == 'عالی');
    expect(excellent(), 'عالی');
  });
}
