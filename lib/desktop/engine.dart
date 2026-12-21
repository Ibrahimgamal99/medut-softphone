import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:medut/medut.dart' as sdk;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/accounts.dart';
import '../core/bidi.dart';
import '../core/peer.dart';
import '../core/db.dart';
import '../sip/native_bridge.dart';
import '../sip/quality.dart';
import '../sip/recovery.dart';
import '../sip/sip_status.dart';
import '../sip/sip_service.dart' show SipService;
import 'account_manager.dart';
import 'account_repo.dart';
import 'engine_config.dart';
import 'engine_log.dart';
import 'engine_policy.dart';
import 'network_manager.dart';
import 'presence_manager.dart';
import 'recording_session.dart';
import 'ringer.dart';

part 'call_manager.dart';

enum Phase {
  incoming,
  outgoing,
  active,
  held;

  String get wire => name;
}

/// A configured account and its live SDK object.
class AccountRuntime {
  AccountRuntime(this.cfg, this.signature);
  SipAccountConfig cfg;
  final String signature;
  sdk.Account? account;
  StreamSubscription<sdk.MedutEvent>? sub;

  /// off | registering | registered | reconnecting | failed
  String status = 'registering';
  String error = '';
  int retryInMs = 0;
  int sipCode = 0;
  int mwiNew = 0, mwiOld = 0, mwiUrgent = 0;

  /// Registered by sign-in to see whether it works, not saved yet.
  bool probe = false;

  /// The reconnect ladder: its rung, and the step waiting to run.
  int rung = 0;
  Timer? escalation;
}

class ActiveCall {
  ActiveCall(this.id, this.call, this.runtime, this.incoming, this.number, this.name, this.phase);

  final String id;
  final sdk.Call call;
  AccountRuntime runtime;
  final bool incoming;
  String number, name;
  String peer = '';
  Phase phase;

  final createdAt = DateTime.now();
  DateTime? answeredAt;
  bool muted = false;

  /// The speaker silenced for this call (receive muted), the microphone untouched.
  bool speakerMuted = false;
  final recorder = RecordingSession();
  bool get recording => recorder.active;
  String get recordingPath => recorder.path;
  Future<void>? recordingChange;
  bool userDeclined = false;
  bool remoteRinging = false;
  sdk.MediaStats? stats;
  String crypto = '';

  /// Media path health: ok | reconnecting (network change, ICE restart) | weak (media stalled).
  String link = 'ok';

  /// Since when no audio has reached either side (the link not ok).
  DateTime? lostSince;
  Timer? lostCheck;

  /// SIP details, read while the call is up (they are gone once it ends).
  sdk.CallInfo? info;

  /// This computer hung up / declined (vs the other side or the network).
  bool endedLocally = false;

  /// What the stats ticks measured: the live grade, the weak-link run, the history's averages.
  final figures = CallFigures();

  /// The latest tick with audio in it: codec, network path and media address for the history.
  sdk.MediaStats? media;

  /// [link], or "weak" when the figures have been in the poor band for a while.
  String get linkNow => link == 'ok' && figures.weak ? 'weak' : link;
  Timer? autoAnswer;

  /// On the consult call of an attended transfer: the held call to hand over.
  ActiveCall? transferOf;
  ActiveCall? heldForSetup;

  /// On a call placed to follow the other side's transfer: the old leg.
  ActiveCall? replaces;

  final transfer = TransferAttempt();
  bool get transferring => transfer.waiting;
  Timer? backstop;

  /// A status feature code (DND on, queue log-in…): kept out of the history.
  bool featureCode = false;
  String codeKey = '';

  String get title => name.isNotEmpty ? name : number;
}

/// What the desktop shell does for the engine: the window, the tray and
/// notifications (lib/desktop/desktop_shell.dart).
class EngineHooks {
  /// A call is ringing ([on]) or no longer is: the pop-up and its notification.
  void Function(bool on) ringing = (_) {};

  /// Show the call screen (a call was placed or answered).
  void Function() showCall = () {};

  /// The main window, with a Flutter route (`chat:<accountId>:<peer>`, `activity`).
  void Function(String route) openRoute = (_) {};

  void Function(int count, String latest, String title) missed = (_, _, _) {};
  void Function(String accountId, String peer, String who, String body) message = (_, _, _, _) {};

  /// A call was hung up after a minute with no audio: offer to call back.
  void Function(String who, String number, String title) callLost = (_, _, _) {};

  /// The tray: how many accounts are up, and whether a call is on.
  void Function(int registered, int total, bool inCall) status = (_, _, _) {};

  /// Whether the user is looking at the main window.
  bool Function() foreground = () => true;
}

/// The desktop phone: drives Medut-SDK over dart:ffi for every account,
/// call, transfer, recording and message — PhoneEngine.kt and .swift for
/// Linux and Windows, behind the same `medut/native` surface ([handle]), so
/// SipService and the tabs work unchanged. Keep the three engines the same.
///
/// Everything runs on the UI isolate: the FFI backend delivers SDK events
/// there.
class DesktopEngine {
  DesktopEngine._();

  @visibleForTesting
  DesktopEngine.forTesting(LocalDb db, Stream<sdk.MedutEvent> events) {
    _db = db;
    events.listen(_onEvent);
  }

  static final instance = DesktopEngine._();

  final hooks = EngineHooks();
  final repo = DesktopAccountRepo();
  late LocalDb _db;

  EngineConfig config = const EngineConfig({});
  sdk.Medut? _sdk;
  bool get sdkUp => _sdk != null;
  bool _started = false;

  final runtimes = <String, AccountRuntime>{};
  final _manager = CallManager();
  List<ActiveCall> get calls => _manager.calls;
  ActiveCall? get focused => _manager.focused;
  set focused(ActiveCall? value) => _manager.focused = value;
  final presence = <String, String>{};
  final _subscriptions = PresenceManager();

  /// A name for [number] from the Team list or the address book ('' when none); set by main.
  String Function(String number) nameFor = (_) => '';

  /// The call screen's snapshot (CallState.kt): rebuilt on every change.
  final snapshotNotifier = ValueNotifier<Map<String, Object?>>(const {'phase': 'idle'});

  /// Feature codes waiting to be dialed: (account id, code key, code).
  final _codeQueue = <(String, String, String, DateTime)>[];
  ActiveCall? _codeCall;
  bool _dialingCode = false;

  /// Sign-in tries waiting for their registration to settle.
  final _probeWaiters = <String, void Function()>{};

  Timer? _statusTick;
  late final _accounts = AccountManager(_applyAccounts);
  final _network = NetworkManager();

  // ── Start-up ──────────────────────────────────────────────────────────────

  Future<void> start(LocalDb db, {required EngineConfig initialConfig}) async {
    if (_started) return;
    _started = true;
    config = initialConfig;
    _db = db;
    NativeBridge.instance.host = handle;
    try {
      EngineLog.init((await getApplicationSupportDirectory()).path);
    } catch (_) {} // tests: no folder
    try {
      await repo.load();
    } catch (_) {
      // getAccounts retries the keyring read and reports any error to Flutter.
      EngineLog.conn('Could not read the account store');
    }
    try {
      final s = await sdk.Medut.start(config: medutConfig(), libPath: libraryPath());
      _sdk = s;
      s.events.listen(_onEvent);
      // On a network change, move calls to the new path (re-INVITE) and
      // never hang up because the move failed.
      unawaited(_quiet(() => s.networkSetHandoverPolicy(true, false)));
      await _applyAudioPrefs();
    } catch (e) {
      EngineLog.conn('SDK failed to start: $e');
      debugPrint('Medut SDK failed to start: $e');
    }
    await _accounts.apply();
    _statusTick = Timer.periodic(const Duration(minutes: 1), (_) => _publishStatus()); // office hours
  }

  /// medut.so in the bundle's lib/ (Linux), medut.dll beside the .exe
  /// (Windows): where Flutter puts the medut plugin's prebuilt core.
  static String libraryPath() {
    final dir = p.dirname(Platform.resolvedExecutable);
    return Platform.isWindows ? p.join(dir, 'medut.dll') : p.join(dir, 'lib', 'medut.so');
  }

  /// Unregisters everything and stops the stack (Quit).
  Future<void> shutdown() async {
    _statusTick?.cancel();
    _accounts.dispose();
    await DesktopRinger.stop();
    for (final c in calls.toList()) {
      await _quiet(() => c.call.hangup());
    }
    for (final id in runtimes.keys.toList()) {
      await _destroy(id);
    }
    await _quiet(() async => _sdk?.shutdown());
    _sdk = null;
  }

