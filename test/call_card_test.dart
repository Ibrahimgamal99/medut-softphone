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
import 'package:medut_phone/features/call_card.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeDb extends ChangeNotifier implements LocalDb {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('the card stays inside its area', () {
    const area = Size(400, 800), card = Size(340, 64);

    test('the corners of the free space', () {
      expect(cardOffset(area, card, Offset.zero), const Offset(12, 12));
      expect(cardOffset(area, card, const Offset(1, 1)), const Offset(400 - 340 - 12, 800 - 64 - 12));
    });

    test('a saved place outside 0..1 is pulled back in', () {
      expect(cardOffset(area, card, const Offset(-3, 7)), cardOffset(area, card, const Offset(0, 1)));
    });

    test('dropping and placing again lands in the same spot', () {
      const drop = Offset(30, 400);
      final back = cardOffset(area, card, cardFraction(area, card, drop));
      expect(back.dx, closeTo(drop.dx, 0.01));
      expect(back.dy, closeTo(drop.dy, 0.01));
    });

    test('a smaller window keeps the card on screen', () {
      final f = cardFraction(area, card, const Offset(48, 700));
      final small = cardOffset(const Size(360, 500), card, f);
      expect(small.dy + card.height, lessThanOrEqualTo(500));
      expect(small.dx, greaterThanOrEqualTo(0));
    });
  });

  testWidgets('a call shows the card: mute and hang up reach the engine', (tester) async {
    final sent = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('medut/native'), (c) async {
      sent.add(c);
      return null;
    });
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a1","name":"Office PBX","user":"201","domain":"pbx.example.com","isDefault":true}]',
    });
    final store = await AccountStore.load();
    final settings = await AppSettings.load();
    final db = _FakeDb();
    final sip = SipService(store: store, settings: settings, db: db);
    final rt = AccountRuntime(store.accounts.first, '')..status = RegStatus.registered;
    sip.runtimes['a1'] = rt;
    sip.calls.add(ActiveCall(
        id: 'c1', runtime: rt, number: '+201001234567', name: 'Sara Ahmed', phase: Phase.active, answeredAt: DateTime.now()));
    tester.view.physicalSize = const Size(360, 640);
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
        home: const Scaffold(body: FloatingCallLayer(child: SizedBox.expand())),
      ),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Sara Ahmed'), findsOneWidget);
    await tester.tap(find.byTooltip('mute'));
    await tester.tap(find.byTooltip('trayHangUp'));
    final actions = [for (final c in sent) if (c.method == 'callAction') (c.arguments as Map)['name']];
    expect(actions, ['toggleMute', 'hangup']);

    // Dragged to the bottom and let go: the place is kept.
    await tester.drag(find.text('Sara Ahmed'), const Offset(-200, 900));
    await tester.pump();
    expect(settings.callCardAt.dy, 1);
    expect(settings.callCardAt.dx, 0);
    await tester.pumpWidget(const SizedBox()); // stop the clock
  });
}
