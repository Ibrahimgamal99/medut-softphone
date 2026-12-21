part of 'enterprise.dart';

final _directory = FutureProvider.autoDispose.family<List<DirectoryContact>, EnterpriseApi>(
  (_, api) => api.directory(),
  retry: (_, _) => null,
);

final _provisioning = FutureProvider.autoDispose.family<List<SipAccountConfig>, EnterpriseApi>(
  (_, api) => api.accounts(),
  retry: (_, _) => null,
);

/// Remote lists are kept only while the user is viewing the page.
class _RemoteList<T> extends StatelessWidget {
  const _RemoteList(this.title, this.result, this.reload, this.content);
  final String title;
  final AsyncValue<List<T>> result;
  final VoidCallback reload;
  final Widget Function(List<T> rows) content;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(title),
      actions: [
        IconButton(
          icon: const Icon(Icons.refresh),
          tooltip: context.words('Refresh', 'تازه‌سازی'),
          onPressed: result.isLoading ? null : reload,
        ),
      ],
    ),
    body: SafeArea(
      child: result.when(
        skipLoadingOnRefresh: false,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, _) => ListTile(title: Text(context.unavailable)),
        data: (rows) =>
            rows.isEmpty ? ListTile(title: Text(context.words('No entries', 'موردی یافت نشد'))) : content(rows),
      ),
    ),
  );
}

class _DirectoryScreen extends ConsumerStatefulWidget {
  const _DirectoryScreen(this.api);
  final EnterpriseApi api;

  @override
  ConsumerState<_DirectoryScreen> createState() => _DirectoryState();
}

class _DirectoryState extends ConsumerState<_DirectoryScreen> {
  String query = '';

  @override
  Widget build(BuildContext context) {
    final provider = _directory(widget.api);
    final settings = ref.watch(settingsProvider);
    final watched = {for (final row in settings.watched) row.ext};
    final line = ref.watch(accountsProvider).defaultAccount;
    return _RemoteList<DirectoryContact>(context.directoryTitle, ref.watch(provider), () => ref.invalidate(provider), (
      rows,
    ) {
      final filtered = rows.where((c) => matchesQuery(query, [c.name, c.company, c.number])).toList();
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              decoration: InputDecoration(
                hintText: context.words('Search', 'جست‌وجو'),
                prefixIcon: const Icon(Icons.search),
              ),
              onChanged: (text) => setState(() => query = text.trim()),
            ),
          ),
          if (filtered.isEmpty) Text(context.words('No matches', 'نتیجه‌ای یافت نشد')),
          Expanded(
            child: ListView.builder(
              itemCount: filtered.length,
              itemBuilder: (context, index) {
                final contact = filtered[index];
                final number = contact.number;
                final pinned = watched.contains(number);
                return ListTile(
                  title: Text(contact.label),
                  subtitle: Text(ltrIsolate(number)),
                  onTap: () => _dial(context, ref, number, contact.name),
                  trailing: line == null || !isExtension(number)
                      ? null
                      : IconButton(
                          tooltip: pinned
                              ? context.words('Already monitored', 'در حال پایش')
                              : '${context.words('Monitor on', 'پایش روی')} ${line.name} · ${line.aor}',
                          icon: Icon(pinned ? Icons.visibility : Icons.visibility_outlined),
                          onPressed: pinned
                              ? null
                              : () {
                                  settings.hiddenExts = settings.hiddenExts..remove(number);
                                  settings.watched = [...settings.watched, Watched(name: contact.name, ext: number)];
                                  context.notice(
                                    '${context.words('Monitoring on', 'پایش روی')} ${line.name} · ${line.aor}',
                                  );
                                },
                        ),
                );
              },
            ),
          ),
        ],
      );
    });
  }
}

class _ProvisionScreen extends ConsumerStatefulWidget {
  const _ProvisionScreen(this.api);
  final EnterpriseApi api;

  @override
  ConsumerState<_ProvisionScreen> createState() => _ProvisionState();
}

class _ProvisionState extends ConsumerState<_ProvisionScreen> {
  bool busy = false;