  // Desktop tuning: SipService._medutConfig on a wired or Wi-Fi computer.
  sdk.MedutConfig medutConfig() => sdk.MedutConfig(
        userAgent: 'Medut/$appVersion (${Platform.operatingSystem})',
        iceGatheringTimeoutMs: 800,
        statsIntervalMs: 2000,
        mediaStallMs: 3000,
        mosAlertThreshold: 3.5,
        // DSCP EF for media, CS3 for signalling.
        dscpRtp: 46,
        dscpSip: 26,
        opus: const sdk.OpusConfig(fec: true, dtx: true),
        opusExpectedLossPct: 10,
        // Fail a dead INVITE in 10 s, not RFC 3261's 32 s.
        sipTimerBMs: 10000,
        regExpires: config.regExpires,
        keepaliveIntervalMs: config.keepaliveSec * 1000,
        logLevel: config.debugLogging ? 2 : 1,
        traceSip: config.traceSip,
        aecMode: sdk.AecMode.values[config.aecMode.clamp(0, 2)],
        noiseSuppression: config.noiseSuppression,
        autoGainControl: config.autoGain,
      );

  /// pubspec's version, set by main from the build.
  static String appVersion = '1';

  Future<void> _applyAudioPrefs() async {
    final s = _sdk;
    if (s == null) return;
    await _quiet(() async {
      await s.setAecMode(sdk.AecMode.values[config.aecMode.clamp(0, 2)]);
      await s.setNs(config.noiseSuppression);
      await s.setAgc(config.autoGain);
      await s.setMicGainDb(config.micGain);
      await s.setSpeakerGainDb(config.speakerGain);
      await s.setJitterBufferType(sdk.JitterBufferType.adaptive);
      switch (config.jitterMode) {
        case 'low':
          await s.setJitterBuffer(20, 150);
        case 'robust':
          await s.setJitterBuffer(60, 500);
      }
    });
    await applyDevices();
  }

  /// The microphone and speaker Settings picked ('' = the system default).
  Future<void> applyDevices() async {
    final s = _sdk;
    if (s == null) return;
    await _quiet(() => s.setInputDevice(config.micDevice.isEmpty ? null : config.micDevice));
    await _quiet(() => s.setOutputDevice(config.speakerDevice.isEmpty ? null : config.speakerDevice));
  }

  /// The call screen's sliders, applied at once while they move (Settings
  /// keeps the value when they stop, and the next start applies it).
  Future<void> setGains({double? mic, double? speaker}) async {
    final s = _sdk;
    if (s == null) return;
    if (mic != null) await _quiet(() => s.setMicGainDb(mic.clamp(-20, 20).toDouble()));
    if (speaker != null) await _quiet(() => s.setSpeakerGainDb(speaker.clamp(-20, 20).toDouble()));
  }

  /// What the microphone sends and the speaker plays on the call in focus,
  /// dBov (0 = full scale, -127 = silent), for the call screen's meters;
  /// null without a call that has audio.
  Future<({double mic, double speaker})?> levels() async {
    final f = focused;
    if (f == null || f.phase != Phase.active) return null;
    final st = await _orElse<sdk.MediaStats?>(() => f.call.getStats(), null);
    if (st == null) return null;
    double v(double x) => x.isNaN ? -127 : x;
    return (mic: f.muted ? -127.0 : v(st.micLevelDbov), speaker: f.speakerMuted ? -127.0 : v(st.audioLevelDbov));
  }

  Future<List<sdk.AudioDevice>> inputDevices() async =>
      await _orElse(() async => await _sdk?.listInputDevices() ?? const <sdk.AudioDevice>[], const []);

  Future<List<sdk.AudioDevice>> outputDevices() async =>
      await _orElse(() async => await _sdk?.listOutputDevices() ?? const <sdk.AudioDevice>[], const []);

  // ── The medut/native surface (NativeBridge.kt) ────────────────────────────

  Future<Object?> handle(String method, Object? raw) async {
    final args = raw is Map ? Map<String, Object?>.from(raw) : const <String, Object?>{};
    switch (method) {
      case 'ready':
      case 'state':
        return state();
      case 'getAccounts':
        return repo.readPersisted();
      case 'setAccounts':
        await setAccounts([
          for (final a in args['accounts'] as List? ?? const []) Map<String, Object?>.from(a as Map),
        ]);
        return true;
      case 'setConfig':
        setConfig(args);
      case 'tryRegister':
        return tryRegister(
          Map<String, Object?>.from(args['account'] as Map? ?? const {}),
          Duration(milliseconds: (args['timeoutMs'] as num? ?? 8000).toInt()),
        );
      case 'cancelProbe':
        await cancelProbe(args['id'] as String? ?? '');
      case 'retry':
        await retryNow(args['id'] as String? ?? '');
      case 'dial':
        await dial(args['number'] as String? ?? '', args['accountId'] as String?, args['name'] as String?);
      case 'sendMessage':
        return sendMessage(args['peer'] as String? ?? '', args['body'] as String? ?? '', args['accountId'] as String?);
      case 'queueCodes':
        queueCodes([for (final c in args['codes'] as List? ?? const []) Map<String, Object?>.from(c as Map)]);
      case 'setPresenceTargets':
        _subscriptions.targets = [for (final t in args['targets'] as List? ?? const []) '$t'];
        await _syncSubscriptions();
      case 'callAction':
        await action(args['name'] as String? ?? '', Map<String, Object?>.from(args['args'] as Map? ?? const {}));
      case 'getLog':
        return EngineLog.read(args['kind'] as String? ?? 'conn', (args['since'] as num? ?? 0).toInt());
      case 'fullLog':
        return EngineLog.full();
      case 'clearLog':
        EngineLog.clear();
        pushState();
      case 'openCallScreen':
        if (calls.isNotEmpty) hooks.showCall();
      case 'missedSeen':
        break; // the tray badge follows the history
      case 'isBatteryExempt':
      case 'canUseFullScreenIntent':
      case 'canDrawOverlays':
        return true; // phone settings: nothing to ask on a computer
    }
    return null;
  }

  // ── Settings and accounts from Flutter ────────────────────────────────────

  void setConfig(Map<String, Object?> j) {
    config = EngineConfig(j);
    _publishStatus();
    unawaited(_applyAudioPrefs()); // the microphone and speaker too
    _accounts.schedule(); // ICE servers, relay and the codec order live on the accounts
    _push();
  }

  Future<void> setAccounts(List<Map<String, Object?>> list) async {
    await repo.replace(list);
    _accounts.schedule();
  }

  Future<void> _applyAccounts() async {
    if (!sdkUp) {
      pushState();
      return;
    }
    final wanted = {for (final a in repo.all.where((a) => a.enabled)) a.id: a};
    // A tried account that has been saved is an ordinary account from now on.
    for (final e in runtimes.entries) {
      if (e.value.probe && wanted.containsKey(e.key)) e.value.probe = false;
    }
    for (final id in runtimes.keys.toList()) {
      final rt = runtimes[id]!;
      if (!wanted.containsKey(id) && !rt.probe) {
        if (calls.any((c) => c.runtime.cfg.id == id)) {
          _accounts.defer(id);
        } else {
          await _destroy(id);
        }
      }
    }
    for (final c in wanted.values) {
      final rt = runtimes[c.id];
      if (rt == null || rt.signature != _signature(c)) {
        await _recreate(c);
      } else {
        rt.cfg = c;
      }
    }
    await _syncSubscriptions();
    pushState();
  }

  Future<void> _destroy(String id) async {
    final rt = runtimes.remove(id);
    if (rt == null) return;
    await rt.sub?.cancel();
    await _quiet(() async {
      await rt.account?.unregister();
      await rt.account?.destroy();
    });
    _subscriptions.forget(id);
  }

  Future<void> _recreate(SipAccountConfig c) async {
    if (calls.any((x) => x.runtime.cfg.id == c.id)) {
      _accounts.defer(c.id);
      return;
    }
    final wasProbe = runtimes[c.id]?.probe == true;
    await _destroy(c.id);
    final s = _sdk;
    if (s == null) return;
    final rt = AccountRuntime(c, _signature(c))..probe = wasProbe;
    runtimes[c.id] = rt;
    try {
      if (c.mediaEnc == 'sdes' && !const {'tls', 'wss'}.contains(c.transport)) {
        throw StateError('SDES requires TLS or WSS');
      }
      final acct = await s.createAccount(c.aor, c.password, config: _accountConfig(c));
      if (runtimes[c.id] != rt) {
        await _quiet(() => acct.destroy()); // replaced while it was being made
        return;
      }
      rt.account = acct;
      rt.sub = acct.events.listen((e) => _onAccountEvent(rt, e));
      for (final (k, v) in _headerPairs(c.headers)) {
        await acct.addHeader(k, v);
      }
      await acct.register();
    } catch (e) {
      rt
        ..status = 'failed'
        ..error = e is sdk.MedutException ? (e.message ?? e.code) : '$e';
    }
  }

  /// What the SDK account is built from: a change here re-creates it (and
  /// re-registers). Settings only the app reads are left out, so renaming an
  /// account does not drop its registration (AccountCfg.signature).
  String _signature(SipAccountConfig c) {
    final j = {...c.toJson(), 'password': c.password, 'turnPass': c.turnPass};
    for (final k in ['name', 'isDefault', 'voicemail', 'recordCalls', 'dialPrefix', 'plusReplace', 'pbx', 'codes']) {
      j.remove(k);
    }
    final ice = config.iceServers.map((s) => '${s.url}|${s.user}|${s.pass}').join(',');
    return '$j|$ice|${config.forceRelay}|${config.codecs}';
  }

