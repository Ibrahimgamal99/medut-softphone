import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications_linux/flutter_local_notifications_linux.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:path/path.dart' as p;
import 'package:screen_retriever/screen_retriever.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../core/db.dart';
import '../core/settings.dart';
import '../sip/native_bridge.dart';
import '../sip/sip_service.dart';
import 'call_links.dart';
import 'desktop_frame.dart';
import 'engine.dart';

/// How the window is shown: the app, or the small always-on-top card a call
/// rings in while the app is hidden or behind other windows.
/// normal; ringing: the window is the ringing card; mini: the window is the
/// small call card the call screen shrank to, on top of everything.
enum WindowMode { normal, ringing, mini }

/// The desktop around the app: the window (close keeps Medut in the tray),
/// the tray icon and its menu, the ringing pop-up and notifications, links
/// and command lines handed over by a second launch, and start at login.
class DesktopShell with WindowListener, TrayListener, WidgetsBindingObserver {
  DesktopShell._();
  static final instance = DesktopShell._();

  static const _channel = MethodChannel('medut/desktop');
  /// One column, like the phone: the keypad is a tab. From
  /// HomeShell.twoColumnsFrom wide (a maximised window), the keypad stands
  /// beside the tabs instead.
  static const normalSize = Size(420, 760);
  static const minSize = Size(360, 640);
  /// The largest the window gets, maximised too: the two columns at their
  /// widest (720 + 400), no screen of empty space around them.
  static const maxSize = Size(1120, 900);
  static const popupSize = Size(380, 216);
  static const miniSize = Size(360, 76);

  final mode = ValueNotifier<WindowMode>(WindowMode.normal);

  /// The call screen is in front (over the tabs, or in the wide layout's pane).
  final callOpen = ValueNotifier<bool>(false);

  /// The wide layout's right-hand pane is on screen and shows the call
  /// there, so it is not also laid over the app (HomeShell sets it).
  final paneShowsCall = ValueNotifier<bool>(false);

  late AppSettings _settings;
  late LocalDb _db;
  SipService? _sip;
  final _engine = DesktopEngine.instance;
  final _notes = Platform.isLinux ? LinuxFlutterLocalNotificationsPlugin() : null;
  bool _quitting = false;
  bool _trayUp = false;

  /// Window state before the ringing card replaced it.
  Rect? _savedBounds;

  /// The window's place and size before it became the small call card.
  Rect? _miniFrom;
  Timer? _miniSave;
  bool _wasVisible = true, _wasMinimized = false;

  // ── Start-up ──────────────────────────────────────────────────────────────

