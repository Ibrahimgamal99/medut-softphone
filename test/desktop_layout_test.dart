import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/features/dialer.dart';
import 'package:medut_phone/features/shell.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDb extends ChangeNotifier implements LocalDb {
  @override
  Future<HistoryPage> historyPage(HistoryQuery query, {HistoryCursor? after, int limit = 300}) async =>
      const HistoryPage([], []);

  @override
  Future<List<CallRecord>> calls({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => const [];

  @override
  Future<List<ChatMessage>> messages({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => const [];

  @override
  Future<int> missedSince(DateTime t) async => 0;

  @override
  Future<int> unreadCount() async => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The desktop window: one column like the phone with the keypad a tab,
/// both columns once it is wide (maximised), the same keypad moving across.
void main() {
  testWidgets('one column by default, two when wide; what is typed stays', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      for (final ch in ['plugins.it_nomads.com/flutter_secure_storage', 'medut/native']) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(MethodChannel(ch), (_) async => null);
      }
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => '/tmp');
      // Settings asks whether Medut starts at login (it only reads).
      launchAtStartup.setup(appName: 'Medut', appPath: '/tmp/medut-test');
      SharedPreferences.setMockInitialValues({
        'accounts': '[{"id":"a1","name":"Office PBX","user":"201","domain":"pbx.example.com","isDefault":true}]',
      });
      final store = await AccountStore.load();
      final settings = await AppSettings.load();
      final db = _FakeDb();
      final sip = SipService(store: store, settings: settings, db: db);
      sip.runtimes['a1'] = AccountRuntime(store.accounts.first, '')..status = RegStatus.registered;
      tester.view.physicalSize = const Size(420, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => settings),
          accountsProvider.overrideWith((_) => store),
          dbProvider.overrideWith((_) => db),
          contactsProvider.overrideWith((_) => ContactsService()),
          sipProvider.overrideWith((_) => sip),
        ],
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true, extensions: const [Tokens.light]),
          home: const HomeShell(),
        ),
      ));
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);

      // One column: the keypad is the first tab and is showing.
      expect(find.text('tabKeypad'), findsOneWidget);
      expect(find.byType(VerticalDivider), findsNothing);
      for (final d in ['2', '0', '1']) {
        await tester.tap(find.text(d).first);
      }
      await tester.pump();
      TextEditingController number() =>
          tester.widget<TextField>(find.descendant(of: find.byType(DialerScreen), matching: find.byType(TextField))).controller!;
      expect(number().text, '201');
      final state = tester.state(find.byType(DialerScreen));

      // Maximised: the keypad stands beside the tabs and leaves the bar.
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('tabKeypad'), findsNothing);
      expect(find.byType(VerticalDivider), findsOneWidget);
      expect(find.byType(DialerScreen), findsOneWidget);
      expect(tester.state(find.byType(DialerScreen)), same(state));
      expect(number().text, '201');
      // The pair fills the window: the keypad about a third, at the end.
      expect(tester.getSize(find.byType(DialerScreen)).width, HomeShell.paneWidthFor(1600));
      expect(tester.getTopRight(find.byType(DialerScreen)).dx, 1600);
      // A narrower two columns: the keypad at its least.
      tester.view.physicalSize = const Size(900, 760);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(DialerScreen)).width, HomeShell.paneMinWidth);

      // Back to one column: the keypad tab, still with the number.
      tester.view.physicalSize = const Size(420, 760);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('tabKeypad'), findsOneWidget);
      expect(number().text, '201');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2)); // debounces still running
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
