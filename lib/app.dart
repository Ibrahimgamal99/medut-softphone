import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/language.dart';
import 'core/providers.dart';
import 'core/theme.dart';
import 'desktop/desktop_frame.dart';
import 'desktop/desktop_shell.dart';
import 'desktop/platform.dart';
import 'enterprise/enterprise.dart';
import 'features/shell.dart';
import 'features/sign_in.dart';

class MedutPhoneApp extends ConsumerStatefulWidget {
  const MedutPhoneApp({super.key});

  @override
  ConsumerState<MedutPhoneApp> createState() => _MedutPhoneAppState();
}

class _MedutPhoneAppState extends ConsumerState<MedutPhoneApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    setState(() {});
    ref.read(sipProvider).refreshNative();
  }

  @override
  void didChangeLocales(List<Locale>? locales) => phoneLanguageChanged(context);

  bool _isDark(String mode) =>
      mode == 'dark' ||
      (mode == 'system' && SchedulerBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final sip = ref.read(sipProvider);
    final language = context.locale.languageCode;
    final rtl = isRtlLanguage(language);
    final dark = _isDark(settings.themeMode);

    // The native call screens follow the app's theme (their words: see
    // _Translated, as the translations have not loaded yet here).
    final changed = sip.isDark() != dark || sip.isRtl() != rtl;
    sip.isDark = () => _isDark(ref.read(settingsProvider).themeMode);
    sip.isRtl = () => rtl;
    if (changed) WidgetsBinding.instance.addPostFrameCallback((_) => sip.refreshNative());

    final brand = ref.watch(enterpriseProvider).brand;
    return MaterialApp(
      title: brand.title,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(brand.apply(Tokens.light), language: language),
      darkTheme: buildTheme(brand.apply(Tokens.darkTokens), language: language),
      themeMode: switch (settings.themeMode) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      },
      locale: context.locale,
      supportedLocales: context.supportedLocales,
      localizationsDelegates: context.localizationDelegates,
      // Desktop: the call screen and the ringing card around the app.
      builder: (context, child) {
        final app = _Translated(child: child ?? const SizedBox.shrink());
        return isDesktop ? DesktopFrame(child: app) : app;
      },
      navigatorObservers: [if (isDesktop) DesktopFrame.pages],
      home: const EnterpriseUpdates(child: _Root()),
    );
  }
}

/// Under the app's Localizations, so the translations have loaded (they load
/// after MedutPhoneApp builds): the words for what is not a Flutter widget
/// (the call screens, the tray menu) are sent from here, at start and on
/// every language change, Arabic to Farsi included.
class _Translated extends ConsumerStatefulWidget {
  const _Translated({required this.child});
  final Widget child;

  @override
  ConsumerState<_Translated> createState() => _TranslatedState();
}

class _TranslatedState extends ConsumerState<_Translated> {
  Locale? _sent;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final locale = Localizations.localeOf(context);
    if (locale == _sent) return;
    _sent = locale;
    final sip = ref.read(sipProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      sip.refreshNative();
      if (isDesktop) DesktopShell.instance.refreshTray();
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// No account yet: Sign in. Saving one switches to the tabs, and deleting the
/// last one comes back here.
class _Root extends ConsumerWidget {
  const _Root();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.watch(accountsProvider);
    final settings = ref.watch(settingsProvider);
    if (store.readFailed || settings.serversUnavailable) {
      return Scaffold(body: Center(child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('storageError'.tr()),
          FilledButton(onPressed: () async {
            if (settings.serversUnavailable) await settings.loadServers();
            if (store.readFailed) await store.retryRead();
            if (!store.readFailed && !settings.serversUnavailable && context.mounted) {
              await ref.read(sipProvider).pushConfig();
              await store.sync();
            }
          }, child: Text('retry'.tr())),
        ]),
      )));
    }
    return store.accounts.isEmpty ? const SignInScreen() : const HomeShell();
  }
}
