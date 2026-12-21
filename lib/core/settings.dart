import 'dart:convert';
import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'accounts.dart';
import 'bidi.dart';

/// Your status. Available: registered, so calls to your extension ring,
/// but out of the queues. Ready: in the queues as well. Do not disturb:
/// DND on and out of the queues.
enum MyStatus { available, ready, dnd }

/// A colleague whose presence the Team tab watches (SUBSCRIBE).
class Watched {
  const Watched({required this.name, required this.ext});
  final String name;
  final String ext;

  Map<String, dynamic> toJson() => {'name': name, 'ext': ext};
  factory Watched.fromJson(Map<String, dynamic> j) =>
      Watched(name: j['name'] as String? ?? '', ext: latinDigits(j['ext'] as String? ?? ''));
}

/// "Numbers matching [pattern] go out through [accountId]". The pattern uses
/// X for any digit, e.g. `0XXXXXXXXXX`, or a plain prefix like `1`.
class DialRule {
  const DialRule({required this.pattern, required this.accountId});
  final String pattern;
  final String accountId;

  bool matches(String number) {
    final pattern = latinDigits(this.pattern);
    final n = latinDigits(number).replaceAll(RegExp(r'[\s\-()]'), '');
    if (!pattern.contains('X')) return n.startsWith(pattern);
    if (n.length != pattern.length) return false;
    for (var i = 0; i < n.length; i++) {
      final p = pattern[i];
      if (p == 'X') {
        if (!RegExp(r'\d').hasMatch(n[i])) return false;
      } else if (p != n[i]) {
        return false;
      }
    }
    return true;
  }

  Map<String, dynamic> toJson() => {'pattern': latinDigits(pattern), 'accountId': accountId};
  factory DialRule.fromJson(Map<String, dynamic> j) =>
      DialRule(pattern: latinDigits(j['pattern'] as String? ?? ''), accountId: j['accountId'] as String? ?? '');
}

class AppSettings extends ChangeNotifier {
  AppSettings._(this._prefs);

  static Future<AppSettings> load() async {
    final settings = AppSettings._(await SharedPreferences.getInstance());
    await settings.loadServers();
    return settings;
  }

  final SharedPreferences _prefs;

  String _s(String k, String d) => _prefs.getString(k) ?? d;
  bool _b(String k, bool d) => _prefs.getBool(k) ?? d;
  int _i(String k, int d) => _prefs.getInt(k) ?? d;

  Future<void> _set(String k, Object v) async {
    switch (v) {
      case final bool b:
        await _prefs.setBool(k, b);
      case final int i:
        await _prefs.setInt(k, i);
      case final double d:
        await _prefs.setDouble(k, d);
      case final String s:
        await _prefs.setString(k, s);
    }
    notifyListeners();
  }

  // Appearance
  String get themeMode => _s('theme', 'system'); // system | light | dark
  set themeMode(String v) => _set('theme', v);

  // Reachability
  bool get keepAlive => _b('keepAlive', true);
  set keepAlive(bool v) => _set('keepAlive', v);

  // Your status
  MyStatus get status => switch (_s('status', 'available')) {
        'ready' => MyStatus.ready,
        'dnd' => MyStatus.dnd,
        _ => MyStatus.available, // and 'silent', which is gone
      };
  set status(MyStatus v) => _set('status', v.name);

  /// When the status was last picked (for the "Ready 12:03" timer).
  DateTime get statusSince => DateTime.fromMillisecondsSinceEpoch(_i('statusSince', 0));
  set statusSince(DateTime v) => _set('statusSince', v.millisecondsSinceEpoch);

  // Legacy queueIn was only the last attempted command. Never infer that
  // the exchange accepted it. Confirmations expire when the process stops.
  Set<String> get queueAttempts => {
    ...(jsonDecode(_s('queueIn', '[]')) as List).cast<String>(),
    ...(jsonDecode(_s('queueAttempts', '[]')) as List).cast<String>(),
  };
  Future<bool> rememberQueueAttempt(String id) async =>
      _prefs.setString('queueAttempts', jsonEncode({...queueAttempts, id}.toList()));
  final Set<String> queueIn = {};

