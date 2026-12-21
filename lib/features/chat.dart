import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/db.dart';
import '../core/peer.dart';
import '../core/providers.dart';
import '../core/theme.dart';
import '../ui/widgets.dart';
import 'dialer.dart';
import 'line_selector.dart';

/// One SIP MESSAGE conversation. With an empty [peer] it starts a new one.
class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.peer, required this.title, this.accountId, this.requireLine = false});
  final String peer;
  final String title;
  final String? accountId;
  final bool requireLine;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  late String _peer = widget.accountId == null ? canonicalPeer(widget.peer) : widget.peer;
  String? _accountId;
  bool _manual = false;
  bool _sending = false;
  final _to = TextEditingController();
  final _text = TextEditingController();

  @override
  void initState() {
    super.initState();
    _accountId = widget.accountId ?? (widget.requireLine ? null : suggestedLine(ref.read(sipProvider), _peer));
  }

  @override
  void dispose() {
    _to.dispose();
    _text.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final draft = _text.text;
    final peer = canonicalPeer(_peer.isNotEmpty ? _peer : _to.text);
    final sip = ref.read(sipProvider);
    final id = _accountId;
    if (_sending || draft.trim().isEmpty || peer.isEmpty || id == null || !lineReady(sip, id)) return;
    setState(() => _sending = true);
    try {
      final accepted = await sip.sendMessage(peer, draft.trim(), accountId: id);
      if (!mounted || !accepted) return;
      if (_text.text == draft) _text.clear();
      _peer = peer;
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    ref.watch(accountsProvider);
    final line = _accountId;
    final ready = !_sending && lineReady(sip, line);
    final title = widget.title.isNotEmpty ? widget.title : (_peer.isNotEmpty ? _peer : 'newChat'.tr());
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: MediaQuery.textScalerOf(context).scale(44).clamp(kToolbarHeight, 128.0),
        title: Row(
          children: [
            if (_peer.isNotEmpty) ...[Avatar(title, size: 34), const SizedBox(width: 10)],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  if (_peer.isNotEmpty && _peer != title)
                    Text(
                      _peer,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: t.text2),
                    ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          if (_peer.isNotEmpty)
            IconButton(
              tooltip: 'call'.tr(),
              icon: Icon(Icons.call, color: ready ? t.success : null),
              onPressed: ready ? () => placeCall(context, ref, _peer, accountId: line, name: widget.title) : null,
            ),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, size) {
            // Leave the line and send button reachable when the keyboard
            // takes most of a small or landscape screen.
            final scale = MediaQuery.textScalerOf(context);
            final compact = size.maxHeight < scale.scale(360);
            final minHeight = 100 + scale.scale(_peer.isEmpty ? 160 : 94);
            return SingleChildScrollView(
              primary: false,
              child: SizedBox(
                height: math.max(minHeight, size.maxHeight),
                child: Column(
                  children: [
                    if (_peer.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: TextField(
                          controller: _to,
                          readOnly: _sending,
                          autocorrect: false,
                          keyboardType: TextInputType.emailAddress,
                          onChanged: (value) {
                            if (!_manual) setState(() => _accountId = suggestedLine(sip, canonicalPeer(value)));
                          },
                          decoration: InputDecoration(labelText: 'to'.tr(), hintText: 'targetHint'.tr()),
                        ),
                      ),
                    Expanded(
                      child: _peer.isEmpty || line == null
                          ? const SizedBox.shrink()
                          : _Thread(key: ValueKey((line, _peer)), accountId: line, peer: _peer),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: LineSelector(
                        sip: sip,
                        accountId: line,
                        onChanged: _sending
                            ? null
                            : (id) => setState(() {
                                _manual = true;
                                _accountId = id;
                              }),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                      decoration: BoxDecoration(
                        color: t.nav,
                        border: Border(top: BorderSide(color: t.border)),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _text,
                              minLines: 1,
                              maxLines: compact ? 1 : 4,
                              textInputAction: TextInputAction.send,
                              onSubmitted: (_) => _send(),
                              decoration: InputDecoration(hintText: 'typeMessage'.tr()),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton.filled(
                            tooltip: 'send'.tr(),
                            style: IconButton.styleFrom(backgroundColor: t.accent, foregroundColor: t.onAccent),
                            onPressed: ready ? _send : null,
                            icon: const Icon(Icons.send),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A new key disposes the previous snapshot on every line change. Only the
/// route in front may acknowledge incoming rows it actually loaded.
class _Thread extends ConsumerStatefulWidget {
  const _Thread({super.key, required this.accountId, required this.peer});
  final String accountId, peer;

  @override
  ConsumerState<_Thread> createState() => _ThreadState();
}

class _ThreadState extends ConsumerState<_Thread> with WidgetsBindingObserver {
  late final _db = ref.read(dbProvider);
  late Future<List<ChatMessage>> _rows;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _rows = _db.thread(widget.accountId, widget.peer);
    _db.addListener(_reload);
  }

  void _reload() {
    final rows = _db.thread(widget.accountId, widget.peer);
    setState(() {
      _rows = rows;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _reload();
  }

  @override
  void dispose() {
    _db.removeListener(_reload);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = ModalRoute.isCurrentOf(context) ?? true;
    return FutureBuilder<List<ChatMessage>>(
      future: _rows,
      builder: (_, s) {
        if (s.hasError) {
          return Center(
            child: TextButton(onPressed: _reload, child: Text('retry'.tr())),
          );
        }
        final items = s.data ?? const <ChatMessage>[];
        if (current && s.connectionState == ConnectionState.done && items.any((m) => !m.outgoing && !m.read)) {
          final lastId = items.fold<int>(0, (id, m) => (m.id ?? 0) > id ? m.id! : id);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
            if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
            _db.markRead(widget.accountId, widget.peer, throughId: lastId);
          });
        }
        if (items.isEmpty) {
          return Center(
            child: Text('noMessages'.tr(), style: TextStyle(color: context.t.text2)),
          );
        }
        return ListView.builder(
          reverse: true,
          padding: const EdgeInsets.all(16),
          itemCount: items.length,
          itemBuilder: (_, i) => _Bubble(items[items.length - 1 - i]),
        );
      },
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble(this.m);
  final ChatMessage m;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Align(
      alignment: m.outgoing ? AlignmentDirectional.centerEnd : AlignmentDirectional.centerStart,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
        decoration: BoxDecoration(
          color: m.outgoing ? t.accent : t.surface,
          border: m.outgoing ? null : Border.all(color: t.border),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(m.body, style: TextStyle(color: m.outgoing ? t.onAccent : t.text, fontSize: 15)),
            const SizedBox(height: 2),
            Text(
              DateFormat.Hm().format(m.at),
              style: TextStyle(fontSize: 10, color: m.outgoing ? t.onAccent.withValues(alpha: 0.75) : t.text2),
            ),
          ],
        ),
      ),
    );
  }
}
