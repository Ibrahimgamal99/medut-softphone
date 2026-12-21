import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/desktop/account_manager.dart';
import 'package:medut_phone/desktop/engine_policy.dart';
import 'package:medut_phone/desktop/network_manager.dart';
import 'package:medut_phone/desktop/presence_manager.dart';

void main() {
  testWidgets('SDK refusal cannot arm or leave an earlier transfer timer', (tester) async {
    final transfer = TransferAttempt();
    var ended = false;
    void hangup() => ended = true;
    await transfer.send(() async {}, hangup);
    await expectLater(transfer.send(() async => throw StateError('refused'), hangup), throwsStateError);
    await tester.pump(const Duration(seconds: 21));
    expect(ended, isFalse);
    expect(transfer.waiting, isFalse);
    await transfer.send(() async {}, hangup);
    transfer.cancel();
    await tester.pump(const Duration(seconds: 21));
    expect(ended, isFalse);
    await transfer.send(() async {}, hangup);
    await tester.pump(const Duration(seconds: 21));
    expect(ended, isTrue);
  });

  testWidgets('only the last call on the edited line releases its latest setting', (tester) async {
    var enabled = true;
    final applied = <bool>[];
    final manager = AccountManager(() async {
      applied.add(enabled);
    });
    manager.defer('A');
    manager.released('B', stillInUse: false);
    manager.released('A', stillInUse: true);
    await tester.pump(const Duration(seconds: 1));
    expect(applied, isEmpty);
    enabled = false;
    manager.released('A', stillInUse: false);
    await tester.pump(const Duration(seconds: 1));
    expect(applied, [false]);
    manager.dispose();
  });

  test('old network checks cannot overwrite a later disconnection', () async {
    final network = NetworkManager();
    final old = Completer<bool>();
    final pending = network.check(() => old.future);
    await network.check(() async => false);
    old.complete(true);
    expect(await pending, isFalse);
    expect(network.online, isFalse);
  });

  test('presence changes follow a default-account change even for identical extensions', () async {
    final presence = PresenceManager()..targets = ['201'];
    final events = <String>[];
    Future<void> update(String id, String target, bool on) async {
      events.add('$id/$target/$on');
    }

    await Future.wait([presence.sync('A', update), presence.sync('B', update)]);
    expect(events, ['A/201/true', 'A/201/false', 'B/201/true']);
  });
}
