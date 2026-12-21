import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounts.dart';
import '../core/bidi.dart';
import '../core/local_date.dart';
import '../core/people.dart';
import '../core/providers.dart';
import '../core/settings.dart';
import '../sip/native_bridge.dart';
import '../sip/sip_service.dart';
import 'api.dart';
import 'profile.dart';
import 'report.dart';

export 'profile.dart' show enterpriseProvider, EnterpriseService;

part 'local_views.dart';
part 'remote_views.dart';
part 'setup.dart';

extension _Words on BuildContext {
  String words(String en, String fa) => Localizations.localeOf(this).languageCode == 'fa' ? fa : en;
  String get unavailable => words(
    'Could not reach the service. Check the address and token.',
    'اتصال به سرویس برقرار نشد. نشانی و توکن را بررسی کنید.',
  );
  String get weeklyTitle => words('Weekly report', 'گزارش هفتگی');
  String get presenceTitle => words('Live extensions', 'وضعیت داخلی‌ها');
  String get directoryTitle => words('Company directory', 'دفترچهٔ سازمانی');
  String get provisionTitle => words('Import accounts', 'دریافت حساب‌ها');
  String get agentTitle => words('Queue status', 'وضعیت صف');
  String get setupTitle => words('Connection and branding', 'اتصال و هویت سازمان');
  void notice(String message) => ScaffoldMessenger.of(this).showSnackBar(SnackBar(content: Text(message)));
}

