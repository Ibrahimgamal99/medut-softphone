import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/accounts.dart';
import '../core/providers.dart';
import '../core/theme.dart';
import '../desktop/desktop_files.dart';
import '../desktop/engine_log.dart';
import '../sip/native_bridge.dart';
import '../sip/sip_service.dart';
import '../ui/widgets.dart';
import '../ui/panels.dart' show menuRow;

/// How bad a log line reads: a failure, a warning (retrying, reconnecting),
/// or nothing to worry about.
enum LogLevel { error, warning, info }

LogLevel levelOf(String line) {
  final l = line.toLowerCase();
  if (RegExp(r'\b(failed|failure|error|exception|refused|unreachable|forbidden|unauthori[sz]ed)\b').hasMatch(l) ||
      RegExp(r'\b(sip/2\.0 [4-6]\d\d)\b').hasMatch(l)) {
    return LogLevel.error;
  }
  if (RegExp(r'(reconnect|retry|timed? ?out|stall|no audio|no invite|resetting|still not registered|hanging up|weak|warning)')
      .hasMatch(l)) {
    return LogLevel.warning;
  }
  return LogLevel.info;
}

/// The lines of [lines] that hold [query] (any case), newest first.
List<String> filterLog(List<String> lines, String query) {
  final q = query.trim().toLowerCase();
  final out = q.isEmpty ? lines.toList() : lines.where((l) => l.toLowerCase().contains(q)).toList();
  return out.reversed.toList();
}

/// What a shared log starts with: the app, the SDK, the system, and every
/// account's state (never a password: the engines redact the lines too).
String logHeader(SipService sip, {required String app, required String os, required DateTime at}) => logHeaderFor(
      [for (final rt in sip.runtimes.values) (rt.cfg, rt.status.name, rt.error)],
      app: app,
      sdk: sip.sdkVersion,
      os: os,
      online: sip.online,
      at: at,
    );

String logHeaderFor(List<(SipAccountConfig, String, String)> accounts,
    {required String app, required String sdk, required String os, required bool online, required DateTime at}) {
  final b = StringBuffer()
    ..writeln('Medut ${app.isEmpty ? '-' : app} · SDK ${sdk.isEmpty ? '-' : sdk} · $os')
    ..writeln('Shared ${at.toIso8601String()}')
    ..writeln('Network: ${online ? 'online' : 'offline'}');
  for (final (c, status, error) in accounts) {
    b.write('Account ${c.label}: ${c.user}@${c.domain} ${c.transport.toUpperCase()} — $status');
    if (error.isNotEmpty) b.write(' ($error)');
    b.writeln();
  }
  return b.toString();
}

/// The connection log and the SIP trace, for troubleshooting a PBX: search,
/// one source or both, failures in red and warnings in amber, newest first
/// and following new lines unless paused. On top, each account's state with
/// a way to register it again. Copy takes what is shown; Share sends the
/// whole log file, after a header naming the app, the SDK and the accounts.
class LogScreen extends ConsumerStatefulWidget {
  const LogScreen({super.key, this.source = 'conn'});

  /// conn | sip | all
  final String source;