  /// The app-wide codec order, except that a web link puts Opus first.
  List<String> _codecsFor(SipAccountConfig c) =>
      c.transport == 'ws' || c.transport == 'wss' ? ['opus', ...config.codecs.where((x) => x != 'opus')] : config.codecs;

  sdk.AccountConfig _accountConfig(SipAccountConfig c) {
    String? opt(String v) => v.trim().isEmpty ? null : v.trim();
    final web = c.transport == 'ws' || c.transport == 'wss';
    return sdk.AccountConfig(
      transport: switch (c.transport) {
        'tcp' => sdk.Transport.tcp,
        'tls' => sdk.Transport.tls,
        'ws' => sdk.Transport.ws,
        'wss' => sdk.Transport.wss,
        _ => sdk.Transport.udp,
      },
      serverUrl: web ? opt(c.serverUrl) : null,
      authUser: opt(c.authUser),
      displayName: opt(c.displayName),
      outboundProxy: opt(c.outboundProxy),
      mediaEnc: switch (c.mediaEnc) {
        'sdes' => sdk.MediaEncryption.sdes,
        'dtls' => sdk.MediaEncryption.dtlsSrtp,
        _ => sdk.MediaEncryption.none,
      },
      iceEnabled: c.ice,
      stunServer: opt(c.stun),
      turnServer: opt(c.turn),
      turnUser: opt(c.turnUser),
      turnPass: opt(c.turnPass),
      iceServers: config.iceServers,
      iceTransportPolicy: config.forceRelay ? sdk.IceTransportPolicy.relay : sdk.IceTransportPolicy.all,
      verifyTls: c.verifyTls,
      audioCodecs: _codecsFor(c),
      dtmfMode: switch (c.dtmf) {
        'info' => sdk.DtmfMode.sipInfo,
        'auto' => sdk.DtmfMode.auto,
        _ => sdk.DtmfMode.rfc4733,
      },
    );
  }

  /// "Name: value" lines of an account's custom headers.
  static List<(String, String)> _headerPairs(String headers) => [
        for (final line in headers.split('\n'))
          if (line.indexOf(':') case final i when i > 0) (line.substring(0, i).trim(), line.substring(i + 1).trim()),
      ];

  /// Registers [raw] without saving it, to see whether it works: sign-in tries
  /// TLS, TCP and UDP this way. A registration that succeeds keeps running,
  /// so saving the same config afterwards adopts it. Anything else is torn down.
  Future<Map<String, Object?>> tryRegister(Map<String, Object?> raw, Duration timeout) async {
    if (!sdkUp) return {'status': 'failed', 'sipCode': 0, 'error': 'SIP stack not running'};
    final c = DesktopAccountRepo.fromRaw(raw);
    _probeWaiters.remove(c.id)?.call();
    runtimes[c.id]?.probe = true;
    await _recreate(c);
    final rt = runtimes[c.id];
    if (rt == null) {
      await cancelProbe(c.id);
      return {'status': 'failed', 'sipCode': 0, 'error': ''};
    }
    rt.probe = true;
    final done = Completer<Map<String, Object?>>();
    late final Timer timer;
    void finish() {
      if (done.isCompleted) return;
      timer.cancel();
      _probeWaiters.remove(c.id);
      final status = runtimes[c.id] != rt ? 'off' : rt.status; // cancelled meanwhile
      if (status != 'registered') unawaited(cancelProbe(c.id));
      done.complete({'status': status, 'sipCode': rt.sipCode, 'error': rt.error});
    }

    timer = Timer(timeout, finish); // still trying: no answer on this transport
    _probeWaiters[c.id] = () {
      if (const {'registered', 'failed', 'reconnecting'}.contains(rt.status) || runtimes[c.id] != rt) finish();
    };
    _probeWaiters[c.id]?.call();
    return done.future;
  }

  /// Drops a tried account that was not saved (failed, or the user left).
  Future<void> cancelProbe(String id) async {
    final rt = runtimes[id];
    if (rt == null || !rt.probe || repo.byId(id) != null) return;
    await _destroy(id);
    _probeWaiters.remove(id)?.call();
    pushState();
  }

  // ── SDK events ────────────────────────────────────────────────────────────

  void _onAccountEvent(AccountRuntime rt, sdk.MedutEvent e) {
    if (runtimes[rt.cfg.id] != rt) return;
    switch (e) {
      case sdk.RegStateEvent():
        _onRegistration(rt, e);
      case sdk.MwiEvent():
        rt
          ..mwiNew = e.newVoice
          ..mwiOld = e.oldVoice
          ..mwiUrgent = e.newUrgent;
        pushState();
      case sdk.MessageEvent():
        unawaited(_onMessage(rt, e));
      case sdk.PresenceStateEvent():
        presence[userPart(e.targetUri)] = e.status.name;
        pushState();
      default:
    }
  }

  void _onEvent(sdk.MedutEvent e) {
    switch (e) {
      case sdk.IncomingCallEvent():
        unawaited(_onIncoming(e));
      case sdk.CallStateEvent():
        unawaited(_onCallState(e));
      case sdk.MediaStatsEvent():
        final ac = _manager.find(e.call);
        if (ac == null) return;
        final s = e.stats;
        ac.stats = s;
        final tick = QualityTick.of(
          packetsReceived: s.packetsReceived,
          mosRx: s.mosLqRx,
          mosTx: s.mosLq,
          jitterMs: s.jitterMs,
          txJitterMs: s.txJitterMs,
          lossPctRx: s.lossPctRx,
          lossPctTx: s.lossPct,
          packetsLostRx: s.packetsLostRx,
          rttMs: s.rttMs,
          fecRecovered: s.fecRecovered,
          plcConcealed: s.plcConcealed,
        );
        if (tick.audio) ac.media = s;
        ac.figures.add(tick, talking: ac.phase == Phase.active);
        _push();
      case sdk.SdpNegotiationEvent():
        _manager.find(e.call)?.crypto = e.negotiatedCrypto ?? '';
      case sdk.TransferRequestEvent():
        unawaited(_onTransferRequest(e));
      case sdk.TransferFailedEvent():
        _onTransferFailed(e);
      case sdk.NetworkEvent():
        EngineLog.conn('network ${e.stage.name}${e.localAddr.isNotEmpty ? ' ${e.localAddr}' : ''}');
        if (e.stage == sdk.NetworkStage.down) _dropCodes();
        // Online or not: the banner over the app.
        if (e.stage == sdk.NetworkStage.down || e.stage == sdk.NetworkStage.up) unawaited(_checkOnline());
        final ac = e.call == null ? null : _manager.find(e.call!);
        if (ac == null) return;
        final link = switch (e.stage) {
          sdk.NetworkStage.callMigrating || sdk.NetworkStage.callDeferred || sdk.NetworkStage.callIceStale => 'reconnecting',
          sdk.NetworkStage.callMigrated || sdk.NetworkStage.callMigrateAccepted => 'ok',
          sdk.NetworkStage.callMigrationFailed || sdk.NetworkStage.callIceFailed => 'weak',
          _ => ac.link,
        };
        _setLink(ac, link);
      case sdk.QualityAlertEvent():
        final ac = _manager.find(e.call);
        if (ac == null || e.issue != sdk.QualityIssue.mediaStall) return;
        _setLink(ac, e.recovering ? 'ok' : 'weak');
      case sdk.LogEvent():
        if (config.debugLogging) EngineLog.conn(e.message.trim());
      case sdk.SipTraceEvent():
        EngineLog.sip('${e.direction == sdk.MediaDirection.tx ? '→' : '←'} ${e.transport} ${e.remoteAddr}\n${e.rawMessage}');
      default:
    }
  }

  void _onRegistration(AccountRuntime rt, sdk.RegStateEvent e) {
    final was = rt.status;
    rt.status = switch (e.state) {
      sdk.RegState.registered => 'registered',
      sdk.RegState.registering => 'registering',
      sdk.RegState.reconnecting => 'reconnecting',
      sdk.RegState.failed => 'failed',
      _ => 'off',
    };
    rt
      ..error = e.errorStr ?? ''
      ..retryInMs = e.retryDelayMs;
    EngineLog.conn('${rt.cfg.label}: ${e.state.name}'
        '${rt.error.isNotEmpty ? ' — ${rt.error}' : ''}'
        '${e.retryDelayMs > 0 ? ' (retry ${e.retryDelayMs ~/ 1000}s)' : ''}');
    rt.sipCode = int.tryParse(RegExp(r'\b([3-6]\d\d)\b').firstMatch(rt.error)?.group(1) ?? '') ?? 0;
    switch (rt.status) {
      case 'registered' || 'off':
        rt.rung = 0;
        rt.escalation?.cancel();
        rt.escalation = null;
      case 'reconnecting' || 'failed':
        if (!escalates(rt.sipCode)) {
          rt.escalation?.cancel();
          rt.escalation = null;
        } else if (rt.escalation == null) {
          _armEscalation(rt);
        }
    }
    if (const {'failed', 'off', 'reconnecting'}.contains(rt.status)) _dropCodes(rt.cfg.id);
    // Each refresh reports "registered" again: publish and subscribe only on arrival.
    if (rt.status == 'registered' && was != 'registered') {
      _publishStatusFor(rt);
      unawaited(_syncSubscriptions());
    }
    _probeWaiters[rt.cfg.id]?.call();
    pushState();
  }

