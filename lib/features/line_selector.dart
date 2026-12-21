import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../core/accounts.dart';
import '../core/bidi.dart';
import '../sip/sip_service.dart';

String lineDescription(SipAccountConfig account) => [if (account.name.isNotEmpty) account.name, ltrIsolate(account.aor)].join(' · ');

/// For a new destination only. A reply must always take the line stored
/// on the original message or call, even when that line is no longer live.
String? suggestedLine(SipService sip, String target) {
  for (final rule in sip.settings.dialRules) {
    if (target.isNotEmpty && rule.matches(target) && sip.store.byId(rule.accountId)?.enabled == true) {
      return rule.accountId;
    }
  }
  return sip.store.defaultAccount?.id;
}

bool lineReady(SipService sip, String? accountId) =>
    accountId != null &&
    accountId.isNotEmpty &&
    sip.store.byId(accountId)?.enabled == true &&
    sip.runtimes[accountId]?.status == RegStatus.registered;

class LineSelector extends StatelessWidget {
  const LineSelector({super.key, required this.sip, required this.accountId, required this.onChanged});

  final SipService sip;
  final String? accountId;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final accounts = sip.store.accounts;
    final available = accounts.any((a) => lineReady(sip, a.id));
    final selected = accounts.where((a) => a.id == accountId).firstOrNull;
    final prompt = accounts.isEmpty ? 'noAccount' : (available ? 'useAnotherAccount' : 'notRegistered');
    return Row(
      children: [
        Icon(Icons.sim_card_outlined, size: 18, color: Theme.of(context).colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              isExpanded: true,
              itemHeight: null,
              value: selected?.id,
              hint: Text(prompt.tr(), maxLines: 2, overflow: TextOverflow.ellipsis),
              items: [
                for (final a in accounts)
                  DropdownMenuItem(
                    value: a.id,
                    enabled: lineReady(sip, a.id),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        [lineDescription(a), if (!lineReady(sip, a.id)) 'notRegistered'.tr()].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
              ],
              onChanged: !available || onChanged == null
                  ? null
                  : (value) {
                      if (value != null && lineReady(sip, value)) onChanged!(value);
                    },
            ),
          ),
        ),
      ],
    );
  }
}