  bool get officeHours => _b('officeHours', false);
  set officeHours(bool v) => _set('officeHours', v);
  List<int> get officeDays =>
      (_s('officeDays', '7,1,2,3,4')).split(',').where((e) => e.isNotEmpty).map(int.parse).toList();
  set officeDays(List<int> v) => _set('officeDays', v.join(','));
  String get officeStart => _s('officeStart', '09:00');
  set officeStart(String v) => _set('officeStart', v);
  String get officeEnd => _s('officeEnd', '17:00');
  set officeEnd(String v) => _set('officeEnd', v);
  bool get letFavourites => _b('letFavourites', true);
  set letFavourites(bool v) => _set('letFavourites', v);
  bool get letRepeat => _b('letRepeat', true);
  set letRepeat(bool v) => _set('letRepeat', v);

  /// The status in force now: Do not disturb outside office hours when that
  /// switch is on, otherwise the one the user picked.
  MyStatus effectiveStatus([DateTime? now]) {
    if (!officeHours) return status;
    final n = now ?? DateTime.now();
    int mins(String hhmm) {
      final p = hhmm.split(':');
      return int.parse(p[0]) * 60 + int.parse(p[1]);
    }

    final m = n.hour * 60 + n.minute;
    final start = mins(officeStart), end = mins(officeEnd);
    final weekday = n.weekday;
    final day = start > end && m < end ? (weekday + 5) % 7 + 1 : weekday;
    final inHours = start > end ? m >= start || m < end : m >= start && m < end;
    return officeDays.contains(day) && inHours ? status : MyStatus.dnd;
  }

  // Ringing
  /// system (the phone's own ringtone) | classic | soft | custom
  String get ringtoneId => _s('ringtone', 'system');
  set ringtoneId(String v) => _set('ringtone', v);
  String get customRingtonePath => _s('customRingtone', '');
  set customRingtonePath(String v) => _set('customRingtone', v);
  bool get vibrate => _b('vibrate', true);
  set vibrate(bool v) => _set('vibrate', v);
  bool get ringback => _b('ringback', true);
  set ringback(bool v) => _set('ringback', v);

  // Desktop: audio devices by the SDK's name ('' = the system default), and
  // whether closing the window keeps Medut running in the tray.
  String get micDevice => _s('micDevice', '');
  set micDevice(String v) => _set('micDevice', v);
  String get speakerDevice => _s('speakerDevice', '');
  set speakerDevice(String v) => _set('speakerDevice', v);

  /// The computer's call volume, dB added to the microphone and the speaker
  /// (-20..+20, 0 = unchanged), kept for the next call. The phones keep
  /// theirs in the native engine, whose call screen sets it.
  double get micGain => _prefs.getDouble('micGain') ?? 0;
  set micGain(double v) => _set('micGain', v.clamp(-20, 20).toDouble());
  double get speakerGain => _prefs.getDouble('speakerGain') ?? 0;
  set speakerGain(double v) => _set('speakerGain', v.clamp(-20, 20).toDouble());
  String get ringDevice => _s('ringDevice', '');
  set ringDevice(String v) => _set('ringDevice', v);
  bool get closeToTray => _b('closeToTray', true);
  set closeToTray(bool v) => _set('closeToTray', v);

  // Calls
  bool get autoAnswer => _b('autoAnswer', false);
  set autoAnswer(bool v) => _set('autoAnswer', v);
  int get autoAnswerDelay => _prefs.getInt('autoAnswerDelay') ?? 3;
  set autoAnswerDelay(int v) => _set('autoAnswerDelay', v);