  // ── Connection recovery ───────────────────────────────────────────────────

  /// Retry now (the status pill, Accounts): "connecting" at once, and the
  /// ladder starts over, so the next reset is a full rung away.
  Future<void> retryNow(String id) async {
    final rt = runtimes[id];
    if (rt == null) return;
    if (rt.status != 'registered') {
      rt
        ..status = 'registering'
        ..rung = 0;
      rt.escalation?.cancel();
      rt.escalation = null;
      // A refused password gets this one try, not the ladder.
      if (escalates(rt.sipCode)) _armEscalation(rt);
      pushState();
    }
    await _quiet(() async => rt.account?.retryNow());
  }

  /// The reconnect ladder's next step for [rt] (reconnectLadder).
  void _armEscalation(AccountRuntime rt) {
    final delay = rungDelay(rt.rung);
    rt.escalation = Timer(delay, () async {
      rt.escalation = null;
      if (runtimes[rt.cfg.id] != rt || rt.status == 'registered' || rt.status == 'off') return;
      // The server answered meanwhile, and refused the account: resetting
      // again only sends the same credentials, and a PBX may lock it out.
      if (!escalates(rt.sipCode)) return;
      EngineLog.conn('${rt.cfg.label}: still not registered after ${delay.inSeconds}s');
      // A reset drops every connection: with a call up, only this account retries.
      if (calls.isNotEmpty || !await _flushConnections('reconnect ladder')) {
        await _quiet(() async => rt.account?.retryNow());
      }
      rt.rung++;
      if (runtimes[rt.cfg.id] == rt && rt.escalation == null) _armEscalation(rt);
    });
  }

  Future<bool> _flushConnections(String why) async {
    final s = _sdk;
    if (s == null) return false;
    return _network.flush(() async {
      EngineLog.conn('resetting the connections: $why');
      await s.networkChanged();
    });
  }

  bool get online => _network.online;

  Future<void> _checkOnline() async {
    if (await _network.check(() => _orElse(() async => await _sdk?.networkIsUp() ?? true, true))) pushState();
  }

  /// The link of [ac] changed. While no audio flows the call says
  /// "Reconnecting… don't hang up"; after [lostGrace] of it the call is
  /// gone: it is hung up, and a call back is offered.
  void _setLink(ActiveCall ac, String link) {
    if (link == ac.link) return;
    ac.link = link;
    if (link == 'ok') {
      ac.lostSince = null;
      ac.lostCheck?.cancel();
      ac.lostCheck = null;
    } else if (ac.lostSince == null) {
      ac.lostSince = DateTime.now();
      _armLostCheck(ac, lostGrace);
    }
    _push();
  }

  /// Hangs [ac] up once it has been silent, and not on hold, for [lostGrace].
  /// On hold the silence is the hold's: the grace starts again, and runs out
  /// after the call resumes if audio still doesn't come.
  void _armLostCheck(ActiveCall ac, Duration delay) {
    ac.lostCheck = Timer(delay, () async {
      ac.lostCheck = null;
      if (!calls.contains(ac) || ac.link == 'ok') return;
      final now = DateTime.now();
      if (ac.phase != Phase.active) ac.lostSince = now;
      final since = ac.lostSince;
      if (since == null) return;
      if (!lostTooLong(since, now)) {
        _armLostCheck(ac, lostGrace - now.difference(since));
        return;
      }
      EngineLog.conn('call ${ac.id}: no audio for ${lostGrace.inSeconds}s, hanging up');
      await hangup(ac, why: 'no audio for ${lostGrace.inSeconds}s');
      _notice(config.label('callLost', 'The call with {name} dropped: the connection was lost.', {'name': ac.title}));
      hooks.callLost(ac.title, ac.number, config.label('callLostTitle', 'Call dropped'));
    });
  }

  Future<void> _onMessage(AccountRuntime rt, sdk.MessageEvent e) async {
    final peer = canonicalPeer(e.fromUri);
    await _db.addMessage(ChatMessage(accountId: rt.cfg.id, peer: peer, body: e.body, outgoing: false, at: DateTime.now()));
    if (!hooks.foreground()) {
      final who = nameFor(userPart(peer));
      hooks.message(rt.cfg.id, peer, who.isEmpty ? peer : who, e.body);
    }
    NativeBridge.instance.deliver('historyChanged');
  }

  // ── Presence and your status ──────────────────────────────────────────────

  void _publishStatus() {
    for (final rt in runtimes.values) {
      if (rt.status == 'registered') _publishStatusFor(rt);
    }
  }

  void _publishStatusFor(AccountRuntime rt) {
    final dnd = config.effectiveStatus() == 'dnd';
    unawaited(_quiet(() async => rt.account?.publishPresence(dnd ? sdk.PresenceStatus.closed : sdk.PresenceStatus.open)));
  }

  /// Follows the presence targets (lib/core/people.dart) on the default account.
  Future<void> _syncSubscriptions() async {
    final def = repo.defaultAccount;
    final rt = def == null ? null : runtimes[def.id];
    if (rt == null || rt.status != 'registered') return;
    await _subscriptions.sync(rt.cfg.id, (line, target, subscribe) async {
      final owner = runtimes[line];
      final account = owner?.account;
      if (owner == null || account == null) throw StateError('No presence account');
      final uri = uriFor(owner.cfg, target);
      if (subscribe) {
        await account.subscribePresence(uri);
        if (owner != runtimes[line]) throw StateError('Account replaced');
      } else {
        await account.unsubscribePresence(uri);
      }
    });
  }

  /// Status feature codes to dial, one after the other as ordinary calls, so
  /// each PBX announcement is heard. Each entry is {accountId, key, code}.
  void queueCodes(List<Map<String, Object?>> codes) {
    for (final c in codes) {
      final id = c['accountId'] as String?;
      final code = c['code'] as String?;
      if (id == null || code == null) continue;
      _codeQueue.add((id, c['key'] as String? ?? '', code, DateTime.now()));
    }
    _publishStatus();
    unawaited(_dialNextCode());
  }

  void _dropCodes([String? line]) {
    for (final (id, key, _, _) in _codeQueue) {
      if (line == null || id == line) _queueResult(id, key, 'failed');
    }
    _codeQueue.removeWhere((c) => line == null || c.$1 == line);
    final call = _codeCall;
    if (call != null && (line == null || call.runtime.cfg.id == line)) {
      _queueResult(call.runtime.cfg.id, call.codeKey, 'unknown');
    }
  }

  void _queueResult(String id, String key, String status) {
    NativeBridge.instance.deliver('queueResult', {'accountId': id, 'key': key, 'status': status});
  }

  /// Dials the next waiting feature code, once no call is up.
  Future<void> _dialNextCode() async {
    if (_dialingCode || _codeCall != null || _codeQueue.isEmpty || calls.isNotEmpty) return;
    final (id, key, code, queuedAt) = _codeQueue.removeAt(0);
    final fresh = DateTime.now().difference(queuedAt) < const Duration(seconds: 90);
    final connected = fresh && online && runtimes[id]?.status == 'registered';
    _dialingCode = true;
    final ac = connected ? await dial(code, id, config.label('code_$key', key), show: false) : null;
    _dialingCode = false;
    _queueResult(id, key, EnginePolicy.queueStatus(connected, ac == null ? 'rejected' : 'accepted'));
    if (ac == null) return _dialNextCode();
    ac.featureCode = true;
    ac.codeKey = key;
    _codeCall = ac;
    // The PBX hangs up after its announcement; if it does not, we do.
    ac.backstop = Timer(const Duration(seconds: 20), () {
      if (calls.contains(ac)) unawaited(hangup(ac, why: 'feature code still up after its announcement'));
    });
  }

  // ── Calls ─────────────────────────────────────────────────────────────────

  AccountRuntime? _runtimeOf(sdk.Account? a) {
    if (a == null) return null;
    for (final rt in runtimes.values) {
      if (rt.account?.id == a.id) return rt;
    }
    return null;
  }

  Future<String> _callIdOf(sdk.Call c) async {
    final id = (await _orElse(() async => (await c.info())?.callId, null)) ?? '';
    return id.isNotEmpty ? id : c.id;
  }

