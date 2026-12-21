import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/features/chat.dart';
import 'package:medut_phone/features/persian_range_picker.dart';
import 'package:medut_phone/features/shell.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Db extends ChangeNotifier implements LocalDb {
  final marked = <(String, String, int?)>[];

  @override
  Future<List<ChatMessage>> thread(String accountId, String peer) async => [
    ChatMessage(
      id: 8,
      accountId: accountId,
      peer: peer,
      body: 'on $accountId',
      outgoing: false,
      at: DateTime(2026),
      read: marked.any((m) => m.$1 == accountId),
    ),
  ];

  @override
  Future<void> markRead(String accountId, String peer, {int? throughId}) async {
    marked.add((accountId, peer, throughId));
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sip extends SipService {
  _Sip({required super.store, required super.settings, required super.db}) {
    for (final a in store.accounts) {
      runtimes[a.id] = AccountRuntime(a, '')..status = RegStatus.registered;
    }
  }

  final sent = <(String?, String, String)>[];
  Completer<bool> request = Completer<bool>();

  void disconnect(String id) {
    runtimes[id]!.status = RegStatus.failed;
    notifyListeners();
  }

  @override
  Future<bool> sendMessage(String peer, String body, {String? accountId}) {
    sent.add((accountId, peer, body));
    return request.future;
  }
}

void main() {
  test('SIP links bypass the numeric keypad, including fallback from a pending call', () {
    for (final target in ['sara@pbx.example.com', '201@pbx2.example.com', 'alice@[2001:db8::2]:5061']) {
      expect(requiresSipConfirmation(target), isTrue);
    }
    expect(requiresSipConfirmation('۲۰۱'), isFalse);
    expect(requiresSipConfirmation('+20 (100) 201-201'), isFalse);
  });

  testWidgets('Persian chat replies on A despite default B, keeps failed drafts and requires an explicit line change', (tester) async {
    for (final name in ['plugins.it_nomads.com/flutter_secure_storage', 'medut/native']) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    SharedPreferences.setMockInitialValues({
      'accounts':
          '[{"id":"A","name":"Office","user":"150","domain":"one.example"},'
          '{"id":"B","name":"Branch","user":"160","domain":"two.example","isDefault":true}]',
    });
    await EasyLocalization.ensureInitialized();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final db = _Db();
    final store = await AccountStore.load();
    final sip = _Sip(store: store, settings: await AppSettings.load(), db: db);
    expect(store.defaultAccount?.id, 'B');
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dbProvider.overrideWith((_) => db),
          sipProvider.overrideWith((_) => sip),
          accountsProvider.overrideWith((_) => store),
        ],
        child: EasyLocalization(
          supportedLocales: const [Locale('fa')],
          startLocale: const Locale('fa'),
          saveLocale: false,
          path: 'assets/translations',
          child: Builder(
            builder: (context) => MaterialApp(
              supportedLocales: context.supportedLocales,
              locale: context.locale,
              localizationsDelegates: context.localizationDelegates,
              theme: ThemeData(useMaterial3: true, extensions: const [Tokens.light]),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.4)),
                child: child!,
              ),
              home: const ChatScreen(peer: '201@pbx2.example', title: 'سارا', accountId: 'A'),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 50 && find.byType(ChatScreen).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('on A'), findsOneWidget);
    expect(find.text('on B'), findsNothing);
    expect(db.marked, [('A', '201@pbx2.example', 8)]);
    await tester.enterText(find.byType(TextField), 'سلام');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(sip.sent, [('A', '201@pbx2.example', 'سلام')]);
    expect(find.text('سلام'), findsOneWidget);
    sip.request.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('سلام'), findsOneWidget);

    sip.disconnect('A');
    await tester.pumpAndSettle();
    final button = find.ancestor(of: find.byIcon(Icons.send), matching: find.byType(IconButton));
    expect(tester.widget<IconButton>(button).onPressed, isNull);
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Branch').last);
    await tester.pumpAndSettle();
    expect(find.text('on A'), findsNothing);
    expect(find.text('on B'), findsOneWidget);
    sip.request = Completer<bool>();
    await tester.tap(find.byIcon(Icons.send));
    sip.request.complete(true);
    await tester.pumpAndSettle();
    expect(sip.sent.last, ('B', '201@pbx2.example', 'سلام'));
    expect(find.text('سلام'), findsNothing);

    final context = tester.element(find.byType(ChatScreen));
    const target = '201@pbx2.example.com';
    final confirmation = showDialog<String>(
      context: context,
      builder: (_) => const SipCallDialog(target: target),
    );
    await tester.pumpAndSettle();
    expect(find.text(target), findsOneWidget);
    await tester.tap(find.byIcon(Icons.call).last);
    await tester.pumpAndSettle();
    expect(await confirmation, 'B');

    final range = pickHistoryRange(
      context: tester.element(find.byType(ChatScreen)),
      firstDate: DateTime(2025, 3, 20),
      lastDate: DateTime(2025, 4, 20),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('10'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('done'.tr()));
    await tester.pumpAndSettle();
    final days = await range;
    expect(days?.start, DateTime(2025, 3, 21));
    expect(days?.end, DateTime(2025, 3, 30));
    expect(tester.takeException(), isNull);
  });
}
