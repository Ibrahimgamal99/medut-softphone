part of 'enterprise.dart';

final _history = FutureProvider.autoDispose.family<WeeklyReport, int>((ref, weeksBack) {
  final now = DateTime.now();
  final day = DateTime(now.year, now.month, now.day - 7 * weeksBack);
  return WeeklyReport.load(ref.watch(dbProvider), day);
});

class _WeeklyScreen extends ConsumerStatefulWidget {
  const _WeeklyScreen();

  @override
  ConsumerState<_WeeklyScreen> createState() => _WeeklyState();
}

class _WeeklyState extends ConsumerState<_WeeklyScreen> {
  int weeks = 0;

  @override
  Widget build(BuildContext context) {
    final report = ref.watch(_history(weeks));
    final accounts = ref.watch(accountsProvider);
    final locale = Localizations.localeOf(context).languageCode;
    return Scaffold(
      appBar: AppBar(title: Text(context.weeklyTitle)),
      body: SafeArea(
        child: report.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Center(
            child: TextButton(
              onPressed: () => ref.invalidate(_history(weeks)),
              child: Text(context.words('Retry', 'تلاش دوباره')),
            ),
          ),
          data: (value) {
            final last = value.end.subtract(const Duration(milliseconds: 1));
            final rows = value.lines.entries.where((row) => row.value.current.calls > 0);
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back),
                      tooltip: context.words('Earlier week', 'هفتهٔ قبل'),
                      onPressed: () => setState(() => weeks++),
                    ),
                    Expanded(
                      child: Text(
                        '${localDate(value.start, locale)} – ${localDate(last, locale)}',
                        textAlign: TextAlign.center,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.arrow_forward),
                      tooltip: context.words('Later week', 'هفتهٔ بعد'),
                      onPressed: weeks > 0 ? () => setState(() => weeks--) : null,
                    ),
                  ],
                ),
                if (rows.isEmpty)
                  ListTile(title: Text(context.words('No calls in this period.', 'تماسی در این بازه ثبت نشده است.'))),
                for (final row in rows) _LineCard(row.value, accounts.byId(row.key), row.key),
                if (rows.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      context.words(
                        'Quality includes measured conversations only. Packet loss compares call averages with the preceding seven days.',
                        'کیفیت فقط برای مکالمه‌های دارای اندازه‌گیری معتبر محاسبه می‌شود. میانگین افت بسته با هفت روز پیش مقایسه شده است.',
                      ),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _LineCard extends StatelessWidget {
  const _LineCard(this.line, this.account, this.id);
  final LineReport line;
  final SipAccountConfig? account;
  final String id;

  @override
  Widget build(BuildContext context) {
    final week = line.current;
    final poor = week.poorPercent, loss = week.meanLoss, delta = line.lossChange;
    final time = Duration(seconds: week.talkSeconds);
    String pad(int n) => n.toString().padLeft(2, '0');
    final elapsed = '${time.inHours}:${pad(time.inMinutes % 60)}:${pad(time.inSeconds % 60)}';
    final name = account?.name ?? line.name;
    final title = name.isEmpty ? context.words('Unknown line', 'خط ناشناس') : name;
    Widget metric(String caption, Object number) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Wrap(
        spacing: 10,
        children: [
          Text(caption),
          Text(ltrIsolate('$number'), style: const TextStyle(fontWeight: FontWeight.w600)),
        ],
      ),
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            Text(ltrIsolate(account?.aor ?? id)),
            const Divider(),
            metric(context.words('Calls', 'تماس‌ها'), week.calls),
            metric(context.words('Answered', 'پاسخ‌داده‌شده'), week.answered),
            metric(context.words('Missed', 'بی‌پاسخ'), week.missed),
            metric(context.words('Talk time', 'زمان مکالمه'), elapsed),
            metric(context.words('Measured', 'دارای سنجش کیفیت'), week.measured),
            metric(
              context.words('Poor quality', 'کیفیت ضعیف'),
              poor == null ? '—' : '${week.poor}/${week.measured} · ${poor.toStringAsFixed(1)}%',
            ),
            if (poor != null)
              LinearProgressIndicator(
                value: poor / 100,
                color: Theme.of(context).colorScheme.error,
                semanticsLabel: context.words('Poor quality', 'کیفیت ضعیف'),
              ),
            metric(
              context.words('Mean packet loss', 'میانگین افت بسته'),
              loss == null ? '—' : '${loss.toStringAsFixed(2)}%',
            ),
            metric(
              context.words('Change in percentage points', 'تغییر به واحد درصد'),
              delta == null ? '—' : '${delta > 0 ? '+' : ''}${delta.toStringAsFixed(2)}',
            ),
          ],
        ),
      ),
    );
  }
}