  /// Whether an incoming call is turned away, and with which SIP code: 480
  /// for an account we no longer have, 603 for a blocked number, 486 when two
  /// calls are already up or under Do not disturb (unless a favourite or a
  /// repeat caller gets through; one turned away by Do not disturb still
  /// shows as missed). Null lets it ring.
  Future<int?> _refusal(String peer, AccountRuntime? rt, String number, String shown) async {
    if (rt == null) return 480;
    if (config.blocked.contains(number)) {
      EngineLog.conn('blocked call from $number');
      return 603;
    }
    if (calls.length >= 2) return 486;
    if (config.effectiveStatus() == 'dnd' && !await _dndLetsThrough(number)) {
      final name = _nameOr(number, shown);
      await _db.addCall(CallRecord(
        accountId: rt.cfg.id,
        accountName: rt.cfg.label,
        number: number,
        name: name,
        direction: CallDirection.incoming,
        result: CallResult.missed,
        remoteUri: peer,
        startedAt: DateTime.now(),
      ));
      NativeBridge.instance.deliver('historyChanged');
      // Turned away, but still a call you missed: say so.
      await _notifyMissed(name.isEmpty ? number : name);
      return 486;
    }
    return null;
  }

  /// Under Do not disturb: a favourite or a repeat caller still rings.
  Future<bool> _dndLetsThrough(String number) async =>
      (config.letFavourites && config.favourites.any((f) => sameNumber(f, number))) ||
      (config.letRepeat && await _db.calledRecently(number));

  /// Our name for [number], else the caller's display name when it is more than the number.
  String _nameOr(String number, String shown) {
    final n = nameFor(number);
    if (n.isNotEmpty) return n;
    final s = shown.trim();
    return s == number ? '' : s;
  }

  Future<void> _onIncoming(sdk.IncomingCallEvent e) async {
    final call = e.call;
    final rt = _runtimeOf(call.account);
    final number = userPart(canonicalPeer(e.fromUri));
    final shown = e.displayName ?? '';
    final code = await _refusal(canonicalPeer(e.fromUri), rt, number, shown);
    if (code != null) {
      await _quiet(() => call.reject(
            statusCode: code,
            reason: switch (code) { 603 => 'Decline', 480 => 'Temporarily Unavailable', _ => 'Busy Here' },
          ));
      return;
    }
    final ac = ActiveCall(await _callIdOf(call), call, rt!, true, number, _nameOr(number, shown), Phase.incoming);
    ac.peer = canonicalPeer(e.fromUri);
    if (call.state.isTerminal) return; // the caller gave up while we looked
    calls.add(ac);
    // A second call while talking is "call waiting": the live one stays in front.
    focused ??= ac;
    _syncRinging();
    _push();
    pushState();
    _armAutoAnswer(ac);
  }

  /// Auto-answer (not over another call). It still rings, so it can be declined.
  void _armAutoAnswer(ActiveCall ac) {
    if (!config.autoAnswer || focused != ac) return;
    ac.autoAnswer = Timer(Duration(seconds: config.autoAnswerDelay), () {
      if (ac.phase == Phase.incoming && calls.contains(ac)) unawaited(answer(ac));
    });
  }

  /// The ringtone and the pop-up while a call rings; the ringback while the
  /// call in front is ringing at the far end. A call ringing over a live one
  /// (call waiting) beeps in the call's own output instead: a headset may be
  /// on, and the call is still going.
  void _syncRinging() {
    final ringing = calls.any((c) => c.phase == Phase.incoming);
    final waiting = _manager.waiting != null;
    final f = focused;
    final back = !ringing && f != null && !f.incoming && f.phase == Phase.outgoing && f.remoteRinging && config.ringback;
    if (waiting) {
      if (_sound != 'wait') unawaited(DesktopRinger.waitingTone(device: config.speakerDevice));
      _sound = 'wait';
    } else if (ringing) {
      if (_sound != 'ring') unawaited(DesktopRinger.ring(config.ringtone, device: config.ringDevice));
      _sound = 'ring';
    } else if (back) {
      if (_sound != 'back') unawaited(DesktopRinger.ringback(device: config.speakerDevice));
      _sound = 'back';
    } else if (_sound != null) {
      unawaited(DesktopRinger.stop());
      _sound = null;
    }
    if (ringing != _ringShown) {
      _ringShown = ringing;
      hooks.ringing(ringing);
    }
  }

  String? _sound;
  bool _ringShown = false;

  Future<void> _onCallState(sdk.CallStateEvent e) async {
    final ac = _manager.find(e.call);
    if (ac == null) return;
    switch (e.state) {
      // "180 Ringing": the far end rings. "183 Session Progress" is early
      // media: still "Calling…", no ringback over it; a 180 may follow.
      case sdk.CallState.ringing:
        if (farEndRinging(e.reason)) ac.remoteRinging = true;
      case sdk.CallState.established:
        // Answered from somewhere else: the call on screen follows.
        if (focused != ac && focused?.phase != Phase.active && ac.phase == Phase.incoming) focused = ac;
        final first = ac.answeredAt == null;
        ac.heldForSetup = null;
        if (first) ac.answeredAt = DateTime.now();
        ac.phase = Phase.active;
        ac.info = await _orElse(() => ac.call.info(), null) ?? ac.info;
        if (!calls.contains(ac)) return;
        // We followed a transfer and the new party answered: the old leg goes.
        final old = ac.replaces;
        ac.replaces = null;
        if (old != null && calls.contains(old)) await hangup(old, why: 'replaced by the transferred call');
        if (first && config.recordingMode == 'always' && ac.runtime.cfg.recordCalls && !ac.recording) {
          await _toggleRecord(ac);
        }
      case sdk.CallState.held:
        ac.phase = Phase.held;
      case sdk.CallState.ended || sdk.CallState.cancelled || sdk.CallState.failed:
        if (e.endedLocally) ac.endedLocally = true;
        await _finish(ac, e.state == sdk.CallState.failed, e.reason, e.state);
        return;
      default:
    }
    _syncRinging();
    _push();
    pushState();
  }

  Future<void> _finish(ActiveCall ac, bool failed, String? reason, sdk.CallState state) async {
    if (!_manager.release(ac)) return;
    final lineId = ac.runtime.cfg.id;
    _accounts.released(lineId, stillInUse: calls.any((c) => c.runtime.cfg.id == lineId));
    ac.autoAnswer?.cancel();
    ac.transfer.cancel();
    ac.backstop?.cancel();
    // Ended by the other side while recording: the SDK has already closed
    // the file but left its WAV header saying "no audio".
    await ac.recordingChange;
    if (ac.recording) await _toggleRecord(ac, remoteEnd: true);
    for (final c in calls) {
      if (c.transferOf == ac) c.transferOf = null;
      if (c.replaces == ac) c.replaces = null;
    }
    // The person we were consulting hung up, declined or never answered:
    // the caller waiting on hold comes back rather than being left there.
    final waiting = ac.transferOf ?? ac.heldForSetup;
    if (waiting != null && calls.contains(waiting) && !waiting.transferring && waiting.phase == Phase.held) {
      await _resume(waiting);
    }
    _syncRinging();

    if (_codeCall == ac) _codeCall = null;
    // A feature code waiting for the line, or the next one in a row.
    if (calls.isEmpty && _codeQueue.isNotEmpty) {
      Timer(const Duration(milliseconds: 800), () => unawaited(_dialNextCode()));
    }
    if (ac.featureCode) {
      _queueResult(lineId, ac.codeKey, EnginePolicy.queueStatus(online, failed ? 'rejected' : 'ended'));
      _push();
      pushState();
      return;
    }

    final answered = ac.answeredAt != null;
    final result = CallResult.values.byName(
      EnginePolicy.outcome(ac.incoming, state.name, answered, ac.userDeclined || ac.endedLocally),
    );
    // Figures only from ticks that measured something, the media path only
    // if audio ever arrived: a call that never connected keeps none.
    final q = ac.figures;
    final m = ac.media;
    final info = ac.info;
    final now = DateTime.now();
    final sipCode = (info != null && info.sipStatus > 0)
        ? info.sipStatus
        : int.tryParse(RegExp(r'\b([3-6]\d\d)\b').firstMatch(reason ?? '')?.group(1) ?? '');
    final cfg = ac.runtime.cfg;
    await _db.addCall(CallRecord(
      accountId: cfg.id,
      accountName: cfg.label,
      number: ac.number,
      name: ac.name,
      direction: ac.incoming ? CallDirection.incoming : CallDirection.outgoing,
      result: result,
      startedAt: ac.createdAt,
      answeredAt: ac.answeredAt,
      endedAt: now,
      durationSec: answered ? now.difference(ac.answeredAt!).inSeconds : 0,
      // mos / mosMin: what you heard; mosRx: what the other side heard.
      mos: q.mos,
      mosMin: q.mosMin,
      mosRx: q.mosThem,
      packetsLost: m?.packetsLostRx,
      codec: m?.codec ?? '',
      icePath: m == null ? '' : '${m.iceLocalType.name} → ${m.iceRemoteType.name}',
      remoteMedia: m?.remoteAddr ?? '',
      encryption: m == null
          ? ''
          : (ac.crypto.isNotEmpty ? ac.crypto : (cfg.mediaEnc == 'none' ? 'none' : cfg.mediaEnc)),
      callId: (info?.callId.isNotEmpty ?? false) ? info!.callId : ac.id,
      remoteUri: (info?.peerUri.contains('@') ?? false) ? info!.peerUri : ac.peer,
      localUri: info?.localUri ?? '',
      setupMs: (info?.setupDuration.inMilliseconds ?? 0) > 0 ? info!.setupDuration.inMilliseconds : null,
      endReason: (reason ?? '').isNotEmpty ? reason! : state.name,
      sipCode: sipCode,
      endedBy: ac.endedLocally || ac.userDeclined ? 'local' : 'remote',
      rttMs: q.rttMs,
      jitterMs: q.jitterMs,
      lossPct: q.lossPct,
      transport: cfg.transport.toUpperCase(),
      recordingPath: ac.recordingPath,
      recordingSec: await SipService.wavSeconds(ac.recordingPath),
    ));
    NativeBridge.instance.deliver('historyChanged');
    if (result == CallResult.missed) await _notifyMissed(ac.title);
    if (failed && (reason ?? '').isNotEmpty) _notice(_failureText(ac, reason!, sipCode));
    _push();
    pushState();
  }