class EnterpriseScreen extends ConsumerWidget {
  const EnterpriseScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(enterpriseProvider);
    final profile = service.profile;
    final api = profile.api;
    Widget link(IconData icon, String title, Widget screen, {String? detail}) => ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: detail == null ? null : Text(detail),
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen)),
    );
    return Scaffold(
      appBar: AppBar(title: Text(context.words('Organization', 'سازمان'))),
      body: SafeArea(
        child: ListView(
          children: [
            link(Icons.insert_chart_outlined, context.weeklyTitle, const _WeeklyScreen()),
            link(Icons.grid_view, context.presenceTitle, const _PresenceScreen()),
            const Divider(),
            if (service.loading) const LinearProgressIndicator(),
            if (service.storageError)
              ListTile(
                title: Text(context.words('Could not access secure storage.', 'دسترسی به حافظهٔ امن ممکن نشد.')),
              ),
            if (!service.loading)
              link(
                Icons.tune,
                context.setupTitle,
                _Setup(profile),
                detail:
                    api?.root.host ??
                    context.words(
                      'Connect to use CRM, directory, accounts, queues and updates.',
                      'برای دسترسی به CRM، دفترچه، حساب‌ها، صف و به‌روزرسانی، سرویس را تنظیم کنید.',
                    ),
              ),
            if (api != null) ...[
              link(Icons.contact_page_outlined, context.directoryTitle, _DirectoryScreen(api)),
              link(Icons.headset_mic_outlined, context.agentTitle, _AgentsScreen(api)),
              link(Icons.person_add_alt, context.provisionTitle, _ProvisionScreen(api)),
              ListTile(
                leading: const Icon(Icons.system_update_alt),
                title: Text(context.words('Check for updates', 'بررسی به‌روزرسانی')),
                onTap: () => _checkUpdate(context, ref, api, manual: true),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// The key includes the connection, the complete line AOR, and the remote
// caller. Two call surfaces can share one lookup, without a persistent cache.
final _customer = FutureProvider.autoDispose.family<DirectoryContact?, (EnterpriseApi, String, String)>(
  (_, key) => key.$1.caller(key.$2, key.$3),
  retry: (_, _) => null,
);

class EnterpriseCallerInfo extends ConsumerWidget {
  const EnterpriseCallerInfo({super.key, required this.number, required this.accountId});
  final String number, accountId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(enterpriseProvider).profile;
    if (profile.api == null || number.trim().isEmpty) return const SizedBox.shrink();
    final account = ref.watch(accountsProvider).byId(accountId);
    if (account == null || !profile.canLookup(account)) return const SizedBox.shrink();
    final result = ref.watch(_customer((profile.api!, account.aor, number)));
    final info = result.asData?.value;
    if (info == null) return const SizedBox.shrink();
    return Tooltip(
      message: info.label,
      child: Text(
        'CRM · ${info.label}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

/// A check can advertise an update. Only an explicit tap opens a fixed HTTPS
/// page in the system browser. The app never downloads or executes a binary.
class EnterpriseUpdates extends ConsumerStatefulWidget {
  const EnterpriseUpdates({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<EnterpriseUpdates> createState() => _EnterpriseUpdatesState();
}

class _EnterpriseUpdatesState extends ConsumerState<EnterpriseUpdates> with WidgetsBindingObserver {
  EnterpriseApi? _checked;
  DateTime? _last;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _schedule();
  }

  void _schedule() {
    if (!mounted) return;
    final profile = ref.read(enterpriseProvider).profile;
    final api = profile.api;
    if (!profile.autoUpdate ||
        api == null ||
        (_checked == api && _last != null && DateTime.now().difference(_last!).inHours < 24)) {
      return;
    }
    _checked = api;
    _last = DateTime.now();
    _timer?.cancel();
    _timer = Timer(const Duration(days: 1), _schedule);
    unawaited(_checkUpdate(context, ref, api));
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(enterpriseProvider).profile;
    if (profile.autoUpdate && profile.api != _checked) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _schedule());
    }
    if (!Platform.isAndroid && !Platform.isIOS) return widget.child;
    final calls = ref.watch(sipProvider).calls;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        for (final call in calls)
          if (call.incoming && call.number.isNotEmpty)
            _NativeCaller(key: ValueKey((call.runtime.cfg.id, call.id, call.number)), call: call),
      ],
    );
  }
}

/// CRM results stay in the live call UI. Never change contacts, the
/// original peer, history, Telecom, CallKit or the notification title.
class _NativeCaller extends ConsumerStatefulWidget {
  const _NativeCaller({super.key, required this.call});
  final ActiveCall call;
  @override
  ConsumerState<_NativeCaller> createState() => _NativeCallerState();
}

class _NativeCallerState extends ConsumerState<_NativeCaller> {
  String _sent = '';

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final profile = ref.watch(enterpriseProvider).profile;
    final account = call.runtime.cfg;
    final value = profile.canLookup(account)
        ? ref.watch(_customer((profile.api!, account.aor, call.number))).asData?.value?.label ?? ''
        : '';
    if (value != _sent) {
      _sent = value;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sent == value) {
          unawaited(NativeBridge.instance.callerLabel(call.id, account.id, call.number, value));
        }
      });
    }
    return const SizedBox.shrink();
  }
}

Future<void> _checkUpdate(BuildContext context, WidgetRef ref, EnterpriseApi api, {bool manual = false}) async {
  try {
    final info = await PackageInfo.fromPlatform();
    final build = info.buildNumber;
    final installed = build.isEmpty || info.version.contains('+') ? info.version : '${info.version}+$build';
    final release = await api.update(Platform.operatingSystem, installed);
    if (!context.mounted || ref.read(enterpriseProvider).profile.api != api) return;
    if (release == null) {
      if (manual) context.notice(context.words('Already up to date.', 'نسخهٔ فعلی به‌روز است.'));
      return;
    }
    final page = release.page;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 12),
        content: Text('${context.words('Update available', 'نسخهٔ تازه')} ${release.version} · ${page.authority}'),
        action: SnackBarAction(
          label: context.words('Open', 'باز کردن'),
          onPressed: () async {
            if (!context.mounted || ref.read(enterpriseProvider).profile.api != api) return;
            try {
              if (await launchUrl(page, mode: LaunchMode.externalApplication)) return;
            } catch (_) {}
            if (context.mounted) {
              context.notice(context.words('Could not open the update page.', 'صفحهٔ به‌روزرسانی باز نشد.'));
            }
          },
        ),
      ),
    );
  } catch (_) {
    if (manual && context.mounted) context.notice(context.unavailable);
  }
}
