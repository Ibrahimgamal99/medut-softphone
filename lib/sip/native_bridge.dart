import 'dart:async';

import 'package:flutter/services.dart';

/// Handles what would go over the channel, in this isolate: the desktop
/// engine (lib/desktop/engine.dart), which has no native side.
typedef BridgeHost = Future<Object?> Function(String method, Object? args);

/// Dart side of the `medut/native` channel to the native engine
/// (NativeBridge.kt / MedutBridge.swift). On desktop the same calls go to a
/// [host] instead, and it answers through [deliver].
class NativeBridge {
  NativeBridge._() {
    _ch.setMethodCallHandler(_onCall);
  }

  static final NativeBridge instance = NativeBridge._();
  static const _ch = MethodChannel('medut/native');

  /// Set before anything uses the bridge (desktop main).
  BridgeHost? host;

  /// What native would send over the channel: `state`, `openRoute`,
  /// `historyChanged`, `notice`.
  void deliver(String method, [Object? args]) => _onCall(MethodCall(method, args));

  final _queueResults = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get queueResults => _queueResults.stream;

  final _states = StreamController<Map<String, dynamic>>.broadcast();
  final _routes = StreamController<String>.broadcast();
  final _history = StreamController<void>.broadcast();
  final _notices = StreamController<String>.broadcast();

  /// Registrations, calls and presence, on every change.
  Stream<Map<String, dynamic>> get states => _states.stream;

  /// A notification or the call screen asks for a Flutter flow (chat, Calls tab).
  Stream<String> get routes => _routes.stream;

  String? _pendingRoute;

  /// The route that came before anything listened, once.
  String? takePendingRoute() {
    final r = _pendingRoute;
    _pendingRoute = null;
    return r;
  }

  /// Native wrote a call or a message into the history database.
  Stream<void> get historyChanges => _history.stream;

  /// A short message for the user (a call or transfer that failed).
  Stream<String> get notices => _notices.stream;

  static Map<String, dynamic> _map(Object? v) => v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};

  Future<dynamic> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'queueResult':
        _queueResults.add(_map(call.arguments));
      case 'state':
        _states.add(_map(call.arguments));
      case 'openRoute':
        final route = _map(call.arguments)['route'] as String? ?? '';
        // Before the app's screens listen (opened cold by a link), it waits.
        if (_routes.hasListener) {
          _routes.add(route);
        } else {
          _pendingRoute = route;
        }
      case 'historyChanged':
        _history.add(null);
      case 'notice':
        _notices.add(_map(call.arguments)['text'] as String? ?? '');
    }
    return null;
  }

  Future<T?> _invoke<T>(String method, [Object? args]) async {
    final h = host;
    if (h != null) return await h(method, args) as T?;
    try {
      return await _ch.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null; // tests / desktop
    } on PlatformException {
      return null;
    }
  }

  /// Tells native Dart is listening; returns the current state, and native
  /// then flushes anything it queued.
  Future<Map<String, dynamic>?> ready() async {
    final r = await _invoke<Object?>('ready');
    return r == null ? null : _map(r);
  }

  /// The saved accounts, secrets included: null when native is not there (tests).
  Future<List<Map<String, dynamic>>?> getAccounts() async {
    final h = host;
    try {
      final r = h == null ? await _ch.invokeMethod<List<Object?>>('getAccounts')
          : await h('getAccounts', null) as List<Object?>?;
      if (h != null && r == null) throw StateError('Missing account list');
      return r?.map(_map).toList();
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> setAccounts(List<Map<String, dynamic>> accounts) async {
    final h = host;
    final args = {'accounts': accounts};
    try {
      return (h != null ? await h('setAccounts', args) : await _ch.invokeMethod<Object?>('setAccounts', args)) != false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setConfig(Map<String, Object?> config) async {
    final h = host;
    if (h != null) {
      await h('setConfig', config);
    } else {
      try {
        await _ch.invokeMethod<void>('setConfig', config);
      } on MissingPluginException {
        return;
      }
    }
  }

  /// {status, sipCode, error}; null when native is not there.
  Future<Map<String, dynamic>?> tryRegister(Map<String, dynamic> account, int timeoutMs) async {
    final r = await _invoke<Object?>('tryRegister', {'account': account, 'timeoutMs': timeoutMs});
    return r == null ? null : _map(r);
  }

  Future<void> cancelProbe(String id) => _invoke('cancelProbe', {'id': id});

  /// The network's DNS servers (Android), for the sign-in check's SRV lookup.
  Future<List<String>> dnsServers() async =>
      (await _invoke<List<Object?>>('dnsServers'))?.whereType<String>().toList() ?? const [];
  Future<void> retry(String id) => _invoke('retry', {'id': id});

  Future<void> dial(String number, {String? accountId, String? name}) =>
      _invoke('dial', {'number': number, 'accountId': accountId, 'name': name});

  /// Null when sent, else why not.
  Future<String?> sendMessage(String peer, String body, {String? accountId}) async {
    final h = host;
    final args = {'peer': peer, 'body': body, 'accountId': accountId};
    return h != null ? await h('sendMessage', args) as String? : await _ch.invokeMethod<String>('sendMessage', args);
  }

  Future<void> callerLabel(String id, String accountId, String number, String label) =>
      _invoke('callerLabel', {'id': id, 'accountId': accountId, 'number': number, 'label': label});

  Future<void> queueCodes(List<Map<String, String>> codes) => _invoke('queueCodes', {'codes': codes});
  Future<void> setPresenceTargets(List<String> targets) => _invoke('setPresenceTargets', {'targets': targets});

  /// {seq, lines, reset}: the lines of [kind] ('conn' | 'sip') after [since].
  Future<Map<String, dynamic>?> getLog(String kind, int since) async {
    final r = await _invoke<Object?>('getLog', {'kind': kind, 'since': since});
    return r == null ? null : _map(r);
  }

  /// The whole log file (both logs, redacted), oldest first.
  Future<String?> fullLog() => _invoke<String>('fullLog');

  /// Empties both logs and the file.
  Future<void> clearLog() => _invoke('clearLog');

  Future<void> openCallScreen() => _invoke('openCallScreen');

  /// Android: may the app draw over other apps (the call bubble)?
  Future<bool> canDrawOverlays() async => await _invoke<bool>('canDrawOverlays') ?? false;
  Future<void> openOverlaySettings() => _invoke('openOverlaySettings');

  /// A call-screen action from Flutter (the floating call card): toggleMute, hangup…
  Future<void> callAction(String name, [Map<String, Object?> args = const {}]) =>
      _invoke('callAction', {'name': name, 'args': args});
  Future<void> missedSeen() => _invoke('missedSeen');

  Future<bool> isBatteryExempt() async => await _invoke<bool>('isBatteryExempt') ?? true;
  Future<void> requestBatteryExemption() => _invoke('requestBatteryExemption');
  Future<bool> canUseFullScreenIntent() async => await _invoke<bool>('canUseFullScreenIntent') ?? true;
  Future<void> openFullScreenIntentSettings() => _invoke('openFullScreenIntentSettings');
}