  /// Why a call didn't go through: an outgoing call that rang and then timed
  /// out was not answered; one turned away first was rejected, with its status.
  String _failureText(ActiveCall ac, String reason, int? code) {
    if (ac.incoming || ac.answeredAt != null || code == null) return reason;
    if (rangOut(ac.remoteRinging, code)) return config.label('callNoAnswer', 'No answer');
    final phrase = sipStatus(reason)?.$2 ?? reason.replaceFirst(RegExp('^\\s*$code\\b\\s*'), '');
    return config.label('callRejected', 'Call rejected ({reason})', {'reason': '$code $phrase'.trim()});
  }

  /// Answer the call waiting: the call you are on goes on hold (Swap brings
  /// it back), or with [endCurrent] is hung up first.
  Future<void> _acceptWaiting(bool endCurrent) async {
    final w = _manager.waiting;
    if (w == null) return;
    if (endCurrent) {
      for (final other in calls.toList()) {
        if (other != w) await hangup(other, why: 'end & answer');
      }
    }
    // The caller may have given up while the other call was ending.
    if (calls.contains(w)) await answer(w);
  }

  Future<void> _notifyMissed(String latest) async {
    final count = await _db.missedSince(config.activitySeenAt);
    if (count <= 0) return;
    hooks.missed(
      count,
      latest,
      count > 1 ? config.label('missedCalls', '{n} missed calls', {'n': '$count'}) : config.label('missedCall', 'Missed call'),
    );
  }

  // ── Actions from the call screen, the pop-up, the tray and Flutter ────────

  Future<void> action(String name, [Map<String, Object?> args = const {}]) async {
    final id = args['callId'] as String?;
    final explicit = id != null && id.isNotEmpty;
    final ac = explicit ? _manager.byId(id) : focused;
    if (explicit && ac == null) return;
    switch (name) {
      case 'answer':
        if (ac != null) await answer(ac);
      case 'decline':
        if (ac != null) await decline(ac, 603);
      case 'busy':
        if (ac != null) await decline(ac, 486);
      case 'hangup':
        if (ac != null) await hangup(ac);
      case 'mute' || 'unmute':
        if (ac != null) await _setMute(ac, name == 'mute');
      case 'toggleMute':
        if (ac != null) await _setMute(ac, !ac.muted);
      case 'muteSpeaker' || 'unmuteSpeaker':
        if (ac == null) return;
        await _quiet(() => ac.call.muteRx(on: name == 'muteSpeaker'));
        ac.speakerMuted = name == 'muteSpeaker';
        _push();
      case 'hold':
        if (ac != null) await _hold(ac);
      case 'unhold':
        if (ac != null) await _resume(ac);
      case 'record':
        if (ac != null) await _toggleRecord(ac);
      case 'dtmf':
        final d = args['digit'] as String? ?? '';
        if (ac != null && d.isNotEmpty) await _quiet(() => ac.call.sendDtmf(d[0]));
      case 'swap':
        final other = calls.where((c) => c != focused && c.phase != Phase.incoming).firstOrNull;
        if (other != null) await _resume(other);
      case 'answerWaiting':
        await _acceptWaiting(false);
      case 'acceptWaiting':
        await _acceptWaiting(args['endCurrent'] == true);
      case 'declineWaiting':
        final w = _manager.waiting;
        if (w != null) await decline(w, 486);
      case 'completeTransfer':
        await _completeTransfer();
      case 'cancelTransfer':
        final consult = calls.where((c) => c.transferOf != null).firstOrNull;
        if (consult != null) {
          await _rollbackTransfer(consult.transferOf!);
          await hangup(consult, why: 'back to the caller');
        }
      case 'transferBlind':
        final target = (args['target'] as String? ?? '').trim();
        if (focused != null && target.isNotEmpty) await _refer(focused!, target);
      case 'transferWarm':
        final target = (args['target'] as String? ?? '').trim();
        final original = focused;
        if (original == null || target.isEmpty) return;
        (await dial(target, original.runtime.cfg.id, null))?.transferOf = original;
        _push();
      case 'addCall':
        final n = args['number'] as String?;
        if (n != null) await dial(n, focused?.runtime.cfg.id, null);
      case 'reply' || 'message':
        if (ac == null) return;
        if (name == 'reply') await decline(ac, 486);
        hooks.openRoute('chat:${ac.runtime.cfg.id}:${ac.peer.isEmpty ? ac.number : ac.peer}');
    }
  }

  Future<void> answer(ActiveCall ac) async {
    if (ac.phase != Phase.incoming) return;
    final previous = calls.where((c) => c != ac && c.phase == Phase.active && !c.endedLocally).firstOrNull;
    if (previous != null && !await _hold(previous)) return;
    focused = ac;
    ac.autoAnswer?.cancel();
    try {
      ac.heldForSetup = previous;
      await ac.call.answer();
    } catch (_) {
      ac.heldForSetup = null;
      if (previous != null && calls.contains(previous)) await _resume(previous);
      _notice(config.label('callFailed', 'Call failed'));
      return;
    }
    hooks.showCall();
    _push();
    pushState();
  }

  Future<void> decline(ActiveCall ac, [int code = 603]) async {
    ac.userDeclined = true;
    await _quiet(() => ac.call.reject(statusCode: code, reason: code == 486 ? 'Busy Here' : 'Decline'));
  }

  /// Ends [ac] from this side; [why] goes in the connection log, so every local end has a cause.
  Future<void> hangup(ActiveCall ac, {String why = 'hang-up button'}) async {
    EngineLog.conn('hanging up ${ac.id}: $why');
    ac.endedLocally = true;
    // Close the recording while the call still exists: once it has ended
    // the SDK has freed it.
    await ac.recordingChange;
    if (ac.recording) await _toggleRecord(ac);
    if (ac.phase == Phase.incoming) {
      await decline(ac);
    } else {
      await _quiet(() => ac.call.hangup());
    }
  }

  Future<void> _setMute(ActiveCall ac, bool on) async {
    // A held call stays silent; it gets this mute back when it resumes.
    if (ac.phase != Phase.held) await _quiet(() => ac.call.mute(on: on));
    ac.muted = on;
    _push();
    pushState(); // the floating call card shows it too
  }

  Future<bool> _hold(ActiveCall ac) async {
    if (ac.phase != Phase.active) return false;
    try {
      await ac.call.hold();
    } catch (_) {
      _notice(config.label('holdFailed', 'Could not change call hold'));
      return false;
    }
    if (!calls.contains(ac)) return false;
    await _quiet(() => ac.call.mute(on: true));
    ac.phase = Phase.held;
    _push();
    pushState();
    return true;
  }

  Future<void> _resume(ActiveCall ac) async {
    final previous = calls.where((c) => c != ac && c.phase == Phase.active).firstOrNull;
    if (previous != null && !await _hold(previous)) return;
    try {
      await ac.call.resume();
    } catch (_) {
      if (previous != null && calls.contains(previous)) await _resume(previous);
      _notice(config.label('holdFailed', 'Could not change call hold'));
      return;
    }
    await _quiet(() => ac.call.mute(on: ac.muted));
    ac.phase = Phase.active;
    focused = ac;
    _push();
    pushState();
  }

