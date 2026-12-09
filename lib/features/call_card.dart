import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers.dart';
import '../core/theme.dart';
import '../sip/sip_service.dart';
import '../ui/widgets.dart';

/// Where a card of [card] size sits in [area] for a saved position: the
/// fractions run 0..1 across the free space, so the card never leaves the
/// area, whatever its size now.
Offset cardOffset(Size area, Size card, Offset fraction, {double margin = 12}) {
  final freeW = (area.width - card.width - 2 * margin).clamp(0.0, double.infinity);
  final freeH = (area.height - card.height - 2 * margin).clamp(0.0, double.infinity);
  return Offset(margin + freeW * fraction.dx.clamp(0.0, 1.0), margin + freeH * fraction.dy.clamp(0.0, 1.0));
}

/// The fractions for a card dropped at [topLeft]: the inverse of [cardOffset].
Offset cardFraction(Size area, Size card, Offset topLeft, {double margin = 12}) {
  final freeW = area.width - card.width - 2 * margin;
  final freeH = area.height - card.height - 2 * margin;
  return Offset(
    freeW <= 0 ? 0 : ((topLeft.dx - margin) / freeW).clamp(0.0, 1.0),
    freeH <= 0 ? 0 : ((topLeft.dy - margin) / freeH).clamp(0.0, 1.0),
  );
}

/// A call card floating over the tabs while a call is up: who, how long,
/// mute and hang up. Drag it anywhere; it stays inside [child]'s area and
/// comes back where it was left. Tap it to open the call.
class FloatingCallLayer extends ConsumerStatefulWidget {
  const FloatingCallLayer({super.key, required this.child, this.enabled = true});
  final Widget child;

  /// Off where the call is on screen anyway (the desktop's two columns).
  final bool enabled;

  @override
  ConsumerState<FloatingCallLayer> createState() => _FloatingCallLayerState();
}

class _FloatingCallLayerState extends ConsumerState<FloatingCallLayer> {
  static const _height = 64.0;
  Offset? _dragAt; // top-left while dragging

  @override
  Widget build(BuildContext context) {
    final sip = ref.watch(sipProvider);
    final settings = ref.watch(settingsProvider);
    final call = sip.hasCall ? (sip.focused ?? sip.calls.first) : null;
    return LayoutBuilder(builder: (context, c) {
      final area = Size(c.maxWidth, c.maxHeight);
      final card = Size((area.width - 24).clamp(0.0, 340.0), _height);
      final at = _dragAt ?? cardOffset(area, card, settings.callCardAt);
      return Stack(children: [
        widget.child,
        if (call != null && widget.enabled)
          Positioned(
            left: at.dx,
            top: at.dy,
            width: card.width,
            child: GestureDetector(
              onPanStart: (_) => setState(() => _dragAt = at),
              onPanUpdate: (d) => setState(() {
                final p = (_dragAt ?? at) + d.delta;
                // The same bounds it settles in, so letting go does not move it.
                final lo = cardOffset(area, card, Offset.zero), hi = cardOffset(area, card, const Offset(1, 1));
                _dragAt = Offset(p.dx.clamp(lo.dx, hi.dx), p.dy.clamp(lo.dy, hi.dy));
              }),
              onPanEnd: (_) {
                final drop = _dragAt;
                setState(() => _dragAt = null);
                if (drop != null) settings.callCardAt = cardFraction(area, card, drop);
              },
              child: _CallCard(call: call, sip: sip, height: _height),
            ),
          ),
      ]);
    });
  }
}

class _CallCard extends StatefulWidget {
  const _CallCard({required this.call, required this.sip, required this.height});
  final ActiveCall call;
  final SipService sip;
  final double height;

  @override
  State<_CallCard> createState() => _CallCardState();
}

class _CallCardState extends State<_CallCard> {
  late final Timer _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  String _line(ActiveCall call) {
    if (call.phase == Phase.held) return 'onHold'.tr();
    final since = call.answeredAt;
    if (since == null) return call.phase == Phase.incoming ? 'incomingCall'.tr() : 'calling'.tr();
    final d = DateTime.now().difference(since);
    final h = d.inHours;
    final mm = (d.inMinutes % 60).toString().padLeft(2, '0');
    final ss = (d.inSeconds % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final call = widget.call;
    final ringing = call.phase == Phase.incoming;
    final others = widget.sip.calls.length - 1;
    return Semantics(
      container: true,
      label: '${'returnToCall'.tr()}: ${call.title}',
      child: Material(
        color: t.surface,
        elevation: 6,
        shadowColor: Colors.black38,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22), side: BorderSide(color: t.border)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.sip.openCallScreen,
          child: SizedBox(
            height: widget.height,
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
              child: Row(children: [
                Stack(clipBehavior: Clip.none, children: [
                  Avatar(call.title, size: 42),
                  if (others > 0)
                    PositionedDirectional(
                      end: -4,
                      bottom: -4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(color: t.accent, borderRadius: BorderRadius.circular(8)),
                        child: Text('+$others', style: TextStyle(fontSize: 10, color: t.onAccent, fontWeight: FontWeight.w700)),
                      ),
                    ),
                ]),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    NameText(call.title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5)),
                    Text(_line(call),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono(context, size: 12, color: call.phase == Phase.held ? t.warn : t.success)),
                  ]),
                ),
                if (!ringing)
                  IconButton(
                    tooltip: call.muted ? 'unmute'.tr() : 'mute'.tr(),
                    isSelected: call.muted,
                    style: IconButton.styleFrom(
                      backgroundColor: call.muted ? t.text : t.surface2,
                      foregroundColor: call.muted ? t.surface : t.text,
                    ),
                    icon: Icon(call.muted ? Icons.mic_off : Icons.mic_none, size: 20),
                    onPressed: () => widget.sip.callAction('toggleMute'),
                  ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: ringing ? 'decline'.tr() : 'trayHangUp'.tr(),
                  style: IconButton.styleFrom(backgroundColor: t.danger, foregroundColor: Colors.white),
                  icon: const Icon(Icons.call_end, size: 20),
                  onPressed: () => widget.sip.callAction(ringing ? 'decline' : 'hangup'),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
