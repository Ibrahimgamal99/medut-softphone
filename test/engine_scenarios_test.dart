import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/peer.dart';
import 'package:medut_phone/desktop/engine_policy.dart';

void main() {
  for (final row in File('test/fixtures/engine_scenarios.tsv').readAsLinesSync()) {
    if (row.isEmpty || row.startsWith('#')) continue;
    final [scenario, raw, expected] = row.split('\t');
    final p = raw.split(',');
    test('$scenario $raw', () {
      final actual = switch (scenario) {
        'transfer' => simulateTransfer(p[0], int.parse(p[1])),
        'history' => EnginePolicy.outcome(p[0] == 'incoming', p[1], p[2] == '1', p[3] == '1'),
        'account' => EnginePolicy.line(p[0] == '-' ? null : p[0], p[1], p[2].split('+')) ?? '-',
        'queue' => EnginePolicy.queueStatus(p[0] == 'registered', p[1]),
        'peer' => canonicalPeer(raw),
        _ => throw StateError(scenario),
      };
      expect(actual, expected);
    });
  }
}

String simulateTransfer(String event, int nowMs) {
  final transfer = TransferAttempt();
  final ticket = transfer.begin();
  if (event == 'lateAccept') transfer.cancel();
  if (event == 'error') {
    transfer.cancel();
  } else {
    transfer.accept(ticket);
  }
  if (event == 'refused') transfer.cancel();
  if (event == 'retryError') {
    transfer.begin();
    transfer.cancel();
  }
  if (nowMs >= TransferAttempt.timeoutMs && transfer.pending(ticket)) return 'expired';
  return transfer.waiting ? 'waiting' : 'active';
}