  Future<void> _toggleRecord(ActiveCall ac, {bool remoteEnd = false}) async {
    if (ac.recordingChange != null) return;
    if (!ac.recording && (config.recordingMode == 'off' || !calls.contains(ac))) return;
    final done = Completer<void>();
    ac.recordingChange = done.future;
    try {
      if (ac.recording) {
        if (!remoteEnd) await ac.call.recordStop();
        await ac.recorder.finish();
      } else {
        final dir = config.recordingDir.isNotEmpty ? config.recordingDir : p.join(Directory.systemTemp.path, 'medut');
        final path = p.join(dir, SipService.recordingName(ac.number, ac.name, DateTime.now()));
        await ac.recorder.start(path, (target) async { await ac.call.recordStart(target); });
      }
    } catch (_) {
      _notice(config.label('recordingFailed', 'Could not save the call recording'));
    } finally {
      ac.recordingChange = null;
      done.complete();
      _push();
    }
  }

  // ── Placing calls and transfers ───────────────────────────────────────────

  /// Which account places a call to [number]: the one asked for, a dial rule, the default.
  /// No account to use: none at all, or every one turned off (say which).
  String _noAccountText() {
    final all = repo.all;
    return all.isNotEmpty && !all.any((a) => a.enabled)
        ? config.label('accountsOff', 'Your account is turned off. Turn it on in Settings › Accounts.')
        : config.label('noAccount', 'Add a SIP account first');
  }

  AccountRuntime? _accountFor(String number, String? accountId) {
    final enabled = repo.all.where((a) => a.enabled && runtimes[a.id]?.probe == false).map((a) => a.id).toSet();
    final rule = config.dialRules.where((r) => r.matches(number) && enabled.contains(r.accountId)).firstOrNull;
    final id = EnginePolicy.line(accountId, rule?.accountId ?? repo.defaultAccount?.id, enabled);
    return runtimes[id];
  }

  /// Places a call; an active call is put on hold first ("Add call").
  Timer? _linkWait;
  static const _linkWaitFor = Duration(seconds: 15);

  /// Click-to-call (a `tel:` link, `medut tel:…`): with "One-tap calls from
  /// links" on, calls [target] once the account that would place the call is
  /// registered, waiting up to 15 s for it (opened at start-up, or while
  /// reconnecting: a failed account is retried at once). False when it will
  /// not call (setting off, no account, a call already up): the number goes
  /// in the keypad instead. A second link replaces the first one's wait; a
  /// call that comes in meanwhile ends it. [oneTap]: Call back on a dropped
  /// call's notice, a call whatever the setting. As PhoneEngine.callFromLink.
  bool callFromLink(String target, {bool oneTap = false}) {
    if (!(oneTap || config.linkOneTap) || target.isEmpty || calls.isNotEmpty || _accountFor(target, null) == null) return false;
    _linkWait?.cancel();
    final since = DateTime.now();
    void step() {
      final rt = _accountFor(target, null);
      if (calls.isNotEmpty || rt == null) {
        _linkWait = null; // Keep the original address for confirmation.
        NativeBridge.instance.deliver('openRoute', {'route': 'dial:$target'});
      } else if (rt.status == 'registered') {
        _linkWait = null;
        EngineLog.conn('click-to-call: calling $target');
        unawaited(dial(target, rt.cfg.id, null).then((c) {
          if (c == null) NativeBridge.instance.deliver('openRoute', {'route': 'dial:$target'});
        }));
      } else if (DateTime.now().difference(since) > _linkWaitFor) {
        _linkWait = null;
        EngineLog.conn('click-to-call: not registered after ${_linkWaitFor.inSeconds}s');
        if (!target.contains('@')) _notice(config.label('linkNotConnected', 'Not connected yet. The number is in the keypad.'));
        NativeBridge.instance.deliver('openRoute', {'route': 'dial:$target'});
      } else {
        _linkWait = Timer(const Duration(milliseconds: 250), step);
      }
    }

    final rt = _accountFor(target, null);
    if (rt != null && (rt.status == 'failed' || rt.status == 'reconnecting')) unawaited(retryNow(rt.cfg.id));
    step();
    return true;
  }