  /// Before runApp: the window, shown at once unless started at login.
  Future<void> init({required AppSettings settings, required LocalDb db, required bool minimized}) async {
    _settings = settings;
    _db = db;
    await windowManager.ensureInitialized();
    windowManager.addListener(this);
    // The close button reaches Dart either as window_manager's close event or
    // as Flutter's own "may the app exit?" (whichever handler GTK runs first).
    WidgetsBinding.instance.addObserver(this);
    await windowManager.setPreventClose(true);
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(size: normalSize, minimumSize: minSize, maximumSize: maxSize, center: true, title: 'Medut'),
      () async {
        await _minSize(minSize);
        await _maxSize(maxSize);
        if (minimized && await _hasTray()) return; // started at login: in the tray
        await windowManager.show();
        await windowManager.focus();
      },
    );
    launchAtStartup.setup(appName: 'Medut', appPath: Platform.resolvedExecutable, args: const ['--minimized']);
    _channel.setMethodCallHandler((call) async {
      // A second launch (a link, the menu, the command line) hands its arguments here.
      if (call.method == 'open') await handleArgs([for (final a in call.arguments as List? ?? const []) '$a']);
    });
  }

  /// After SIP has started: the engine's hooks, the tray, notifications.
  Future<void> attach(SipService sip) async {
    _sip = sip;
    final h = _engine.hooks;
    h.ringing = (on) => unawaited(_ringing(on));
    h.showCall = () {
      callOpen.value = true;
      if (mode.value == WindowMode.mini) {
        unawaited(mini(false));
      } else if (mode.value == WindowMode.normal) {
        unawaited(showWindow());
      }
    };
    h.openRoute = (route) {
      callOpen.value = false; // the chat or the Calls tab, not the call over them
      unawaited(mini(false).then((_) => showWindow()));
      NativeBridge.instance.deliver('openRoute', {'route': route});
    };
    // The small card goes when the last call does.
    _engine.snapshotNotifier.addListener(() {
      if (mode.value == WindowMode.mini && _engine.calls.isEmpty) unawaited(mini(false));
    });
    h.missed = (count, latest, title) => unawaited(_notify(_missedId, title, latest, route: 'activity'));
    h.message = (peer, who, body) => unawaited(_notify(_messageId, who, body, route: 'chat:$peer'));
    // A dropped call: the notification opens the keypad with its number, to call back.
    // As on Android: the notice fills the keypad, its Call back calls.
    h.callLost = (who, number, title) => unawaited(_notify(_lostId, title, who,
        route: 'dial:$number', actions: [LinuxNotificationAction(key: 'callBack', label: 'callBack'.tr())]));
    h.status = (_, _, _) => _scheduleTray();
    h.foreground = () => _focused;
    _db.addListener(_scheduleTray);
    _settings.addListener(_scheduleTray);
    sip.addListener(_scheduleTray);

    await _notes?.initialize(
      settings: const LinuxInitializationSettings(defaultActionName: 'Open'),
      onDidReceiveNotificationResponse: (r) => unawaited(_onNotification(r.actionId, r.payload)),
    );
    try {
      trayManager.addListener(this);
      await _tray();
      _trayUp = true;
    } catch (e) {
      debugPrint('no tray: $e');
    }
  }

  // ── The window ────────────────────────────────────────────────────────────

  bool _focused = true;

  @override
  void onWindowFocus() => _focused = true;

  @override
  void onWindowBlur() {
    _focused = false;
    DesktopFrame.pages.closeMenus();
  }

  @override
  void onWindowClose() => unawaited(_close());

  /// The size before the maximise button made the window big, to go back
  /// to, and the size it became: resized by hand since, the next press
  /// grows it again.
  Size? _beforeBig;
  Size? _bigSize;

  /// Maximise doesn't fill the screen: it would be mostly empty, and with
  /// the size limit KWin pins a maximised window to the top-left corner and
  /// snaps it back there when dragged. So the button grows the window to
  /// [maxSize] as an ordinary window, centred, which moves freely; pressed
  /// again, it goes back to the size it had, centred too.
  @override
  void onWindowMaximize() => unawaited(_bigOrBack());

  Future<void> _bigOrBack() async {
    if (mode.value != WindowMode.normal) return;
    try {
      await windowManager.unmaximize();
      // The window manager puts the old size back first.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final now = (await windowManager.getBounds()).size;
      final big = _bigSize;
      if (big != null && (now.width - big.width).abs() < 6 && (now.height - big.height).abs() < 6) {
        // Still as this button made it: back to the size before.
        final before = _beforeBig ?? normalSize;
        _beforeBig = _bigSize = null;
        await _resizeCentred(before);
      } else {
        _beforeBig = now;
        await _resizeCentred(maxSize);
        _bigSize = (await windowManager.getBounds()).size;
      }
    } catch (e) {
      debugPrint('maximise: $e');
    }
  }

  /// On Wayland an app can't place its window; the compositor centres a
  /// window as it appears (KWin, GNOME). So the window is shown again at its
  /// new size, which puts it in the middle. Elsewhere it centres itself.
  static bool get _wayland =>
      Platform.isLinux &&
      (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty &&
      !(Platform.environment['GDK_BACKEND'] ?? '').startsWith('x11');

  Future<void> _resizeCentred(Size size) async {
    if (_wayland) {
      await windowManager.hide();
      await windowManager.setSize(size);
      await windowManager.show();
      await windowManager.focus();
    } else {
      await windowManager.setSize(size);
      await windowManager.center();
    }
    // The compositor's resize lands a moment later.
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }

  /// The small card was dragged: remember where, for the next time.
  @override
  void onWindowMove() {
    if (mode.value != WindowMode.mini) return;
    _miniSave?.cancel();
    _miniSave = Timer(const Duration(milliseconds: 400), () => unawaited(_saveMiniPlace()));
  }

  @override
  void onWindowMoved() => onWindowMove();

  Future<void> _saveMiniPlace() async {
    if (mode.value != WindowMode.mini) return;
    try {
      _settings.miniWindowAt = await windowManager.getPosition();
    } catch (_) {}
  }

  /// Flutter asks before the window's close button ends the app: only Quit does.
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (_quitting) return AppExitResponse.exit;
    await _close();
    return _quitting ? AppExitResponse.exit : AppExitResponse.cancel;
  }

  /// Closing hides to the tray, so calls still ring; with no tray to come
  /// back from (GNOME without the AppIndicator extension), minimise instead.
  Future<void> _close() async {
    if (_quitting) return;
    if (!_settings.closeToTray) return quit();
    if (_trayUp && await _hasTray()) {
      await windowManager.hide();
    } else {
      await windowManager.minimize();
    }
  }

  Future<void> showWindow() async {
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
  }

  /// Unregisters every account, then closes the app (tray › Quit).
  Future<void> quit() async {
    _quitting = true;
    await _notes?.cancelAll();
    await _engine.shutdown();
    if (_trayUp) await trayManager.destroy();
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  }

  /// Whether a tray (StatusNotifierItem host) is there to hide into. Windows
  /// always has one; on Linux KDE, Xfce and Cinnamon do, GNOME only with the
  /// AppIndicator extension.
  static Future<bool> _hasTray() async {
    if (!Platform.isLinux) return true;
    try {
      final r = await Process.run('dbus-send', [
        '--session',
        '--print-reply',
        '--dest=org.freedesktop.DBus',
        '/org/freedesktop/DBus',
        'org.freedesktop.DBus.NameHasOwner',
        'string:org.kde.StatusNotifierWatcher',
      ]);
      return (r.stdout as String).contains('boolean true');
    } on ProcessException {
      return true; // cannot tell: trust the setting
    }
  }

  // ── Ringing ───────────────────────────────────────────────────────────────

  /// A call rings: in the app if you are looking at it, otherwise in a small
  /// card on top of everything at the bottom corner (and, on Wayland, which
  /// does not let an app put itself on top, a notification with Answer and
  /// Decline). When it stops ringing the window goes back as it was, unless
  /// the call was answered.
  Future<void> _ringing(bool on) {
    // One change of the window at a time, each to where the ringing is now:
    // a call answered or ended while the card was still being put up must
    // not leave the window small or on top.
    _wantRing = on;
    return _ringStep = _ringStep.then((_) => _applyRinging(_wantRing)).catchError((Object e) {
      debugPrint('ringing window: $e');
    });
  }

  bool _wantRing = false;
  Future<void> _ringStep = Future.value();

  // ── The small call card ─────────────────────────────────────────────────

  /// [on]: the window becomes a small card with the call (who, time, mute,
  /// hang up) on top of every other window, where it was left last time;
  /// off: back to the window as it was. Each change waits for the one
  /// before it, like the ringing card's.
  Future<void> mini(bool on) {
    return _ringStep = _ringStep.then((_) => on ? _enterMini() : _leaveMini()).catchError((Object e) {
      debugPrint('small call window: $e');
    });
  }

  /// The smallest the window may be. window_manager's own hint does not
  /// hold on Linux (GTK writes the hints from what the view asks for), so
  /// there the runner makes the view ask for it.
  Future<void> _minSize(Size s) async {
    await windowManager.setMinimumSize(s);
    if (Platform.isLinux) await _channel.invokeMethod<void>('minSize', {'width': s.width, 'height': s.height});
  }

  /// The largest the window may be; on Linux the runner sets GTK's hint.
  Future<void> _maxSize(Size s) async {
    await windowManager.setMaximumSize(s);
    if (Platform.isLinux) await _channel.invokeMethod<void>('maxSize', {'width': s.width, 'height': s.height});
  }

  Future<void> _enterMini() async {
    if (mode.value != WindowMode.normal || _engine.calls.isEmpty) return;
    _miniFrom = await windowManager.getBounds();
    DesktopFrame.pages.closeMenus();
    mode.value = WindowMode.mini;
    callOpen.value = true;
    await _minSize(const Size(260, 64));
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.setSize(miniSize);
    await windowManager.setPosition(await _miniPlace());
    await windowManager.setAlwaysOnTop(true);
    await windowManager.show();
  }

  Future<void> _leaveMini() async {
    if (mode.value != WindowMode.mini) return;
    _miniSave?.cancel();
    await _saveMiniPlace();
    mode.value = WindowMode.normal;
    await windowManager.setAlwaysOnTop(false);
    await _minSize(minSize);
    final b = _miniFrom;
    if (b != null) await windowManager.setBounds(b);
    if (_engine.calls.isNotEmpty) callOpen.value = true; // the call, full size
    await showWindow();
  }

  /// Where the card was left, if that is still on a screen; otherwise the
  /// bottom end corner of the main screen.
  Future<Offset> _miniPlace() async {
    final saved = _settings.miniWindowAt;
    if (saved != null) {
      final card = saved & miniSize;
      for (final d in await screenRetriever.getAllDisplays()) {
        final area = (d.visiblePosition ?? Offset.zero) & (d.visibleSize ?? d.size);
        if (area.contains(card.topLeft) && area.contains(card.bottomRight - const Offset(1, 1))) return saved;
      }
    }
    final d = await screenRetriever.getPrimaryDisplay();
    final at = d.visiblePosition ?? Offset.zero;
    final area = d.visibleSize ?? d.size;
    return Offset(at.dx + area.width - miniSize.width - 16, at.dy + area.height - miniSize.height - 16);
  }

  Future<void> _applyRinging(bool on) async {
    // A second call rings while the call is the small card: back to the
    // full window, where the waiting call's choices fit.
    if (on && mode.value == WindowMode.mini) {
      await _leaveMini();
      return;
    }
    if (on && mode.value == WindowMode.ringing) return; // already the card
    if (on) {
      callOpen.value = true;
      final visible = await windowManager.isVisible();
      final minimized = await windowManager.isMinimized();
      if (visible && !minimized && _focused) return;
      _wasVisible = visible;
      _wasMinimized = minimized;
      _savedBounds = await windowManager.getBounds();
      DesktopFrame.pages.closeMenus();
      mode.value = WindowMode.ringing;
      await _minSize(const Size(300, 160));
      if (minimized) await windowManager.restore();
      await windowManager.setSize(popupSize);
      final d = await screenRetriever.getPrimaryDisplay();
      final at = d.visiblePosition ?? Offset.zero;
      final area = d.visibleSize ?? d.size;
      await windowManager.setPosition(Offset(at.dx + area.width - popupSize.width - 16, at.dy + area.height - popupSize.height - 16));
      await windowManager.setAlwaysOnTop(true);
      await windowManager.show();
      await windowManager.focus();
      if (Platform.environment['XDG_SESSION_TYPE'] == 'wayland') await _ringNotification();
      return;
    }
    await _notes?.cancel(id: _ringId);
    if (mode.value != WindowMode.ringing) return;
    mode.value = WindowMode.normal;
    await windowManager.setAlwaysOnTop(false);
    await _minSize(minSize);
    final b = _savedBounds;
    if (b != null) await windowManager.setBounds(b);
    if (_engine.calls.isNotEmpty) {
      await showWindow(); // answered: the call screen, full size
    } else if (!_wasVisible) {
      callOpen.value = false;
      await windowManager.hide();
    } else if (_wasMinimized) {
      callOpen.value = false;
      await windowManager.minimize();
    }
  }

  static const _ringId = 1, _missedId = 2, _messageId = 3, _lostId = 4;

  Future<void> _ringNotification() async {
    final s = _engine.snapshotNotifier.value;
    // A call waiting rings over the call in front: the notification is for it.
    final w = s['waiting'] is Map ? s['waiting'] as Map : null;
    final title = w != null ? '${w['title']}' : '${s['name']}'.isNotEmpty ? '${s['name']}' : '${s['number']}';
    await _notes?.show(
      id: _ringId,
      title: title,
      body: 'incomingCall'.tr(),
      notificationDetails: LinuxNotificationDetails(
        urgency: LinuxNotificationUrgency.critical,
        timeout: const LinuxNotificationTimeout.expiresNever(),
        resident: true,
        suppressSound: true, // the ringtone is ringing
        icon: FilePathLinuxIcon(_iconFile),
        actions: [
          LinuxNotificationAction(key: 'answer', label: 'answer'.tr()),
          LinuxNotificationAction(key: 'decline', label: 'decline'.tr()),
        ],
      ),
      payload: 'ring',
    );
  }

  Future<void> _notify(int id, String title, String body,
      {required String route, List<LinuxNotificationAction> actions = const []}) async {
    if (_notes == null) return; // Windows: the tray shows it
    await _notes.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: LinuxNotificationDetails(icon: FilePathLinuxIcon(_iconFile), actions: actions),
      payload: route,
    );
  }

  Future<void> _onNotification(String? action, String? payload) async {
    switch (action) {
      case 'answer':
        final waiting = _engine.snapshotNotifier.value['waiting'] != null;
        await _engine.action(waiting ? 'acceptWaiting' : 'answer');
      case 'decline':
        final waiting = _engine.snapshotNotifier.value['waiting'] != null;
        await _engine.action(waiting ? 'declineWaiting' : 'decline');
      case 'callBack' when payload != null && payload.startsWith('dial:'):
        await showWindow();
        final number = payload.substring('dial:'.length);
        // Always a call, whatever the link setting; otherwise the keypad.
        if (!_engine.callFromLink(number, oneTap: true)) {
          NativeBridge.instance.deliver('openRoute', {'route': payload});
        }
      default:
        await showWindow();
        if (payload != null && payload != 'ring') NativeBridge.instance.deliver('openRoute', {'route': payload});
    }
  }

  static String get _iconFile => p.join(p.dirname(Platform.resolvedExecutable), 'data', 'medut.png');

  // ── Links and command lines ───────────────────────────────────────────────

  /// tel:/sip:/callto: links, a number, `--answer`, `--hangup`: from this
  /// launch's command line, or handed over by a second launch.
  Future<void> handleArgs(List<String> args) async {
    final r = LaunchRequest.parse(args);
    if (r.answer) return _engine.action('answer');
    if (r.hangup) {
      for (final c in _engine.calls.toList()) {
        await _engine.hangup(c, why: 'hang-up from the command line');
      }
      return;
    }
    if (!r.minimized || r.dial != null) await showWindow();
    final number = r.dial;
    if (number == null) return;
    // Calls, waiting for the account if it has to; otherwise ("One-tap calls
    // from links" off, a call already up) the keypad, to check and call.
    if (!_engine.callFromLink(number)) NativeBridge.instance.deliver('openRoute', {'route': 'dial:$number'});
  }

  // ── Start at login ────────────────────────────────────────────────────────

  Future<bool> get startsAtLogin => launchAtStartup.isEnabled();

  Future<void> setStartAtLogin(bool on) => on ? launchAtStartup.enable() : launchAtStartup.disable();

  // ── The tray ──────────────────────────────────────────────────────────────

  Timer? _trayTimer;

  /// Rebuilds the tray menu (the language changed).
  void refreshTray() {
    _lastMenu = '';
    _scheduleTray();
  }

  void _scheduleTray() {
    if (!_trayUp) return;
    _trayTimer?.cancel();
    _trayTimer = Timer(const Duration(milliseconds: 200), () => unawaited(_tray()));
  }

  String _lastIcon = '', _lastMenu = '';

  /// The icon (online, offline, in a call, missed calls), its tooltip and menu.
  Future<void> _tray() async {
    final rts = _engine.runtimes.values.where((r) => !r.probe).toList();
    final up = rts.where((r) => r.status == 'registered').length;
    final missed = await _db.missedSince(_settings.activitySeenAt);
    final inCall = _engine.calls.isNotEmpty;
    final dnd = _settings.effectiveStatus() == MyStatus.dnd;
    final icon = inCall
        ? 'call'
        : up == 0
            ? 'offline'
            : missed > 0
                ? 'missed'
                : 'online';
    final line = inCall
        ? 'trayInCall'.tr()
        : rts.isEmpty
            ? 'noAccount'.tr()
            : up == 0
                ? 'trayOffline'.tr()
                : 'keepAliveOn'.tr(namedArgs: {'n': '$up'});
    final tip = [
      'Medut',
      line,
      if (missed > 0) missed == 1 ? 'missedCall'.tr() : 'missedCalls'.tr(namedArgs: {'n': '$missed'}),
    ].join(' · ');
    if (icon != _lastIcon) {
      _lastIcon = icon;
      // Installed beside flutter_assets (linux/ and windows/ CMakeLists.txt).
      // The medut- prefix keeps the name out of icon themes: on Linux the
      // tray gets only the name, and KDE's Breeze has its own "online" and
      // "offline", which it showed in place of these.
      await trayManager.setIcon('../tray/medut-$icon.${Platform.isWindows ? 'ico' : 'png'}');
    }
    final key = '$tip|$dnd|$inCall';
    if (key == _lastMenu) return;
    _lastMenu = key;
    if (!Platform.isLinux) await trayManager.setToolTip(tip);
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'show', label: 'trayOpen'.tr()),
      MenuItem(label: line, disabled: true),
      if (missed > 0)
        MenuItem(key: 'missed', label: missed == 1 ? 'missedCall'.tr() : 'missedCalls'.tr(namedArgs: {'n': '$missed'})),
      MenuItem.separator(),
      if (inCall) MenuItem(key: 'hangup', label: 'trayHangUp'.tr()),
      MenuItem.checkbox(key: 'dnd', label: 'statusDnd'.tr(), checked: dnd),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'trayQuit'.tr()),
    ]));
  }

  @override
  void onTrayIconMouseDown() => unawaited(showWindow());

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(showWindow());
      case 'missed':
        unawaited(showWindow());
        NativeBridge.instance.deliver('openRoute', {'route': 'activity'});
      case 'hangup':
        for (final c in _engine.calls.toList()) {
          unawaited(_engine.hangup(c, why: 'hang-up from the tray'));
        }
      case 'dnd':
        _sip?.setMyStatus(_settings.status == MyStatus.dnd ? MyStatus.available : MyStatus.dnd);
      case 'quit':
        unawaited(quit());
    }
  }
}
