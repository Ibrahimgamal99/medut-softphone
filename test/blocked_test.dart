import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/providers.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/features/settings_screen.dart' show BlockedScreen;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
  });

  // One widget test: easy_localization loads its strings once per test file.
  testWidgets('Settings › Blocked numbers: unblocking says so, and Undo puts it back', (tester) async {
    SharedPreferences.setMockInitialValues({'blocked': '["220"]'});
    final settings = await AppSettings.load();
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [settingsProvider.overrideWith((_) => settings)],
      child: EasyLocalization(
        supportedLocales: const [Locale('en')],
        path: 'assets/translations',
        startLocale: const Locale('en'),
        saveLocale: false,
        child: Builder(
          builder: (context) => MaterialApp(
            locale: context.locale,
            supportedLocales: context.supportedLocales,
            localizationsDelegates: context.localizationDelegates,
            theme: ThemeData(useMaterial3: true, extensions: const [Tokens.light]),
            home: const BlockedScreen(),
          ),
        ),
      ),
    ));
    // The translations load from the asset bundle outside the fake clock.
    for (var i = 0; i < 50 && find.text('220').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('220'), findsOneWidget);

    await tester.tap(find.byTooltip('Unblock'));
    await tester.pumpAndSettle();
    expect(settings.blocked, isEmpty);
    expect(find.text('220'), findsNothing);
    expect(find.textContaining('is unblocked'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(settings.blocked, {'220'});
    expect(find.text('220'), findsOneWidget);

    // With a screen reader on, the message waits to be dismissed.
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(accessibleNavigation: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Unblock'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.textContaining('is unblocked'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
    await tester.pumpAndSettle();

    // Otherwise it goes by itself after a few seconds.
    await tester.tap(find.byTooltip('Unblock'));
    await tester.pumpAndSettle();
    expect(find.textContaining('is unblocked'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    expect(find.textContaining('is unblocked'), findsNothing);
  });
}
