import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut/medut.dart' as sdk;
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/desktop/engine.dart';

class _History extends Fake implements LocalDb {
  final callRows = <CallRecord>[];
  final messageRows = <ChatMessage>[];

  @override
  Future<void> addCall(CallRecord r) async {
    callRows.add(r);
  }

  @override
  Future<void> addMessage(ChatMessage m) async {
    messageRows.add(m);
  }
}

class _Call extends Fake implements sdk.Call {
  _Call(this.id);
  @override
  final String id;
  bool refused = false;
  int hangups = 0;
  final audio = <String>[];

  @override
  Future<void> transfer(String uri) async {
    if (refused) throw StateError('Immediate failure');
  }

  @override
  Future<void> attendedTransfer(sdk.Call other) => transfer(other.id);

  @override
  Future<void> hangup() async {
    hangups++;
  }

  @override
  Future<void> hold() async {
    audio.add('hold');
  }

  @override
  Future<void> resume() async {
    audio.add('resume');
  }

  @override
  Future<void> mute({bool on = true}) async {
    audio.add('mute=$on');
  }
}

class _Line extends Fake implements sdk.Account {
  final sent = <String>[];

  @override
  Future<sdk.Call> call(String uri, {Map<String, String> headers = const {}}) async {
    throw StateError('Second call refused');
  }

  @override
  Future<void> sendMessage(String to, String body, {String contentType = 'text/plain'}) async {
    sent.add(to);
  }
}

void main() {
  late DesktopEngine engine;
  late StreamController<sdk.MedutEvent> events;
  late _Call sdkCall;
  late _Line line;
  late ActiveCall original;
  late _History history;

  void prepare() {
    events = StreamController<sdk.MedutEvent>(sync: true);
    history = _History();
    engine = DesktopEngine.forTesting(history, events.stream);
    const config = SipAccountConfig(id: 'A', name: 'Desk', user: '101', domain: 'pbx');
    line = _Line();
    final runtime = AccountRuntime(config, '')..account = line;
    engine.repo.raw.add(config.toJson());
    engine.runtimes[config.id] = runtime;
    sdkCall = _Call('a');
    original = ActiveCall('a', sdkCall, runtime, false, '201', '', Phase.active)
      ..peer = '201@pbx'
      ..answeredAt = DateTime.now();
    engine.calls.add(original);
    engine.focused = original;
  }

  void scenario(String name, WidgetTesterCallback run) {
    testWidgets(name, (tester) async {
      prepare();
      try {
        await run(tester);
      } finally {
        unawaited(events.close());
      }
    });
  }

  scenario('a delayed hang-up command for a departed call cannot end the current call', (tester) async {
    await engine.action('hangup', {'callId': 'departed'});
    await tester.pump(const Duration(seconds: 5));
    expect(sdkCall.hangups, 0);
    expect(engine.focused, same(original));
  });

  scenario('a rejected REFER never ends a healthy call after 21 seconds', (tester) async {
    sdkCall.refused = true;
    await engine.action('transferBlind', {'target': '202'});
    await tester.pump(const Duration(seconds: 21));
    expect(original.transferring, isFalse);
    expect(original.phase, Phase.active);
    expect(sdkCall.hangups, 0);
  });

  scenario('PBX refusal cancels the accepted transfer timeout', (tester) async {
    await engine.action('transferBlind', {'target': '202'});
    expect(original.transferring, isTrue);
    events.add(sdk.TransferFailedEvent(sdkCall, '403 Forbidden'));
    await tester.pump(const Duration(seconds: 21));
    expect(original.transferring, isFalse);
    expect(sdkCall.hangups, 0);
  });

  scenario('accepted but unanswered REFER retains the 20 second deadline', (tester) async {
    await engine.action('transferBlind', {'target': '202'});
    await tester.pump(const Duration(seconds: 19));
    expect(sdkCall.hangups, 0);
    await tester.pump(const Duration(seconds: 2));
    expect(sdkCall.hangups, 1);
  });

  scenario('failed consult setup restores focus and previous microphone state', (tester) async {
    await engine.action('transferWarm', {'target': '202'});
    expect(sdkCall.audio, ['hold', 'mute=true', 'resume', 'mute=false']);
    expect(engine.focused, original);
    expect(original.phase, Phase.active);
  });

  scenario('refused join preserves Back to caller and never sends a second transfer', (tester) async {
    original.phase = Phase.held;
    final other = _Call('b');
    final consult = ActiveCall('b', other, original.runtime, false, '202', '', Phase.active)..transferOf = original;
    engine.calls.add(consult);
    engine.focused = consult;
    sdkCall.refused = true;
    await engine.action('completeTransfer');
    await tester.pump(const Duration(seconds: 21));
    expect(engine.snapshot()['transfer'], isNotNull);
    expect(sdkCall.hangups, 0);
    expect(other.hangups, 0);
    await engine.action('cancelTransfer');
    expect(other.hangups, 1);
    events.add(sdk.CallStateEvent(other, sdk.CallState.ended, sdk.MedutError.ok, null));
    await tester.pump();
    expect(engine.focused, original);
    expect(original.phase, Phase.active);
  });

  scenario('cancel before answer uses the full destination and zero seconds', (tester) async {
    original.answeredAt = null;
    original.phase = Phase.outgoing;
    events.add(sdk.CallStateEvent(sdkCall, sdk.CallState.cancelled, sdk.MedutError.ok, null));
    await tester.pump();
    expect(history.callRows.single.result, CallResult.cancelled);
    expect(history.callRows.single.remoteUri, '201@pbx');
    expect(history.callRows.single.durationSec, 0);
  });

  scenario('an explicit unavailable line cannot fall through to A', (tester) async {
    expect(await engine.sendMessage('201@PBX2', 'hello', 'B'), isNotNull);
    expect(line.sent, isEmpty);
    expect(await engine.sendMessage('201@PBX2', 'hello', 'A'), isNull);
    expect(line.sent, ['201@pbx2']);
    expect(history.messageRows.single.peer, '201@pbx2');
    expect(history.messageRows.single.accountId, 'A');
  });
}
