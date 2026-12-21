import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/enterprise/enterprise.dart';
import 'package:medut_phone/enterprise/profile.dart' show EnterpriseProfile;
import 'package:medut_phone/sip/sip_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _History extends ChangeNotifier implements LocalDb {
  @override
  Future<List<CallRecord>> calls({int limit = 300, DateTime? from, DateTime? to, bool oldestFirst = false}) async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('Persian local dashboard and live BLF remain available offline with large text', (tester) async {
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a","name":"دفتر","user":"201","domain":"pbx.invalid"}]',
    });
    for (final channel in ['medut/native', 'plugins.it_nomads.com/flutter_secure_storage']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel(channel),
        (_) async => null,
      );
    }
    final store = await AccountStore.load();
    final db = _History();
    final settings = await AppSettings.load();
    final sip = SipService(store: store, settings: settings, db: db)..presenceList = ['202'];
    sip.runtimes['a'] = AccountRuntime(store.accounts.single, '')..status = RegStatus.registered;
    sip.presence['202'] = PresenceStatus.open;
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountsProvider.overrideWith((_) => store),
          dbProvider.overrideWith((_) => db),
          settingsProvider.overrideWith((_) => settings),
          sipProvider.overrideWith((_) => sip),
        ],
        child: MaterialApp(
          locale: const Locale('fa'),
          supportedLocales: const [Locale('fa')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(1.8)),
            child: child!,
          ),
          home: const EnterpriseUpdates(child: EnterpriseScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('گزارش هفتگی'));
    await tester.pumpAndSettle();
    expect(find.text('تماسی در این بازه ثبت نشده است.'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('وضعیت داخلی‌ها'));
    await tester.pumpAndSettle();
    expect(find.textContaining('202'), findsWidgets);
    expect(find.text('آزاد'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('stale CRM results cannot overwrite a changed caller or reach an unapproved line', (tester) async {
    const line = SipAccountConfig(id: 'a', name: 'Desk', user: '201', domain: 'pbx.invalid');
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a","name":"Desk","user":"201","domain":"pbx.invalid"}]',
    });
    for (final channel in ['medut/native', 'plugins.it_nomads.com/flutter_secure_storage']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel(channel),
        (_) async => null,
      );
    }
    final store = await AccountStore.load();
    final pending = <Completer<Map<String, dynamic>>>[];
    final profile = EnterpriseProfile.configure(
      endpoint: 'https://example.test',
      token: 'token',
      callers: [line],
      send: (_, _, _, _) => (pending..add(Completer<Map<String, dynamic>>())).last.future,
    );
    final service = EnterpriseService(profile);
    final caller = ValueNotifier(('b', '202'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [accountsProvider.overrideWith((_) => store), enterpriseProvider.overrideWith((_) => service)],
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: caller,
              builder: (_, value, _) => EnterpriseCallerInfo(accountId: value.$1, number: value.$2),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(pending, isEmpty);
    caller.value = ('a', '202');
    await tester.pump();
    caller.value = ('a', '203');
    await tester.pump();
    expect(pending, hasLength(2));
    pending.last.complete({
      'contact': {'name': 'Current'},
    });
    await tester.pumpAndSettle();
    pending.first.complete({
      'contact': {'name': 'Prior'},
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Current'), findsOneWidget);
    expect(find.textContaining('Prior'), findsNothing);
  });

  testWidgets('an insecure import needs confirmation and a failed queue change clears confirmation', (tester) async {
    SharedPreferences.setMockInitialValues({});
    for (final channel in ['medut/native', 'plugins.it_nomads.com/flutter_secure_storage']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel(channel),
        (_) async => null,
      );
    }
    final store = await AccountStore.load();
    final sip = SipService(store: store, settings: await AppSettings.load(), db: _History());
    var changes = 0;
    final service = EnterpriseService(
      EnterpriseProfile.configure(
        endpoint: 'https://example.test',
        token: 'token',
        send: (method, uri, _, _) async {
          if (uri.path == '/accounts') {
            return {
              'accounts': [
                {'name': 'Branch', 'uri': 'sip:201@pbx.invalid', 'transport': 'udp', 'password': 'hidden'},
              ],
            };
          }
          if (method == 'PUT') {
            changes++;
            throw TimeoutException('No confirmation');
          }
          return {'account': '201@pbx.invalid', 'state': 'ready'};
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          enterpriseProvider.overrideWith((_) => service),
          accountsProvider.overrideWith((_) => store),
          sipProvider.overrideWith((_) => sip),
        ],
        child: const MaterialApp(home: EnterpriseScreen()),
      ),
    );
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap(find.text('Import accounts'));
    await tap(find.text('Branch'));
    expect(find.textContaining('hidden'), findsNothing);
    expect(store.accounts, isEmpty);
    await tap(find.text('Accept risk and save'));
    final account = store.accounts.single;
    expect(account.aor, '201@pbx.invalid');
    await tap(find.byType(BackButton));
    await tap(find.text('Queue status'));
    await tap(find.byIcon(Icons.refresh));
    expect(sip.queueState(account.id), QueueState.joined);
    await tap(find.text('Paused'));
    expect(changes, 1);
    expect(sip.queueState(account.id), QueueState.unknown);
  });
}
