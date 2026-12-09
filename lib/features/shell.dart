import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/db.dart';
import '../core/providers.dart';
import '../core/theme.dart';
import '../desktop/call_view.dart';
import '../desktop/desktop_shell.dart';
import '../desktop/platform.dart';
import '../sip/native_bridge.dart';
import 'activity.dart';
import 'call_card.dart';
import 'chat.dart';
import 'dialer.dart';
import 'contacts_screen.dart';
import 'settings_screen.dart';

/// Bottom tabs (Calls · Contacts · Settings), the dial button that opens the
/// keypad over Calls and Contacts, and the card that returns to a call. On a
/// computer the keypad is a tab of its own, first, rather than a button, and
/// the call fills the window (DesktopFrame); from [HomeShell.twoColumnsFrom]
/// wide (a maximised window) the keypad, or the call, stands beside the tabs.
enum _Tab { keypad, calls, contacts, settings }

const _phoneTabs = [_Tab.calls, _Tab.contacts, _Tab.settings];

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  /// Room for both columns: the tabs at a phone's width or more, and the keypad.
  static const twoColumnsFrom = 800.0;

  /// In two columns the tabs grow to this and the keypad keeps [paneWidth];
  /// a wider window keeps the pair in the middle.
  static const tabsMaxWidth = 720.0;
  static const paneWidth = 400.0;

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell> {
  _Tab _tab = isDesktop ? _Tab.keypad : _Tab.calls;
  final _addCallMode = ValueNotifier<bool>(false);
  final _subs = <StreamSubscription<dynamic>>[];

  /// One keypad, moved between its tab and the pane beside the tabs, so what
  /// is typed stays when the window is maximised or brought back.
  final _dialerKey = GlobalKey();

  /// Desktop: both columns, as last laid out.
  bool _twoColumns = false;

  @override
  void initState() {
    super.initState();
    final sip = ref.read(sipProvider);
    _subs.add(sip.notices.listen((msg) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(msg)));
    }));
    _subs.add(NativeBridge.instance.routes.listen(_openRoute));
    final pending = NativeBridge.instance.takePendingRoute();
    if (pending != null) WidgetsBinding.instance.addPostFrameCallback((_) => _openRoute(pending));
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    if (isDesktop) DesktopShell.instance.paneShowsCall.value = false;
    super.dispose();
  }

  void _selectTab(_Tab tab) {
    setState(() => _tab = tab);
    if (tab == _Tab.calls) {
      ref.read(settingsProvider).activitySeenAt = DateTime.now();
      ref.read(sipProvider).missedSeen();
    }
  }

  /// A notification or the native call screen hands over to Flutter for
  /// these flows (Transfer and Add call stay on the call screen).
  void _openRoute(String route) {
    if (!mounted) return;
    final sip = ref.read(sipProvider);
    switch (route) {
      case final r when r.startsWith('chat:'):
        final peer = r.substring(5);
        final name = sip.nameFor(peer);
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => ChatScreen(peer: peer, title: name.isNotEmpty ? name : peer)));
      case 'activity':
        _selectTab(_Tab.calls);
      case final r when r.startsWith('dial:'):
        // A number tapped in another app, for the user to check and call.
        dialFill.value = r.substring(5);
        Navigator.of(context).popUntil((r) => r.isFirst);
        if (!isDesktop) {
          _openKeypad();
        } else if (!_twoColumns) {
          _selectTab(_Tab.keypad); // in two columns the keypad is on screen
        }
    }
  }

  /// The keypad, full screen over the tabs.
  void _openKeypad() {
    _addCallMode.value = false;
    Navigator.of(context).push(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => KeypadPage(addCallMode: _addCallMode),
    ));
  }

  /// Tells the desktop frame whether the call is in the pane beside the
  /// tabs (two columns, and no page pushed over them) or must be laid over
  /// the app.
  void _paneShowsCall(bool on) {
    final pane = DesktopShell.instance.paneShowsCall;
    if (pane.value == on) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => pane.value = on);
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) return _phone(context);
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    return LayoutBuilder(builder: (context, c) {
      final two = c.maxWidth >= HomeShell.twoColumnsFrom;
      _twoColumns = two;
      _paneShowsCall(two && current && ref.read(sipProvider).hasCall);
      return _desktop(context, two);
    });
  }

  /// One column like the phone, the keypad its first tab; or, [two], the
  /// tabs and the keypad (or the call) side by side. Both are the same
  /// widgets in the same places, so going from one to the other (maximising)
  /// only lays them out again.
  Widget _desktop(BuildContext context, bool two) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    final tabs = two ? _phoneTabs : _Tab.values;
    final shown = tabs.contains(_tab) ? _tab : _Tab.calls;
    final dialer = DialerScreen(key: _dialerKey, addCallMode: _addCallMode, onShow: () => _selectTab(_Tab.keypad));
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: two ? HomeShell.tabsMaxWidth + 1 + HomeShell.paneWidth : double.infinity),
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Expanded(
                child: Column(children: [
                  if (!sip.online) const OfflineBar(),
                  Expanded(
                    child: FloatingCallLayer(
                      enabled: !two,
                      child: IndexedStack(index: _Tab.values.indexOf(shown), children: [
                        if (two) const SizedBox.shrink() else dialer,
                        const ActivityScreen(),
                        const ContactsScreen(),
                        const SettingsScreen(),
                      ]),
                    ),
                  ),
                  _BottomNav(tabs: tabs, current: shown, onTap: _selectTab, tokens: t),
                ]),
              ),
              if (two) ...[
                VerticalDivider(width: 1, color: t.border),
                SizedBox(
                  width: HomeShell.paneWidth,
                  child: sip.hasCall ? const DesktopCallView(embedded: true) : dialer,
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _phone(BuildContext context) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    return Scaffold(
      floatingActionButton: _tab == _Tab.calls || _tab == _Tab.contacts
          ? FloatingActionButton(
              tooltip: 'tabKeypad'.tr(),
              onPressed: _openKeypad,
              backgroundColor: t.accent,
              foregroundColor: t.onAccent,
              shape: const CircleBorder(),
              child: const Icon(Icons.dialpad),
            )
          : null,
      body: SafeArea(
        bottom: false,
        child: Column(children: [
          if (!sip.online) const OfflineBar(),
          Expanded(
            child: FloatingCallLayer(
              child: IndexedStack(index: _phoneTabs.indexOf(_tab), children: const [
                ActivityScreen(),
                ContactsScreen(),
                SettingsScreen(),
              ]),
            ),
          ),
        ]),
      ),
      bottomNavigationBar: _BottomNav(tabs: _phoneTabs, current: _tab, onTap: _selectTab, tokens: t),
    );
  }
}