  @override
  ConsumerState<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends ConsumerState<LogScreen> {
  late String _source = widget.source;
  final _query = TextEditingController();
  bool _paused = false;
  List<String>? _frozen;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<String> _lines(SipService sip) => switch (_source) {
        'sip' => sip.sipLog,
        'all' => [...sip.connLog, ...sip.sipLog.map((e) => 'SIP  $e')],
        _ => sip.connLog,
      };

  void _togglePause(SipService sip) => setState(() {
        _paused = !_paused;
        _frozen = _paused ? List.of(_lines(sip)) : null;
      });

  Future<void> _copy(List<String> shown) async {
    await Clipboard.setData(ClipboardData(text: shown.reversed.join('\n')));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('logCopied'.tr())));
  }

  Future<void> _share(SipService sip) async {
    var version = const String.fromEnvironment('MEDUT_VERSION', defaultValue: 'dev');
    try {
      version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
    final os = Platform.operatingSystem;
    final at = DateTime.now();
    final summary = StringBuffer(logHeaderFor([], app: version, sdk: sip.sdkVersion, os: os,
        online: sip.online, at: at));
    for (final rt in sip.runtimes.values) {
      summary.writeln('${rt.cfg.transport.toUpperCase()} · ${rt.status.name} · SIP ${rt.sipCode}');
    }
    try {
      final recent = await sip.db.calls(limit: 100);
      final loss = recent.map((c) => c.lossPct).whereType<double>().where((v) => v.isFinite && v >= 0).toList();
      if (loss.isNotEmpty) {
        final average = loss.reduce((a, b) => a + b) / loss.length;
        summary.writeln('Packet loss · ${average.toStringAsFixed(2)}% (${loss.length} calls)');
      }
    } catch (_) {}
    if (!mounted) return;
    String? details;
    var include = false;
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, update) {
        final preview = include ? details! : summary.toString();
        return AlertDialog(
          title: Text('diagnostics'.tr()),
          content: SizedBox(width: 520, child: Column(mainAxisSize: MainAxisSize.min, children: [
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('logDetails'.tr()),
              value: include,
              onChanged: (on) async {
                if (on == true && details == null) {
                  final full = await NativeBridge.instance.fullLog();
                  final body = full == null || full.trim().isEmpty ? [...sip.connLog, '', ...sip.sipLog].join('\n') : full;
                  details = EngineLog.redact('${logHeader(sip, app: version, os: os, at: at)}\n$body');
                }
                if (ctx.mounted) update(() => include = on == true);
              },
            ),
            Flexible(child: SingleChildScrollView(child: SelectableText(preview, textDirection: TextDirection.ltr))),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text('cancel'.tr())),
            FilledButton(onPressed: () => Navigator.pop(ctx, preview), child: Text('share'.tr())),
          ],
        );
      }),
    );
    if (text != null && mounted) await shareTextFile('medut-${at.millisecondsSinceEpoch}.log', text);
  }

  Future<void> _clear(SipService sip) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('clearLog'.tr()),
        content: Text('clearLogSub'.tr()),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text('cancel'.tr())),
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text('clear'.tr())),
        ],
      ),
    );
    if (ok != true) return;
    await NativeBridge.instance.clearLog();
    setState(() {
      _frozen = _paused ? const [] : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    final shown = filterLog(_frozen ?? _lines(sip), _query.text);
    return Scaffold(
      appBar: AppBar(
        title: Text('diagnostics'.tr()),
        actions: [
          IconButton(
            tooltip: _paused ? 'logFollow'.tr() : 'logPause'.tr(),
            icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
            onPressed: () => _togglePause(sip),
          ),
          IconButton(tooltip: 'share'.tr(), icon: const Icon(Icons.ios_share), onPressed: () => _share(sip)),
          // Copy and Clear under More, so the title keeps its room on a phone.
          PopupMenuButton<int>(
            tooltip: 'more'.tr(),
            onSelected: (v) => v == 0 ? _copy(shown) : _clear(sip),
            itemBuilder: (_) => [
              PopupMenuItem(value: 0, enabled: shown.isNotEmpty, child: menuRow(context, Icons.copy, 'copy'.tr())),
              PopupMenuItem(value: 1, child: menuRow(context, Icons.delete_outline, 'clearLog'.tr(), danger: true)),
            ],
          ),
        ],
      ),
      body: Column(children: [
        // Each account, live: its state, why, and Register again.
        if (!sip.online) const OfflineBar(),
        for (final rt in sip.runtimes.values) _AccountRow(rt: rt, onRetry: () => sip.retryNow(rt.cfg.id)),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: SegmentedButton<String>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: 'conn', label: Text('logConnection'.tr())),
              ButtonSegment(value: 'sip', label: Text('logSip'.tr())),
              ButtonSegment(value: 'all', label: Text('logAll'.tr())),
            ],
            selected: {_source},
            onSelectionChanged: (v) => setState(() {
              _source = v.first;
              if (_paused) _frozen = List.of(_lines(sip));
            }),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: TextField(
            controller: _query,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 20),
              hintText: 'logSearch'.tr(),
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'clear'.tr(),
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(_query.clear),
                    ),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
            ),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(child: Text('emptyLog'.tr(), style: TextStyle(color: t.text2)))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                  itemCount: shown.length,
                  separatorBuilder: (_, _) => Divider(height: 12, color: t.border),
                  itemBuilder: (_, i) {
                    final line = shown[i];
                    final color = switch (levelOf(line)) {
                      LogLevel.error => t.danger,
                      LogLevel.warning => t.warn,
                      LogLevel.info => t.text,
                    };
                    // Numbers and SIP text read left to right in any language.
                    return Directionality(
                      textDirection: TextDirection.ltr,
                      child: SelectableText(line, style: mono(context, size: 11, color: color)),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

class _AccountRow extends StatelessWidget {
  const _AccountRow({required this.rt, required this.onRetry});
  final AccountRuntime rt;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    // The same words and colours as Settings and the keypad, and the server's own reason.
    final color = regColor(t, rt.status);
    final word = regText(rt);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
      child: Row(children: [
        Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(rt.cfg.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(rt.error.isEmpty ? word : '$word · ${rt.error}',
                maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: color)),
          ]),
        ),
        TextButton.icon(
          onPressed: rt.status == RegStatus.registering ? null : onRetry,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text('retryNow'.tr()),
        ),
      ]),
    );
  }
}
