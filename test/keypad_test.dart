import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/core/bidi.dart' show latinDigits;
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/features/dialer.dart';
import 'package:medut_phone/features/status.dart' show MeAvatar;
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A call history: empty unless a test fills it.
class _FakeDb extends ChangeNotifier implements LocalDb {
  List<CallRecord> records = const [];

  @override
  Future<List<CallRecord>> calls({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => records;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late AccountStore store;
  late SipService sip;
  final account = SipAccountConfig(id: 'a1', name: 'Office PBX', user: '201', domain: 'pbx.example.com', isDefault: true);

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    // No native engine in tests: every call answers null.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('medut/native'), (_) async => null);
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a1","name":"Office PBX","user":"201","domain":"pbx.example.com","isDefault":true}]',
    });
    store = await AccountStore.load();
  });

  CallRecord called(String number, String name) => CallRecord(
        accountId: 'a1', accountName: 'Office PBX', number: number, name: name,
        direction: CallDirection.outgoing, result: CallResult.answered, startedAt: DateTime(2026, 12, 1),
      );

  Future<void> pump(WidgetTester tester, Size size,
      {RegStatus status = RegStatus.registered,
      List<CallRecord> history = const [],
      ValueNotifier<int>? tab,
      double above = 0}) async {
    final settings = await AppSettings.load();
    final db = _FakeDb()..records = history;
    sip = SipService(store: store, settings: settings, db: db);
    sip.runtimes['a1'] = AccountRuntime(account, '')..status = status;
    tester.view.physicalSize = size;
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
        home: Scaffold(
          body: SafeArea(
            child: tab == null
                ? Column(children: [
                    SizedBox(height: above),
                    Expanded(child: DialerScreen(addCallMode: ValueNotifier(false))),
                  ])
                // The desktop's tabs: the keypad first, another tab in front.
                : ValueListenableBuilder<int>(
                    valueListenable: tab,
                    builder: (_, i, _) => IndexedStack(index: i, children: [
                      DialerScreen(addCallMode: ValueNotifier(false), onShow: () => tab.value = 0),
                      const Center(child: Text('another tab')),
                    ]),
                  ),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('two accounts: "Call from" under the number picks one, and the keys still fit 360', (tester) async {
    await store.save(SipAccountConfig(id: 'a2', name: 'Home PBX', user: '305', domain: 'home.example.com'));
    await pump(tester, const Size(360, 640));
    expect(tester.takeException(), isNull);
    expect(find.text('callFrom'), findsOneWidget);
    expect(find.text('Office PBX · 201@pbx.example.com'), findsOneWidget);
    expect(find.text('9'), findsOneWidget); // the keys are all there
  });

  for (final size in const [Size(360, 640), Size(412, 915)]) {
    testWidgets('fits ${size.width.toInt()}×${size.height.toInt()} and types digits', (tester) async {
      await pump(tester, size);
      expect(tester.takeException(), isNull);
      expect(find.byType(MeAvatar), findsOneWidget);
      expect(find.text('callFrom'), findsNothing); // one account: nothing to pick
      for (final d in ['2', '0', '1']) {
        await tester.tap(find.text(d).first);
      }
      await tester.pump();
      // Typed into the number (the avatar shows your extension, 201, too).
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '201');
      expect(find.descendant(of: find.byType(MeAvatar), matching: find.text('201')), findsWidgets); // in the circle and as the name
    });
  }

  TextEditingController number(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!;

  Future<void> keys(WidgetTester tester, String digits) async {
    for (final d in digits.split('')) {
      await tester.tap(find.text(d).last);
    }
    await tester.pump();
  }

  testWidgets('keys go in at the cursor, delete takes the one before it', (tester) async {
    await pump(tester, const Size(412, 915));
    await keys(tester, '201');
    final c = number(tester);
    expect(c.text, '201');
    c.selection = const TextSelection.collapsed(offset: 1);
    await keys(tester, '9');
    expect((c.text, c.selection.baseOffset), ('2901', 2));
    await tester.tap(find.byTooltip('delete'));
    expect((c.text, c.selection.baseOffset), ('201', 1));
    c.selection = const TextSelection(baseOffset: 0, extentOffset: 2);
    await keys(tester, '5');
    expect(c.text, '51');
    await tester.longPress(find.byIcon(Icons.backspace_outlined));
    expect(c.text, '');
  });

  testWidgets('a number from a link fills the keypad, open or not yet', (tester) async {
    dialFill.value = '٠١٠٠ 123';
    await pump(tester, const Size(412, 915));
    expect(number(tester).text, '0100123'); // numbers only: the space is left out
    expect(dialFill.value, isNull);
    dialFill.value = '+201001234567';
    await tester.pump();
    expect(number(tester).text, '+201001234567');
  });

  testWidgets('the keys stay put while typing, as matches come and go', (tester) async {
    await pump(tester, const Size(360, 640), history: [called('204', 'Sara'), called('2015550123', 'Omar')]);
    Map<String, Rect> where() => {
          for (final k in ['1', '5', '#']) k: tester.getRect(find.text(k).last),
          'call': tester.getRect(find.byIcon(Icons.call).last),
        };
    final before = where();
    await keys(tester, '20');
    expect(find.text('Sara'), findsOneWidget);
    expect(where(), before);
    await keys(tester, '15550123987654321');
    expect(tester.takeException(), isNull);
    expect(where(), before);
  });

  // A phone (412×891) whose keypad tab also shows lines above it (offline,
  // the battery card) and the tab bar: the keys give way, the best match
  // shows whole.
  for (final above in const [120.0, 200.0, 260.0]) {
    testWidgets('${above.toInt()} px taken above the keypad: the keys make room for one whole match', (tester) async {
      await pump(tester, const Size(412, 891), status: RegStatus.failed, history: [called('204', 'Sara')], above: above);
      await keys(tester, '20');
      expect(tester.takeException(), isNull);
      final list = tester.getRect(find.byType(ListView));
      final row = tester.getRect(find.ancestor(of: find.text('Sara'), matching: find.byType(InkWell)).first);
      expect(row.top, greaterThanOrEqualTo(list.top - 0.5));
      expect(row.bottom, lessThanOrEqualTo(list.bottom + 0.5));
    });
  }

  testWidgets('Arabic-Indic and Persian digits come out as 0-9', (tester) async {
    await pump(tester, const Size(412, 915));
    await tester.enterText(find.byType(TextField), '٠١٠ ۱۲۳');
    expect(number(tester).text, '010123');
    expect(latinDigits('+٢٠ ۹'), '+20 9');
  });

  testWidgets('numbers only: letters, spaces and dashes are left out', (tester) async {
    await pump(tester, const Size(412, 915), history: [called('204', 'Sara')]);
    await tester.enterText(find.byType(TextField), 'sar');
    await tester.pump();
    expect(number(tester).text, '');
    expect(find.text('Sara', findRichText: true), findsNothing);
    await tester.enterText(find.byType(TextField), '+20 (100) 123-4567');
    await tester.pump();
    expect(number(tester).text, '+201001234567');
    await tester.enterText(find.byType(TextField), '2a0b4');
    await tester.pump();
    expect(number(tester).text, '204');
    expect(find.text('Sara', findRichText: true), findsOneWidget); // matched by number
    expect(dialOnly('sip:alice@pbx'), '');
    expect(dialOnly('*43#'), '*43#');
    expect(dialOnly('\u0660\u0661\u0662'), '012');
  });

  testWidgets('Go with nothing typed brings back the last number called', (tester) async {
    await pump(tester, const Size(412, 915), history: [called('204', 'Sara')]);
    await tester.showKeyboard(find.byType(TextField));
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(number(tester).text, '204');
  });

  testWidgets('phone: the keypad types, never the phone keyboard', (tester) async {
    await pump(tester, const Size(360, 640));
    expect(find.byTooltip('dialTypeKeyboard'), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).keyboardType, TextInputType.none);
    expect(find.text('5'), findsOneWidget);
  });

  testWidgets('Android: no handle under the cursor; a selection keeps its two', (tester) async {
    await pump(tester, const Size(412, 915));
    await keys(tester, '01001');
    final field = find.byType(EditableText);
    final handles = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter.runtimeType.toString() == '_TextSelectionHandlePainter');
    await tester.tap(field);
    await tester.pump(const Duration(milliseconds: 400));
    expect(handles, findsNothing);
    await tester.tapAt(const Offset(10, 300));
    await tester.pumpAndSettle();
    await tester.longPress(field);
    await tester.pump(const Duration(milliseconds: 400));
    expect(handles, findsNWidgets(2));
  });

  testWidgets('desktop: typed with no field in use, a number goes into the dialer', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await pump(tester, const Size(412, 915));
      expect(find.byTooltip('dialTypeKeyboard'), findsNothing);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final c = number(tester);
      // A shortcut is not a number.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit5);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(c.text, '');
      // The first key goes in and the field takes the keyboard; the rest
      // reach it through the input method like any text field.
      await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
      await tester.pump();
      expect(c.text, '3');
      expect(tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(c.text, '');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('desktop: a number typed on another tab brings up the keypad tab with it', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final tab = ValueNotifier(1);
      await pump(tester, const Size(420, 760), tab: tab);
      expect(find.text('another tab'), findsOneWidget);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.digit7);
      await tester.pump();
      await tester.pump();
      expect(tab.value, 0);
      expect(number(tester).text, '7');
      expect(tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus, isTrue);
      // The cursor after it, not the number selected: the next digit adds on.
      expect(number(tester).selection, const TextSelection.collapsed(offset: 1));
      // Away and back: the number keeps its cursor too.
      tab.value = 1;
      await tester.pump();
      tab.value = 0;
      await tester.pump();
      await tester.pump();
      expect(number(tester).selection, const TextSelection.collapsed(offset: 1));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('desktop: one control for you in the header, the avatar with your name (no account pill beside it)', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await pump(tester, const Size(420, 760), tab: ValueNotifier(0));
      expect(find.byType(MeAvatar), findsOneWidget);
      expect(find.descendant(of: find.byType(MeAvatar), matching: find.textContaining('statusAvailable', findRichText: true)), findsOneWidget);
      // One account: nothing to choose, so no "Call from".
      expect(find.text('callFrom'), findsNothing);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the number goes once the call is up (a moment after Call), and stays if no call comes', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux; // no microphone prompt
    try {
      await pump(tester, const Size(412, 915));
      await keys(tester, '201');
      await tester.tap(find.byIcon(Icons.call).last);
      await tester.pump();
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '201'); // the engine has not answered yet
      sip.calls.add(ActiveCall(id: 'c1', runtime: sip.runtimes['a1']!, number: '201', name: '', phase: Phase.outgoing));
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      sip.notifyListeners();
      await tester.pump();
      expect(number(tester).text, '');

      sip.calls.clear();
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      sip.notifyListeners();
      await keys(tester, '202');
      await tester.tap(find.byIcon(Icons.call).last);
      await tester.pump(const Duration(seconds: 11)); // no call came: kept for another try
      expect(number(tester).text, '202');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a registered account says nothing about it', (tester) async {
    await pump(tester, const Size(360, 640));
    expect(find.text('regFailed'), findsNothing);
  });

  testWidgets('reconnecting on a narrow phone: the avatar spins with a sync badge, the line below has the words', (tester) async {
    await pump(tester, const Size(360, 640), status: RegStatus.reconnecting);
    final me = find.byType(MeAvatar);
    expect(find.descendant(of: me, matching: find.byIcon(Icons.sync)), findsOneWidget);
    expect(find.descendant(of: me, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    expect(find.text('regReconnecting'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed account says why under the header', (tester) async {
    await pump(tester, const Size(360, 640), status: RegStatus.failed);
    expect(find.text('regFailed'), findsOneWidget);
  });
}