/// No network at all: said once, over the tabs, rather than left to a red
/// status pill. It pushes the content down instead of covering it.
class OfflineBar extends StatelessWidget {
  const OfflineBar({super.key});

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      liveRegion: true,
      child: Material(
        color: t.danger,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.cloud_off, color: Colors.white, size: 16),
            const SizedBox(width: 8),
            Flexible(
              child: Text('offlineBanner'.tr(),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            ),
          ]),
        ),
      ),
    );
  }
}

class _BottomNav extends ConsumerWidget {
  const _BottomNav({required this.tabs, required this.current, required this.onTap, required this.tokens});
  final List<_Tab> tabs;
  final _Tab current;
  final ValueChanged<_Tab> onTap;
  final Tokens tokens;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = tokens;
    final db = ref.watch(dbProvider);
    final seen = ref.watch(settingsProvider).activitySeenAt;
    return Container(
      color: t.nav,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 6),
          child: Row(children: [
            for (final tab in tabs)
              Expanded(
                child: Semantics(
                  selected: tab == current,
                  button: true,
                  child: InkWell(
                    onTap: () => onTap(tab),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Stack(clipBehavior: Clip.none, children: [
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            width: 56,
                            height: 30,
                            decoration: BoxDecoration(
                              color: tab == current ? t.accentSoft : Colors.transparent,
                              borderRadius: BorderRadius.circular(15),
                            ),
                            child: Icon(_navItem(tab).$1, size: 21, color: tab == current ? t.accentText : t.text2),
                          ),
                          if (tab == _Tab.calls)
                            FutureBuilder<int>(
                              future: _navBadge(db, seen),
                              builder: (_, s) => (s.data ?? 0) == 0
                                  ? const SizedBox.shrink()
                                  : PositionedDirectional(
                                      top: -4,
                                      end: 4,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 5),
                                        decoration: BoxDecoration(color: t.missed, borderRadius: BorderRadius.circular(9)),
                                        child: Text('${s.data}',
                                            style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700)),
                                      ),
                                    ),
                            ),
                        ]),
                        const SizedBox(height: 3),
                        Text(_navItem(tab).$2,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                fontWeight: tab == current ? FontWeight.w700 : FontWeight.w500,
                                color: tab == current ? t.accentText : t.text2)),
                      ]),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

/// The Calls tab's badge: missed calls since you last looked, and unread messages.
Future<int> _navBadge(LocalDb db, DateTime seen) async => await db.missedSince(seen) + await db.unreadCount();

(IconData, String) _navItem(_Tab tab) => switch (tab) {
      _Tab.keypad => (Icons.dialpad, 'tabKeypad'.tr()),
      _Tab.calls => (Icons.schedule, 'tabCalls'.tr()),
      _Tab.contacts => (Icons.people_outline, 'tabContacts'.tr()),
      _Tab.settings => (Icons.settings_outlined, 'settings'.tr()),
    };
