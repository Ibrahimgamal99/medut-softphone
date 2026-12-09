import 'dart:async';

import 'package:flutter/material.dart';

import '../ui/panels.dart';
import 'call_view.dart';
import 'desktop_shell.dart';
import 'engine.dart';

/// Whether a full page (Settings › Diagnostics, a contact…) covers the home
/// screen: in the wide window it hides the pane where the call shows, so the
/// call comes over that page instead. Dialogs, panels and menus are not pages.
class PagesOverHome extends NavigatorObserver {
  final covered = ValueNotifier<bool>(false);
  final _pages = <Route<dynamic>>[];

  void _changed() {
    final v = _pages.length > 1; // the first is the home screen
    // Navigator calls this mid-build: the frame rebuilds after it.
    scheduleMicrotask(() => covered.value = v);
  }

  bool _page(Route<dynamic>? r) => r is PageRoute && r.opaque;

  /// Open menus (pickers, right-click, "more" and drop-down menus) close when
  /// the window loses focus or turns into a call card, as a computer's own
  /// menus do; dialogs and forms stay.
  void closeMenus() => navigator?.popUntil((r) => !(r is PopupRoute && r is! RawDialogRoute && r is! ModalBottomSheetRoute));

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_page(route)) _pages.add(route);
    _changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _pages.remove(route);
    _changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _pages.remove(route);
    _changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final at = oldRoute == null ? -1 : _pages.indexOf(oldRoute);
    if (at >= 0) _pages.removeAt(at);
    if (_page(newRoute)) _pages.insert(at >= 0 ? at : _pages.length, newRoute!);
    _changed();
  }
}

/// Wraps the app on the desktop (MaterialApp.builder): the call screen over
/// it while a call is up and in front, or nothing but the ringing card (or
/// the small call card) while the window is that card. In the wide layout the tabs show the call in
/// their own pane instead ([DesktopShell.paneShowsCall]).
class DesktopFrame extends StatelessWidget {
  const DesktopFrame({super.key, required this.child});
  final Widget child;

  /// The app's navigator observer (MaterialApp.navigatorObservers).
  static final pages = PagesOverHome();

  @override
  Widget build(BuildContext context) {
    final shell = DesktopShell.instance;
    PointerAnchor.track();
    return ListenableBuilder(
      listenable: Listenable.merge(
          [shell.mode, shell.callOpen, shell.paneShowsCall, pages.covered, DesktopEngine.instance.snapshotNotifier]),
      builder: (context, _) {
        final phase = DesktopEngine.instance.snapshotNotifier.value['phase'];
        final live = phase != null && phase != 'idle';
        // The window is the ringing card or the small call card: the app
        // stays loaded underneath (the page you were on, what you typed).
        final card = live && (shell.mode.value == WindowMode.ringing || shell.mode.value == WindowMode.mini);
        final over = !card && live && shell.callOpen.value && (!shell.paneShowsCall.value || pages.covered.value);
        return Stack(children: [
          // Kept mounted under the call so the tabs keep their place; it
          // gives up the keyboard while the call is over it.
          Positioned.fill(
            child: Offstage(
              offstage: card,
              child: TickerMode(enabled: !card, child: ExcludeFocus(excluding: card || over, child: child)),
            ),
          ),
          if (card)
            Positioned.fill(
              key: ValueKey(shell.mode.value),
              child: _own(DesktopCallView(compact: shell.mode.value == WindowMode.ringing, mini: shell.mode.value == WindowMode.mini)),
            )
          else if (over)
            Positioned.fill(child: _own(const DesktopCallView())),
        ]);
      },
    );
  }

  /// The call screen sits above the Navigator, so it brings the Overlay its
  /// text field and tooltips need.
  static Widget _own(Widget view) => Overlay(initialEntries: [OverlayEntry(builder: (_) => view)]);
}