  /// A number tapped in another app is called at once; off, it waits in the keypad.
  bool get linkOneTap => _b('linkOneTap', true);
  set linkOneTap(bool v) => _set('linkOneTap', v);

  /// Android: the call in a small card over other apps while Medut is not on screen.
  bool get callBubble => _b('callBubble', false);
  set callBubble(bool v) => _set('callBubble', v);
  bool get showCallQuality => _b('showCallQuality', true);
  set showCallQuality(bool v) => _set('showCallQuality', v);
  Set<String> get blocked => (jsonDecode(_s('blocked', '[]')) as List).cast<String>().map(dialDigits).toSet();
  set blocked(Set<String> v) => _set('blocked', jsonEncode(v.toList()));

  // Network (applies to every account)
  // Store the entire list as a single secure item. A replaced server and
  // its password cannot get out of sync, and deleting it leaves no orphan.
  static const _vault = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );
  static const _iceKey = 'medut.ice.v1';
  bool serversUnavailable = false;
  bool _savingServers = false;
  List<Map<String, String>> _servers = [];
  List<Map<String, String>> get iceServers => [for (final s in _servers) {...s}];

  Future<void> loadServers() async {
    try {
      final old = _prefs.getString('iceServers');
      final stored = _prefs.getBool('secureIce') == true || old != null ? await _vault.read(key: _iceKey) : null;
      if (stored == null && _prefs.getBool('secureIce') == true && old == null) {
        throw StateError('Unavailable server settings');
      }
      final list = [for (final item in jsonDecode(stored ?? old ?? '[]') as List)
        Map<String, String>.from(item as Map)];
      serversUnavailable = false;
      if (old != null) {
        if (!await saveServers(list)) throw StateError('Migration failed');
      } else {
        _servers = list;
      }
    } catch (_) {
      serversUnavailable = true;
    }
    notifyListeners();
  }

  Future<bool> saveServers(List<Map<String, String>> list) async {
    if (_savingServers || serversUnavailable) return false;
    _savingServers = true;
    try {
      final next = [for (final s in list)
        {...s, 'id': s['id'] ?? '${SipAccountConfig.newId()}-${list.indexOf(s)}'}];
      final raw = jsonEncode(next);
      await _vault.write(key: _iceKey, value: raw);
      if (await _vault.read(key: _iceKey) != raw) return false;
      if (!await _prefs.setBool('secureIce', true)) return false;
      if (_prefs.containsKey('iceServers') && !await _prefs.remove('iceServers')) return false;
      _servers = next;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      _savingServers = false;
    }
  }

  /// Media only through TURN (ICE relay policy): for networks that block P2P.
  bool get forceRelay => _b('forceRelay', false);
  set forceRelay(bool v) => _set('forceRelay', v);
  int get regExpires => _prefs.getInt('regExpires') ?? 300;
  set regExpires(int v) => _set('regExpires', v);
  int get keepaliveSec => _prefs.getInt('keepaliveSec') ?? 30;
  set keepaliveSec(int v) => _set('keepaliveSec', v);

  // Audio
  /// Codec order for every account, most preferred first; a codec left out is
  /// not offered. Accounts on a web link put Opus first
  /// ([SipAccountConfig.codecsFrom]).
  List<String> get codecs => (jsonDecode(_s('codecs', jsonEncode(kCodecs))) as List).cast<String>();
  set codecs(List<String> v) => _set('codecs', jsonEncode(v));
  /// auto (the stack's adaptive defaults) | low (20–150 ms) | robust (60–500 ms)
  String get jitterMode => _s('jitterMode', 'auto');
  set jitterMode(String v) => _set('jitterMode', v);
  int get aecMode => _prefs.getInt('aecMode') ?? 2; // 0 off, 1 suppressor, 2 webrtc
  set aecMode(int v) => _set('aecMode', v);
  bool get noiseSuppression => _b('ns', true);
  set noiseSuppression(bool v) => _set('ns', v);
  bool get autoGain => _b('agc', true);
  set autoGain(bool v) => _set('agc', v);

  /// off: no Record button · manual: the button · always: every call on an
  /// account with "Record calls" on starts recording once connected.
  String get recordingMode => _s('recordingMode', 'manual');
  set recordingMode(String v) => _set('recordingMode', v);

  /// shared (visible in the Files app) | private (inside the app) | custom
  String get recordingDir => _s('recordingDir', 'shared');
  set recordingDir(String v) => _set('recordingDir', v);
  String get recordingCustomDir => _s('recordingCustomDir', '');
  set recordingCustomDir(String v) => _set('recordingCustomDir', v);

  /// The speeds a recording plays at, and the one picked last.
  static const playbackSpeeds = [1.0, 1.25, 1.5, 2.0];
  double get playbackSpeed {
    final v = _prefs.getDouble('playbackSpeed') ?? 1;
    return playbackSpeeds.contains(v) ? v : 1;
  }

  set playbackSpeed(double v) => _set('playbackSpeed', v);

  /// Desktop: where the small call window was left on the screen.
  Offset? get miniWindowAt {
    final x = _prefs.getDouble('miniWindowX'), y = _prefs.getDouble('miniWindowY');
    return x == null || y == null ? null : Offset(x, y);
  }

  set miniWindowAt(Offset? v) {
    if (v == null) return;
    _prefs.setDouble('miniWindowX', v.dx);
    _prefs.setDouble('miniWindowY', v.dy);
  }

  /// Where the floating call card was left: 0..1 across and down the free
  /// space (top end by default, under the status bar).
  Offset get callCardAt => Offset(_prefs.getDouble('callCardX') ?? 1, _prefs.getDouble('callCardY') ?? 0);
  set callCardAt(Offset v) {
    _prefs.setDouble('callCardX', v.dx);
    _set('callCardY', v.dy);
  }

  // Diagnostics
  bool get globalHotkeys => _b('globalHotkeys', false);
  set globalHotkeys(bool v) => _set('globalHotkeys', v);

  bool get debugLogging => _b('debugLogging', false);
  set debugLogging(bool v) => _set('debugLogging', v);
  bool get traceSip => _b('traceSip', false);
  set traceSip(bool v) => _set('traceSip', v);

  // Team
  List<Watched> get watched => (jsonDecode(_s('watched', '[]')) as List)
      .map((e) => Watched.fromJson(e as Map<String, dynamic>))
      .toList();
  set watched(List<Watched> v) => _set('watched', jsonEncode(v.map((e) => e.toJson()).toList()));

  Set<String> get favourites => (jsonDecode(_s('favourites', '[]')) as List).cast<String>().map(dialDigits).toSet();
  set favourites(Set<String> v) => _set('favourites', jsonEncode(v.toList()));

  /// Extensions learned from calls that the user hid from Contacts.
  Set<String> get hiddenExts => (jsonDecode(_s('hiddenExts', '[]')) as List).cast<String>().map(dialDigits).toSet();
  set hiddenExts(Set<String> v) => _set('hiddenExts', jsonEncode(v.toList()));

  // Which account places a call
  List<DialRule> get dialRules => (jsonDecode(_s('dialRules', '[]')) as List)
      .map((e) => DialRule.fromJson(e as Map<String, dynamic>))
      .toList();
  set dialRules(List<DialRule> v) => _set('dialRules', jsonEncode(v.map((e) => e.toJson()).toList()));

  /// Missed calls after this count toward the Activity badge.
  final _openedAt = DateTime.now().millisecondsSinceEpoch;
  DateTime get activitySeenAt =>
      DateTime.fromMillisecondsSinceEpoch(_prefs.getInt('activitySeen') ?? _openedAt);
  set activitySeenAt(DateTime v) => _set('activitySeen', v.millisecondsSinceEpoch);

  bool get onboarded => _b('onboarded', false);
  set onboarded(bool v) => _set('onboarded', v);
}
