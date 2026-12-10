import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart' show StringTranslateExtension;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../desktop/platform.dart';

/// Where the pointer last went down, so a picker opened by a click opens
/// there even when its caller only has the whole screen's context.
class PointerAnchor {
  PointerAnchor._();
  static Offset? _at;
  static DateTime _when = DateTime(0);
  static bool _on = false;

  /// Once, at start-up (DesktopFrame).
  static void track() {
    if (_on) return;
    _on = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute((e) {
      if (e is PointerDownEvent) {
        _at = e.position;
        _when = DateTime.now();
      }
    });
  }

  /// The last click, if it was just now (not a key press long after).
  static Offset? get recent => DateTime.now().difference(_when) < const Duration(seconds: 2) ? _at : null;
}

/// A choice opened from a control (the status pill, an account, a settings
/// row). On the phone, the bottom sheet. On the desktop, a panel against the
/// control: below it, or above it when there is more room there. The control
/// is [context]'s box when that is a control's size; otherwise the panel
/// opens where the click was, or at [at] (a right-click, global coordinates).
/// Escape or a click outside closes it.
Future<T?> showPickerPanel<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool showDragHandle = false,
  bool useSafeArea = false,
  Color? backgroundColor,
  double width = 340,
  Offset? at,
}) {
  if (!isDesktop) {
    // The phone's bottom sheet, as for a form.
    return showFormPanel<T>(
      context: context,
      builder: builder,
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      useSafeArea: useSafeArea,
      backgroundColor: backgroundColor,
    );
  }
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
  Rect? anchor;
  final box = context.findRenderObject();
  if (at == null && box is RenderBox && box.hasSize && box.size.height <= 160) {
    anchor = MatrixUtils.transformRect(box.getTransformTo(overlay), Offset.zero & box.size);
  } else if ((at ?? PointerAnchor.recent) case final p?) {
    anchor = Rect.fromCenter(center: overlay.globalToLocal(p), width: 0, height: 0);
  }
  if (anchor == null) {
    return showFormPanel<T>(context: context, builder: builder, backgroundColor: backgroundColor, maxWidth: width + 60);
  }
  return navigator.push(_PanelRoute<T>(
    anchor: anchor,
    width: width,
    builder: builder,
    padTop: showDragHandle,
    background: backgroundColor,
    textDirection: Directionality.of(context),
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
  ));
}

/// A small form (Auto-answer delay, the recordings folder) or a longer read
/// (a call, a person). On the phone, the bottom sheet; on the desktop, a
/// dialog in the middle of the window, at most [maxWidth] wide, scrolling
/// when it does not fit.
Future<T?> showFormPanel<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool showDragHandle = false,
  bool useSafeArea = false,
  Color? backgroundColor,
  double maxWidth = 460,
}) {
  if (!isDesktop) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      useSafeArea: useSafeArea,
      backgroundColor: backgroundColor,
      builder: builder,
    );
  }
  return showDialog<T>(
    context: context,
    builder: (ctx) => Dialog(
      backgroundColor: backgroundColor ?? ctx.t.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        // Where the sheet's drag handle was.
        child: Padding(padding: const EdgeInsets.only(top: 16), child: builder(ctx)),
      ),
    ),
  );
}

class _PanelRoute<T> extends PopupRoute<T> {
  _PanelRoute({
    required this.anchor,
    required this.width,
    required this.builder,
    required this.padTop,
    required this.background,
    required this.textDirection,
    required this.themes,
    required this.barrierLabel,
  });

  final Rect anchor;
  final double width;
  final WidgetBuilder builder;

  /// Content written for a sheet with a drag handle starts right under it.
  final bool padTop;
  final Color? background;
  final TextDirection textDirection;
  final CapturedThemes themes;

  @override
  final String? barrierLabel;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 120);

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      themes.wrap(CustomSingleChildLayout(
        delegate: PanelLayout(anchor: anchor, width: width, textDirection: textDirection),
        child: Builder(
          builder: (context) => Material(
            elevation: 8,
            color: background ?? context.t.surface,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: context.t.border)),
            clipBehavior: Clip.antiAlias,
            child: Padding(padding: EdgeInsets.only(top: padTop ? 10 : 4, bottom: 4), child: builder(context)),
          ),
        ),
      ));

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation, Widget child) =>
      FadeTransition(opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut), child: child);
}

/// Below the anchor, or above it when it does not fit below and there is
/// more room above; lined up with the anchor's leading edge, inside the window.
class PanelLayout extends SingleChildLayoutDelegate {
  PanelLayout({required this.anchor, required this.width, required this.textDirection});

  final Rect anchor;
  final double width;
  final TextDirection textDirection;

  static const _margin = 8.0, _gap = 4.0;

  double _below(Size area) => area.height - anchor.bottom - _gap - _margin;
  double _above() => anchor.top - _gap - _margin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final w = math.min(width, constraints.maxWidth - 2 * _margin);
    final room = math.max(_below(constraints.biggest), _above());
    return BoxConstraints(minWidth: w, maxWidth: w, maxHeight: math.max(0, room));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final below = _below(size);
    final y = childSize.height <= below || below >= _above() ? anchor.bottom + _gap : anchor.top - _gap - childSize.height;
    final x = textDirection == TextDirection.rtl ? anchor.right - childSize.width : anchor.left;
    final maxX = math.max(_margin, size.width - childSize.width - _margin);
    final maxY = math.max(_margin, size.height - childSize.height - _margin);
    return Offset(x.clamp(_margin, maxX), y.clamp(_margin, maxY));
  }

  @override
  bool shouldRelayout(PanelLayout old) => anchor != old.anchor || width != old.width || textDirection != old.textDirection;
}

/// One entry of a row's right-click menu.
typedef RowAction = (IconData icon, String label, VoidCallback run, {bool danger});

/// Desktop: a row's actions in a menu at the pointer (right-click). The
/// phone has its swipes and long-presses instead.
/// A menu row: its icon, then its label; red for what removes something.
Widget menuRow(BuildContext context, IconData icon, String label, {bool danger = false}) {
  final t = context.t;
  return Row(children: [
    Icon(icon, size: 18, color: danger ? t.danger : t.text2),
    const SizedBox(width: 12),
    Flexible(child: Text(label, style: TextStyle(color: danger ? t.danger : t.text))),
  ]);
}

Future<void> showRowMenu(BuildContext context, Offset at, List<RowAction> actions) async {
  final overlay = Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  final p = overlay.globalToLocal(at);
  final t = context.t;
  final pick = await showMenu<int>(
    context: context,
    position: RelativeRect.fromRect(p & const Size(1, 1), Offset.zero & overlay.size),
    color: t.surface,
    surfaceTintColor: Colors.transparent,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: t.border)),
    items: [
      for (var i = 0; i < actions.length; i++)
        PopupMenuItem<int>(
          value: i,
          height: 40,
          child: menuRow(context, actions[i].$1, actions[i].$2, danger: actions[i].danger),
        ),
    ],
  );
  if (pick != null) actions[pick].$3();
}

/// Shows [message] with Undo. It goes after a few seconds, as messages
/// always did: Flutter now keeps one with an action until it is tapped. With
/// a screen reader on, it still stays until dismissed.
void showUndoMessage(ScaffoldMessengerState messenger, String message, VoidCallback onUndo) {
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(seconds: 6),
      persist: MediaQuery.accessibleNavigationOf(messenger.context),
      action: SnackBarAction(label: 'undo'.tr(), onPressed: onUndo),
    ));
}
