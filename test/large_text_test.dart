import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/features/activity.dart';
import 'package:medut_phone/features/contacts_screen.dart';
import 'package:medut_phone/features/dialer.dart';
import 'package:medut_phone/features/settings_screen.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _now = DateTime.now();

CallRecord _call(int id, String number, CallResult result, {String name = '', int sec = 0, double? mos}) => CallRecord(
      id: id,
      accountId: 'a1',
      accountName: 'Office PBX',
      number: number,
      name: name,
      direction: result == CallResult.missed ? CallDirection.incoming : CallDirection.outgoing,
      result: result,
      startedAt: _now.subtract(Duration(minutes: id)),
      durationSec: sec,
      mos: mos,
    );

final _history = [
  _call(1, '+20 100 987 6543', CallResult.missed),
  _call(2, '214', CallResult.answered, name: 'Mohamed Abdelrahman El-Sayed Mahmoud', sec: 252, mos: 4.1),
  _call(3, '220', CallResult.answered, name: 'Reception', sec: 65, mos: 3.2),
];

class _FakeDb extends ChangeNotifier implements LocalDb {
  @override
  Future<HistoryPage> historyPage(HistoryQuery query, {HistoryCursor? after, int limit = 300}) async =>
      HistoryPage(_history, const []);

  @override
  Future<List<CallRecord>> calls({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => _history;

  @override
  Future<List<ChatMessage>> messages({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Every phone screen at large text sizes on a small phone (360×640): no
/// row, label or key runs out of its space.
void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
  });

  // One widget test: easy_localization loads its strings once per test file.
  testWidgets('every screen fits large text on a small phone', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('medut/native'), (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => '/tmp');
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a1","name":"Office PBX","user":"201","domain":"pbx.example.com","isDefault":true}]',
    });
    final store = await AccountStore.load();
    final settings = await AppSettings.load();
    final db = _FakeDb();
    final sip = SipService(store: store, settings: settings, db: db);
    sip.runtimes['a1'] = AccountRuntime(store.accounts.first, '')..status = RegStatus.registered;
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final screen = ValueNotifier<int>(0);
    final scale = ValueNotifier<double>(1);
    final screens = <String, Widget Function()>{
      'keypad': () => DialerScreen(addCallMode: ValueNotifier(false)),
      'calls': () => const ActivityScreen(),
      'contacts': () => const ContactsScreen(),
      'settings': () => const SettingsScreen(),
    };
    await tester.pumpWidget(ProviderScope(
      overrides: [
        settingsProvider.overrideWith((_) => settings),
        accountsProvider.overrideWith((_) => store),
        dbProvider.overrideWith((_) => db),
        contactsProvider.overrideWith((_) => ContactsService()),
        sipProvider.overrideWith((_) => sip),
      ],
      child: EasyLocalization(
        supportedLocales: const [Locale('en'), Locale('de'), Locale('ar')],
        path: 'assets/translations',
        startLocale: const Locale('en'),
        saveLocale: false,
        child: Builder(
          builder: (context) => MaterialApp(
            locale: context.locale,
            supportedLocales: context.supportedLocales,
            localizationsDelegates: context.localizationDelegates,
            theme: ThemeData(useMaterial3: true, extensions: const [Tokens.light]),
            builder: (context, child) => ValueListenableBuilder<double>(
              valueListenable: scale,
              builder: (context, s, _) =>
                  MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(s)), child: child!),
            ),
            home: ValueListenableBuilder<int>(
              valueListenable: screen,
              builder: (_, i, _) => Scaffold(body: SafeArea(child: screens.values.elementAt(i)())),
            ),
          ),
        ),
      ),
    ));
    for (var i = 0; i < 50 && find.byType(Scaffold).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }

    final problems = <String>[];
    final before = FlutterError.onError;
    FlutterError.onError = (d) {
      problems.add(d.exceptionAsString().split("\n").first);
      if (const bool.fromEnvironment("SHOW")) debugPrint(d.toString());
    };
    addTearDown(() => FlutterError.onError = before);
    Future<void> check(String lang) async {
      for (final s in [1.0, 1.5, 2.0]) {
        for (var i = 0; i < screens.length; i++) {
          final seen = problems.length;
          scale.value = s;
          screen.value = i;
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump(const Duration(milliseconds: 400));
          for (final p in problems.sublist(seen)) {
            problems[problems.indexOf(p)] = '$lang ${screens.keys.elementAt(i)} ×$s: $p';
          }
        }
      }
    }

    await check('en');
    // The lists were filled, not just empty screens.
    scale.value = 1;
    screen.value = 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final filled = find.text('Reception').evaluate().isNotEmpty;
    for (final lang in ['de', 'ar']) {
      final ctx = tester.element(find.byType(Scaffold).first);
      await tester.runAsync(() => ctx.setLocale(Locale(lang)));
      await tester.pump();
      await check(lang);
    }
    FlutterError.onError = before;
    expect(filled, isTrue);
    expect(problems.toSet().toList(), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
