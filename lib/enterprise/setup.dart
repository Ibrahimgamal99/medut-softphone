part of 'enterprise.dart';

class _Setup extends ConsumerStatefulWidget {
  const _Setup(this.profile);
  final EnterpriseProfile profile;

  @override
  ConsumerState<_Setup> createState() => _SetupState();
}

class _SetupState extends ConsumerState<_Setup> {
  late final endpoint = TextEditingController(text: widget.profile.api?.root.toString());
  final token = TextEditingController();
  late final title = TextEditingController(text: widget.profile.brand.title);
  late final accent = TextEditingController(
    text: widget.profile.brand.accent?.toARGB32().toRadixString(16).substring(2).toUpperCase(),
  );
  late bool autoUpdate = widget.profile.autoUpdate;
  final selected = <String, String>{};
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    for (final cfg in ref.read(accountsProvider).accounts.where(widget.profile.canLookup)) {
      selected[cfg.id] = cfg.aor;
    }
  }

  @override
  void dispose() {
    endpoint.dispose();
    token.dispose();
    title.dispose();
    accent.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (saving) return;
    final code = accent.text.trim().replaceFirst(RegExp('^#'), '');
    final name = title.text.trim();
    if ((code.isNotEmpty && !RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(code)) ||
        RegExp(r'[\x00-\x1f\u202a-\u202e\u2066-\u2069]').hasMatch(name)) {
      setState(
        () => error = context.words(
          'Use a plain name and six hex digits for the color.',
          'نام ساده و کد رنگ شش‌رقمی هگز وارد کنید.',
        ),
      );
      return;
    }
    final brand = EnterpriseBrand(
      name.isEmpty ? 'Medut' : name,
      code.isEmpty ? null : Color(int.parse('ff$code', radix: 16)),
    );
    final accounts = ref.read(accountsProvider).accounts;
    late EnterpriseProfile next;
    try {
      next = EnterpriseProfile.configure(
        endpoint: endpoint.text,
        token: token.text,
        previous: widget.profile,
        autoUpdate: autoUpdate,
        brand: brand,
        callers: accounts.where((a) => selected[a.id] == a.aor),
      );
    } on FormatException {
      setState(
        () => error = context.words(
          'Enter an HTTPS service address and a valid token.',
          'نشانی HTTPS سرویس و توکن معتبر را وارد کنید.',
        ),
      );
      return;
    }
    setState(() => saving = true);
    final ok = await ref.read(enterpriseProvider).save(next);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        saving = false;
        error = context.words(
          'Secure storage failed. Changes were not saved.',
          'ذخیره در حافظهٔ امن انجام نشد. تغییرها ذخیره نشدند.',
        );
      });
    }
  }

  void _changedEndpoint() {
    setState(() {
      token.clear();
      selected.clear();
      autoUpdate = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final lines = ref.watch(accountsProvider).accounts;
    final configured = endpoint.text.trim().isNotEmpty;
    final saved = endpoint.text == widget.profile.api?.root.toString();
    return Scaffold(
      appBar: AppBar(title: Text(context.setupTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              context.words(
                'Only connect to a service approved by your organization.',
                'فقط نشانی سرویس مورد تأیید سازمان خود را وارد کنید.',
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: endpoint,
              keyboardType: TextInputType.url,
              textDirection: TextDirection.ltr,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => _changedEndpoint(),
              decoration: InputDecoration(
                hintText: 'https://example.com/api/',
                labelText: context.words('Service address', 'نشانی سرویس'),
              ),
            ),
            if (configured) ...[
              const SizedBox(height: 12),
              TextField(
                controller: token,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(
                  labelText: context.words('Access token', 'توکن دسترسی'),
                  helperMaxLines: 3,
                  helperText: saved
                      ? context.words(
                          'Leave empty to keep your saved token.',
                          'برای حفظ توکن ذخیره‌شده این کادر را خالی بگذارید.',
                        )
                      : null,
                ),
              ),
              SwitchListTile.adaptive(
                title: Text(context.words('Check for updates automatically', 'بررسی خودکار به‌روزرسانی')),
                value: autoUpdate,
                onChanged: (v) => setState(() => autoUpdate = v),
              ),
              if (lines.isNotEmpty) ...[
                Text(
                  context.words(
                    'CRM will receive the caller number and your SIP address only for the lines checked below.',
                    'فقط برای خط‌های انتخاب‌شده، شمارهٔ تماس‌گیرنده و نشانی SIP شما به CRM ارسال می‌شود.',
                  ),
                ),
                for (final account in lines)
                  CheckboxListTile(
                    title: Text(account.name),
                    subtitle: Text(ltrIsolate(account.aor)),
                    value: selected[account.id] == account.aor,
                    onChanged: (on) => setState(() {
                      if (on == true) {
                        selected[account.id] = account.aor;
                      } else {
                        selected.remove(account.id);
                      }
                    }),
                  ),
              ],
              if (widget.profile.api != null)
                TextButton(
                  onPressed: () {
                    endpoint.clear();
                    _changedEndpoint();
                  },
                  child: Text(context.words('Clear connection', 'پاک کردن اتصال')),
                ),
            ],
            const Divider(height: 32),
            TextField(
              controller: title,
              maxLength: 48,
              decoration: InputDecoration(labelText: context.words('Organization name', 'نام سازمان')),
            ),
            TextField(
              controller: accent,
              textDirection: TextDirection.ltr,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: context.words('Brand color (hex)', 'رنگ سازمانی (هگز)'),
                hintText: '0F8EB8',
              ),
            ),
            const SizedBox(height: 20),
            if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            FilledButton(onPressed: saving ? null : _save, child: Text(context.words('Save', 'ذخیره'))),
          ],
        ),
      ),
    );
  }
}