  Future<void> _import(SipAccountConfig cfg) async {
    final store = ref.read(accountsProvider);
    final existing = store.accounts.where((a) => a.aor == cfg.aor).toList();
    if (existing.length > 1) {
      context.notice(
        context.words(
          'Multiple lines have this address. Edit one in Accounts.',
          'چند خط با این نشانی وجود دارد. از قسمت حساب‌ها خط مورد نظر را ویرایش کنید.',
        ),
      );
      return;
    }
    final prior = existing.firstOrNull;
    final insecure = !cfg.verifyTls || !const ['tls', 'wss'].contains(cfg.transport);
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(
          prior == null
              ? context.words('Add line?', 'خط اضافه شود؟')
              : context.words('Replace connection and credentials?', 'اتصال و مشخصات ورود جایگزین شوند؟'),
        ),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(cfg.name),
            Text(ltrIsolate(cfg.aor)),
            Text('${cfg.transport.toUpperCase()} · ${cfg.mediaEnc.toUpperCase()}'),
            if (cfg.serverUrl.isNotEmpty) Text(ltrIsolate(Uri.parse(cfg.serverUrl).authority)),
            if (cfg.outboundProxy.isNotEmpty) Text(ltrIsolate(cfg.outboundProxy)),
            if (insecure)
              Text(
                context.words(
                  'Warning: unencrypted signaling or certificate checks disabled.',
                  'هشدار، سیگنالینگ بدون رمزگذاری است یا بررسی گواهی غیرفعال شده است.',
                ),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(
              insecure ? context.words('Accept risk and save', 'پذیرش خطر و ذخیره') : context.words('Save', 'ذخیره'),
            ),
          ),
        ],
      ),
    );
    if (!mounted || approved != true || busy) return;
    if (prior == null ? store.accounts.any((a) => a.aor == cfg.aor || a.id == cfg.id) : store.byId(prior.id) != prior) {
      context.notice(
        context.words('Account changed. Refresh and retry.', 'حساب تغییر کرد. تازه‌سازی و دوباره تلاش کنید.'),
      );
      return;
    }
    // Keep the local ID, call history, default, enabled and routing choices.
    final next =
        prior?.copyWith(
          name: cfg.name,
          password: cfg.password,
          transport: cfg.transport,
          authUser: cfg.authUser,
          displayName: cfg.displayName,
          serverUrl: cfg.serverUrl,
          verifyTls: cfg.verifyTls,
          outboundProxy: cfg.outboundProxy,
          mediaEnc: cfg.mediaEnc,
          ice: cfg.ice,
          stun: cfg.stun,
          turn: cfg.turn,
          turnUser: cfg.turnUser,
          turnPass: cfg.turnPass,
        ) ??
        cfg;
    setState(() => busy = true);
    final saved = await store.save(next);
    if (!mounted) return;
    setState(() => busy = false);
    context.notice(
      saved
          ? context.words('Account saved', 'حساب ذخیره شد')
          : context.words('Could not save the account', 'حساب ذخیره نشد'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = _provisioning(widget.api);
    final saved = ref.watch(accountsProvider).accounts.map((a) => a.aor).toSet();
    return _RemoteList<SipAccountConfig>(
      context.provisionTitle,
      ref.watch(provider),
      () => ref.invalidate(provider),
      (rows) => ListView.builder(
        itemCount: rows.length,
        itemBuilder: (_, index) {
          final cfg = rows[index];
          return ListTile(
            title: Text(cfg.name),
            subtitle: Text('${ltrIsolate(cfg.aor)} · ${cfg.transport.toUpperCase()}'),
            trailing: Icon(saved.contains(cfg.aor) ? Icons.sync : Icons.add),
            onTap: busy ? null : () => _import(cfg),
          );
        },
      ),
    );
  }
}

class _AgentsScreen extends ConsumerWidget {
  const _AgentsScreen(this.api);
  final EnterpriseApi api;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accounts = ref.watch(accountsProvider).accounts.where((cfg) => cfg.enabled);
    return Scaffold(
      appBar: AppBar(title: Text(context.agentTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            ListTile(
              title: Text(
                context.words(
                  'Refresh a line to ask the PBX. Only its SIP address is sent.',
                  'برای دریافت وضعیت از مرکز تلفن، خط را تازه‌سازی کنید. فقط نشانی SIP همان خط فرستاده می‌شود.',
                ),
              ),
            ),
            if (accounts.isEmpty) ListTile(title: Text(context.words('No active line', 'خط فعالی وجود ندارد'))),
            for (final line in accounts) _AgentCard(api, line, key: ValueKey((line.id, line.aor))),
          ],
        ),
      ),
    );
  }
}

class _AgentCard extends ConsumerStatefulWidget {
  const _AgentCard(this.api, this.line, {super.key});
  final EnterpriseApi api;
  final SipAccountConfig line;

  @override
  ConsumerState<_AgentCard> createState() => _AgentCardState();
}

class _AgentCardState extends ConsumerState<_AgentCard> {
  AgentState? actual;
  DateTime? checked;
  bool pending = false, failed = false;

  String _label(AgentState? state) => switch (state) {
    AgentState.ready => context.words('Ready', 'آماده'),
    AgentState.paused => context.words('Paused', 'در استراحت'),
    AgentState.out => context.words('Signed out', 'خارج از صف'),
    null => context.words('Unknown', 'نامشخص'),
  };

  Future<void> _query([AgentState? desired]) async {
    if (pending) return;
    final line = widget.line;
    final sip = ref.read(sipProvider);
    final store = ref.read(accountsProvider);
    if (store.byId(line.id) != line) return;
    setState(() => pending = true);
    AgentState? reply;
    try {
      reply = await widget.api.queue(line.aor, desired: desired);
    } catch (_) {
      // A timeout can occur after the PBX has already applied the request.
      // Do not repeat it or optimistically infer the requested state.
    }
    if (store.byId(line.id)?.aor == line.aor) {
      sip.setQueueConfirmed(line.id, reply == null ? null : reply != AgentState.out);
    }
    if (!mounted) return;
    setState(() {
      actual = reply;
      pending = false;
      failed = reply == null;
      checked = reply == null ? null : DateTime.now();
    });
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    final time = checked == null ? '' : ' · ${TimeOfDay.fromDateTime(checked!).format(context)}';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(line.name),
              subtitle: Text(ltrIsolate(line.aor)),
              trailing: IconButton(
                tooltip: context.words('Refresh', 'تازه‌سازی'),
                icon: const Icon(Icons.refresh),
                onPressed: pending ? null : () => _query(),
              ),
            ),
            if (pending) const LinearProgressIndicator() else Text('${_label(actual)}$time'),
            if (failed) Text(context.unavailable),
            if (actual != null)
              Wrap(
                spacing: 6,
                children: [
                  for (final state in AgentState.values)
                    OutlinedButton(
                      onPressed: pending || actual == state ? null : () => _query(state),
                      child: Text(_label(state)),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