class _PresenceScreen extends ConsumerStatefulWidget {
  const _PresenceScreen();

  @override
  ConsumerState<_PresenceScreen> createState() => _PresenceState();
}

class _PresenceState extends ConsumerState<_PresenceScreen> {
  String query = '';

  @override
  Widget build(BuildContext context) {
    final sip = ref.watch(sipProvider);
    final line = ref.watch(accountsProvider).defaultAccount;
    final live = line != null && sip.runtimes[line.id]?.status == RegStatus.registered;
    final lines = sip.presenceList.where((n) => matchesQuery(query, [n, sip.nameFor(n)]));
    return Scaffold(
      appBar: AppBar(title: Text(context.presenceTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              line == null
                  ? context.words('No active line', 'خط فعالی وجود ندارد')
                  : '${line.name} · ${ltrIsolate(line.aor)}',
            ),
            const SizedBox(height: 12),
            TextField(
              onChanged: (v) => setState(() => query = v.trim()),
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: context.words('Search', 'جست‌وجو'),
              ),
            ),
            const SizedBox(height: 12),
            if (lines.isEmpty)
              Text(
                context.words(
                  'Add an extension in Contacts or the company directory.',
                  'یک داخلی از مخاطبان یا دفترچهٔ سازمانی اضافه کنید.',
                ),
              ),
            LayoutBuilder(
              builder: (context, constraints) {
                final size = MediaQuery.textScalerOf(context).scale(15);
                final count = (constraints.maxWidth / (size * 10)).floor().clamp(1, 8);
                return Wrap(
                  children: [
                    for (final number in lines)
                      SizedBox(
                        width: constraints.maxWidth / count,
                        child: _PresenceTile(
                          number,
                          sip.nameFor(number),
                          live ? sip.presence[number] ?? PresenceStatus.unknown : PresenceStatus.unknown,
                          live ? () => _dial(context, ref, number, sip.nameFor(number), line: line) : null,
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _PresenceTile extends StatelessWidget {
  const _PresenceTile(this.number, this.name, this.state, this.onTap);
  final String number, name;
  final PresenceStatus state;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (label, icon, color) = switch (state) {
      PresenceStatus.open => (context.words('Free', 'آزاد'), Icons.check_circle, colors.secondary),
      PresenceStatus.busy => (context.words('Busy', 'مشغول'), Icons.phone_in_talk, colors.error),
      PresenceStatus.closed => (context.words('Offline', 'آفلاین'), Icons.remove_circle, colors.onSurfaceVariant),
      PresenceStatus.unknown => (context.words('Unknown', 'نامشخص'), Icons.help_outline, colors.onSurfaceVariant),
    };
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              Icon(icon, color: color),
              if (name.isNotEmpty) Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
              Text(number, style: Theme.of(context).textTheme.titleMedium),
              Text(label),
            ],
          ),
        ),
      ),
    );
  }
}

/// Choosing the line is also confirmation of the full target. Recheck it
/// after the dialog, in case the SIP registration changed while it was open.
Future<void> _dial(BuildContext context, WidgetRef ref, String number, String name, {SipAccountConfig? line}) async {
  final sip = ref.read(sipProvider);
  final store = ref.read(accountsProvider);
  bool ready(SipAccountConfig cfg) => cfg.enabled && sip.runtimes[cfg.id]?.status == RegStatus.registered;
  final choices = store.accounts.where((a) => ready(a) && (line == null || a.id == line.id)).toList();
  final offline = context.words('No registered line', 'خط ثبت‌شده‌ای در دسترس نیست');
  if (choices.isEmpty) {
    context.notice(offline);
    return;
  }
  final choice = await showDialog<SipAccountConfig>(
    context: context,
    builder: (dialog) => SimpleDialog(
      title: Text('${context.words('Call', 'تماس با')} ${ltrIsolate(number)}'),
      children: [
        for (final cfg in choices)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog, cfg),
            child: Text('${cfg.name} · ${ltrIsolate(cfg.aor)}'),
          ),
      ],
    ),
  );
  if (choice == null || !context.mounted) return;
  final selected = store.byId(choice.id);
  if (selected == null || selected.aor != choice.aor || !ready(selected)) {
    context.notice(offline);
    return;
  }
  sip.dial(number, name: name, accountId: selected.id);
}
