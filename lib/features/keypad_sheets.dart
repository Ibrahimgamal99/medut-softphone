import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ui/panels.dart';
import '../core/providers.dart';
import '../core/theme.dart';
import '../sip/sip_service.dart';
import '../ui/widgets.dart';
import 'accounts.dart';

/// The keypad's account picker: the account a call goes out from.

/// Pops with the id of the account to call from.
Future<String?> showAccountSheet(BuildContext context, {String? selectedId}) => showPickerPanel<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (_) => _AccountSheet(selectedId: selectedId),
    );

class _AccountSheet extends ConsumerWidget {
  const _AccountSheet({required this.selectedId});
  final String? selectedId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    final accounts = ref.watch(accountsProvider).accounts.where((a) => a.enabled).toList();
    final nav = Navigator.of(context);

    return _SheetBody(children: [
      Text('callFrom'.tr(), style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800, letterSpacing: -0.3)),
      const SizedBox(height: 8),
      for (final a in accounts)
        Builder(builder: (context) {
          final rt = sip.runtimes[a.id];
          final status = rt?.status ?? RegStatus.registering;
          final selected = a.id == selectedId;
          return InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => nav.pop(a.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(children: [
                Dot(regColor(t, status), size: 10),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${a.label} · ${a.user}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    Text(regText(rt), style: mono(context, size: 11.5, color: regColor(t, status))),
                  ]),
                ),
                if (status == RegStatus.failed)
                  TextButton.icon(
                    onPressed: () => sip.retryNow(a.id),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: Text('retryNow'.tr()),
                  )
                else if (selected)
                  Icon(Icons.check_circle, color: t.accentText),
              ]),
            ),
          );
        }),
      const SizedBox(height: 12),
      _SheetTile(
        icon: Icons.dns_outlined,
        title: 'manageAccounts'.tr(),
        onTap: () {
          nav.pop();
          nav.push(MaterialPageRoute(builder: (_) => const AccountsScreen()));
        },
      ),
    ]);
  }
}

class _SheetBody extends StatelessWidget {
  const _SheetBody({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Center(
          child: Container(
            width: 38,
            height: 5,
            decoration: BoxDecoration(color: context.t.border, borderRadius: BorderRadius.circular(3)),
          ),
        ),
        const SizedBox(height: 16),
        ...children,
      ]),
    );
  }
}

class _SheetTile extends StatelessWidget {
  const _SheetTile({required this.icon, required this.title, required this.onTap});
  final IconData icon;
  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Material(
      color: t.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: t.border)),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: onTap,
        leading: Icon(icon, color: t.text2),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        trailing: Icon(Icons.chevron_right, color: t.text2),
      ),
    );
  }
}