  Future<ActiveCall?> dial(String input, String? accountId, String? name, {bool show = true}) async {
    final rt = _accountFor(input, accountId);
    final acct = rt?.account;
    if (rt == null || acct == null) {
      _notice(_noAccountText());
      return null;
    }
    if (calls.length >= 2) {
      _notice(config.label('twoCallsMax', 'You can have two calls at once'));
      return null;
    }
    final previous = calls.where((c) => c.phase == Phase.active).firstOrNull;
    if (previous != null && !await _hold(previous)) return null;
    try {
      final call = await acct.call(uriFor(rt.cfg, input));
      final number = userPart(input);
      final ac = ActiveCall(await _callIdOf(call), call, rt, false, number, name ?? nameFor(number), Phase.outgoing)
        ..heldForSetup = previous
        ..peer = canonicalPeer(input);
      calls.add(ac);
      focused = ac;
      _push();
      pushState();
      if (show) hooks.showCall();
      return ac;
    } catch (e) {
      if (previous != null && calls.contains(previous) && previous.phase == Phase.held) await _resume(previous);
      _notice('${config.label('callFailed', "Couldn't place the call")}: ${e is sdk.MedutException ? e.message ?? e.code : e}');
      return null;
    }
  }

  /// Sends [ac]'s caller to [target] (REFER). The PBX ends our leg when it
  /// takes the call; a refusal comes back as TransferFailed and the call
  /// carries on. If neither happens, our leg is hung up after 20 s.
  Future<void> _refer(ActiveCall ac, String target) async {
    await _transfer(ac, () => ac.call.transfer(SipService.referUri(ac.runtime.cfg, target)));
  }

  Future<void> _transfer(ActiveCall ac, Future<void> Function() request) async {
    try {
      final accepted = await ac.transfer.send(request, () {
        if (calls.contains(ac)) unawaited(hangup(ac, why: 'transfer not confirmed in time'));
      });
      if (accepted) _push();
    } catch (e) {
      await _rollbackTransfer(ac);
      _notice('${config.label('transferFailed', 'Transfer failed')}: $e');
    }
  }

  Future<void> _rollbackTransfer(ActiveCall ac) async {
    ac.transfer.cancel();
    // A live consult stays available for Back to caller or another attempt.
    if (ac.phase == Phase.held && !calls.any((c) => c.transferOf == ac)) await _resume(ac);
    _push();
  }

  /// Joins the held caller to the person consulted (REFER with Replaces).
  /// Still ringing there: the caller is sent to that number instead, since a
  /// call nobody answered cannot be replaced.
  Future<void> _completeTransfer() async {
    final consult = calls.where((c) => c.transferOf != null).firstOrNull;
    final original = consult?.transferOf;
    if (consult == null || original == null) return;
    if (consult.phase == Phase.outgoing || consult.phase == Phase.incoming) {
      consult.heldForSetup = null;
      consult.transferOf = null; // its end must not take the caller off hold
      await hangup(consult, why: 'consulted party not answering; blind transfer instead');
      await _refer(original, consult.peer.isEmpty ? consult.number : consult.peer);
    } else {
      await _transfer(original, () => original.call.attendedTransfer(consult.call));
    }
  }

  Future<void> _onTransferRequest(sdk.TransferRequestEvent e) async {
    // The other side (or the PBX) moves us to another party: follow it, and
    // drop the old leg once the new one answers. The transferor waits for an
    // answer either way, so one we cannot follow is refused.
    if (e.autoFollowed) return;
    final old = _manager.find(e.call);
    final next = old == null ? null : await _orElse(() => e.call.transferAccept(), null);
    if (old == null || next == null) {
      await _quiet(() => e.call.transferReject());
      return;
    }
    final number = userPart(e.referToUri);
    final ac = ActiveCall(await _callIdOf(next), next, old.runtime, false, number, nameFor(number), Phase.outgoing)
      ..peer = canonicalPeer(e.referToUri)
      ..replaces = old;
    calls.add(ac);
    focused = ac;
    _push();
    pushState();
  }

  void _onTransferFailed(sdk.TransferFailedEvent e) {
    final ac = _manager.find(e.call) ?? calls.where((c) => c.transferring).singleOrNull;
    if (ac != null) unawaited(_rollbackTransfer(ac));
    final why = e.reason;
    _notice(config.label('transferFailed', 'Transfer failed') + (why.isEmpty ? '' : ': $why'));
  }

  Future<String?> sendMessage(String peer, String body, String? accountId) async {
    peer = canonicalPeer(peer);
    final rt = _accountFor(peer, accountId);
    final acct = rt?.account;
    if (rt == null || acct == null) return _noAccountText();
    try {
      await acct.sendMessage(uriFor(rt.cfg, peer), body);
      await _db.addMessage(ChatMessage(accountId: rt.cfg.id, peer: peer, body: body, outgoing: true, at: DateTime.now(), read: true));
      NativeBridge.instance.deliver('historyChanged');
      return null;
    } catch (e) {
      return e is sdk.MedutException ? (e.message ?? e.code) : '$e';
    }
  }

  // ── Names and numbers ─────────────────────────────────────────────────────

  static String userPart(String uri) => SipService.userPart(uri);
  static String uriFor(SipAccountConfig cfg, String input) => SipService.uriFor(cfg, input);

  /// The same number however it is written: the last nine digits (people.dart).
  static bool sameNumber(String a, String b) {
    if (a.contains('@') || b.contains('@')) return a.trim() == b.trim();
    String tail(String n) {
      final d = latinDigits(n).replaceAll(RegExp(r'\D'), '');
      return d.length > 9 ? d.substring(d.length - 9) : d;
    }

    final x = tail(a);
    return x.isNotEmpty && x == tail(b);
  }

  void _notice(String text) {
    if (text.isNotEmpty) NativeBridge.instance.deliver('notice', {'text': text});
  }

  // ── Snapshot for the call screen, state for Flutter ───────────────────────

  void _push() {
    snapshotNotifier.value = snapshot();
    _pushTray();
  }

  void _pushTray() {
    final total = runtimes.values.where((r) => !r.probe).length;
    final up = runtimes.values.where((r) => !r.probe && r.status == 'registered').length;
    hooks.status(up, total, calls.isNotEmpty);
  }

  static String _fmt(double v, [int d = 0]) => v.toStringAsFixed(d);

  /// A details row for a measured figure: "—" until measured, flagged past its target.
  static List<String> _figure(String label, double? v, int digits, String unit, double target) =>
      v == null ? [label, '—'] : [label, '${_fmt(v, digits)}$unit', if (v > target) '1'];

  /// English for the grade, until the translations arrive (Quality.wordFallback).
  static const _qualityWord = ['Checking…', 'Poor', 'Fair', 'Good', 'Excellent'];

  Map<String, Object?> snapshot() {
    final base = <String, Object?>{'dark': config.dark, 'rtl': config.rtl};
    final f = focused ?? calls.firstOrNull;
    if (f == null) return {...base, 'phase': 'idle'};
    final other = calls.where((c) => c != f).firstOrNull;
    final s = config.showCallQuality ? f.stats : null;
    final tick = s == null ? null : f.figures.last;
    final link = f.linkNow;
    var level = tick?.level ?? 0;
    if (link != 'ok') level = 1;
    final l = config;
    final w = _manager.waiting;
    // Call waiting: who is calling, and Decline / End & answer / Hold & answer.
    final waiting = w == null
        ? null
        : {
            'name': w.name,
            'number': w.number,
            'title': w.title,
            'text': l.label('callWaiting', 'Call waiting'),
            'decline': l.label('decline', 'Decline'),
            'endAnswer': l.label('endAndAnswer', 'End & answer'),
            'holdAnswer': l.label('holdAndAnswer', 'Hold & answer'),
          };
    // The other call, on hold (with how long it has been on), or the transfer to complete.
    final second = other == null || other == w || other.phase == Phase.incoming
        ? null
        : {
            'name': other.title,
            'text': '${other.title} · ${l.label('onHold', 'On hold')}',
            'label': f.transferOf == other ? l.label('complete', 'Complete') : l.label('swap', 'Swap'),
            'action': f.transferOf == other ? 'completeTransfer' : 'swap',
            'startedAt': other.answeredAt?.millisecondsSinceEpoch ?? 0,
          };
    // A warm transfer under way: who is being consulted and whether they answered.
    final consult = calls.where((c) => c.transferOf != null && calls.contains(c.transferOf)).firstOrNull;
    final transfer = consult == null
        ? null
        : () {
            final talking = consult.phase == Phase.active;
            return {
              'phase': talking ? 'talking' : 'calling',
              'status': talking
                  ? l.label('xferConnectedTo', 'Connected to {name}', {'name': consult.title})
                  : l.label('xferCalling', 'Calling {name}…', {'name': consult.title}),
              'hint': talking
                  ? l.label('xferHintTalking', 'Join & drop connects them and you leave the call.')
                  : l.label('xferHintCalling', "Your caller is on hold and can't hear this."),
              'join': l.label('xferJoin', 'Join & drop'),
              'back': l.label('xferBack', 'Back to caller'),
            };
          }();
    final status = f.transferring
        ? l.label('transferring', 'Transferring…')
        : switch (f.phase) {
            Phase.outgoing => f.remoteRinging ? l.label('ringing', 'Ringing') : l.label('calling', 'Calling…'),
            Phase.held => l.label('onHold', 'On hold'),
            _ => switch (link) {
                // No audio either way: the stack is working on it. Audio, but bad: poor.
                _ when f.link != 'ok' => l.label('reconnectingStay', "Reconnecting… don't hang up"),
                'weak' => l.label('poorConnection', 'Poor connection'),
                // Shown while recording, so it is never silent that a call is recorded.
                _ => f.recording ? l.label('recordingNow', 'This call is being recorded') : '',
              },
          };
    final cfg = f.runtime.cfg;
    return {
      ...base,
      'transfer': transfer,
      'phase': f.phase.wire,
      'ring': f.phase == Phase.incoming,
      'callId': f.id,
      'name': f.name,
      'number': f.number,
      'account': '${cfg.label} · ${cfg.user}',
      'accountId': cfg.id,
      'status': status,
      'link': link,
      'canRecord': config.recordingMode != 'off' || f.recording,
      'startedAt': f.answeredAt?.millisecondsSinceEpoch ?? 0,
      'outgoing': !f.incoming,
      'muted': f.muted,
      'speakerMuted': f.speakerMuted,
      'held': f.phase == Phase.held,
      'recording': f.recording,
      // No audio: the last scores are from before it went ("Poor 4.4"), so none.
      'mos': tick?.mos == null || f.link != 'ok' ? '' : _fmt(tick!.mos!, 1),
      'mosThem': tick?.mosThem == null || f.link != 'ok' ? '' : _fmt(tick!.mosThem!, 1),
      'encrypted': f.crypto.isNotEmpty,
      // 3-bar grade. "Checking…" until the first sample; a link in trouble is never better than poor.
      'qualityLevel': level,
      'qualityWord': config.showCallQuality && f.phase == Phase.active ? l.label(qualityWordKey(level), _qualityWord[level.clamp(0, 4)]) : '',
      'details': s == null
          ? const <List<String>>[]
          : [
              // A third cell "1" marks a figure past its target (shown in red).
              _figure(l.label('qJitter', 'Jitter'), tick?.jitterMs, 0, ' ms', qosJitterTargetMs),
              _figure(l.label('qLoss', 'Packet loss'), tick?.lossPct, 1, ' %', qosLossTargetPct),
              _figure(l.label('qRtt', 'Round trip'), tick?.rttMs, 0, ' ms', qosRttTargetMs),
              [l.label('qCodec', 'Codec'), '${codecLabel(s.codec)} ${s.codecClockRate ~/ 1000} kHz'],
              [l.label('qSrtp', 'Encryption'), f.crypto.isNotEmpty ? f.crypto : l.label('encNone', 'None')],
              [l.label('qIce', 'Network path'), s.iceLocalType.name],
              [l.label('qJbuf', 'Jitter buffer'), '${s.jitterBufferMs} ms'],
              [l.label('connection', 'Connection'), '${cfg.transport.toUpperCase()} · ${cfg.domain}'],
            ],
      'second': second,
      'waiting': waiting,
      // Hold and Transfer wait for the far end to answer.
      'answered': f.answeredAt != null,
      'calls': calls.length,
    };
  }

  bool _statePosted = false;

  /// Sends Flutter what its tabs show, once per event-loop turn at most.
  void pushState() {
    _pushTray();
    if (_statePosted) return;
    _statePosted = true;
    scheduleMicrotask(() {
      _statePosted = false;
      NativeBridge.instance.deliver('state', state());
    });
  }

  Map<String, Object?> state() => {
        'accounts': {
          for (final e in runtimes.entries)
            e.key: {
              'status': e.value.status,
              'error': e.value.error,
              'sipCode': e.value.sipCode,
              'retryInMs': e.value.retryInMs,
              'mwiNew': e.value.mwiNew,
              'mwiOld': e.value.mwiOld,
              'mwiUrgent': e.value.mwiUrgent,
              'probe': e.value.probe,
            },
        },
        'calls': [
          for (final c in calls)
            {
              'id': c.id,
              'accountId': c.runtime.cfg.id,
              'number': c.number,
              'name': c.name,
              'phase': c.phase.wire,
              'answeredAt': c.answeredAt?.millisecondsSinceEpoch ?? 0,
              'muted': c.muted,
            },
        ],
        'focused': focused?.id,
        'presence': Map<String, String>.of(presence),
        'version': _sdk?.version ?? '',
        // No network at all: the banner over the app.
        'online': online,
        'connSeq': EngineLog.seq('conn'),
        'sipSeq': EngineLog.seq('sip'),
      };

  // ── Helpers ───────────────────────────────────────────────────────────────

  /// Runs an SDK call whose failure only matters to the log.
  static Future<void> _quiet(Future<void> Function() f) async {
    try {
      await f();
    } catch (e) {
      debugPrint('medut: $e');
    }
  }

  static Future<T> _orElse<T>(Future<T> Function() f, T fallback) async {
    try {
      return await f();
    } catch (_) {
      return fallback;
    }
  }
}
