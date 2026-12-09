import 'package:flutter/material.dart' show DateTimeRange;
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/features/history_filter.dart';

CallRecord _call(int day, CallDirection dir, {int hour = 12}) => CallRecord(
      accountId: 'a1',
      accountName: 'Office',
      number: '214',
      name: '',
      direction: dir,
      result: CallResult.answered,
      startedAt: DateTime(2026, 12, day, hour),
    );

void main() {
  final calls = [
    _call(9, CallDirection.incoming),
    _call(8, CallDirection.outgoing, hour: 23),
    _call(7, CallDirection.incoming, hour: 0),
    _call(6, CallDirection.outgoing),
  ];

  test('nothing chosen: everything, nothing counted', () {
    const f = HistoryFilter();
    expect(f.calls(calls), calls);
    expect(f.active, 0);
  });

  test('one direction', () {
    final f = const HistoryFilter().copyWith(direction: () => CallDirection.outgoing);
    expect(f.calls(calls).map((c) => c.startedAt.day), [8, 6]);
    expect(f.active, 1);
    expect(f.copyWith(direction: () => null).active, 0);
  });

  test('days include both ends, whole days', () {
    final f = HistoryFilter(range: DateTimeRange(start: DateTime(2026, 12, 7), end: DateTime(2026, 12, 8)));
    expect(f.calls(calls).map((c) => c.startedAt.day), [8, 7]);
  });

  test('messages follow the direction and the days', () {
    final m = [
      ChatMessage(accountId: 'a1', peer: '214', body: 'hi', outgoing: true, at: DateTime(2026, 12, 9)),
      ChatMessage(accountId: 'a1', peer: '214', body: 'yo', outgoing: false, at: DateTime(2026, 12, 9)),
    ];
    expect(const HistoryFilter(direction: CallDirection.incoming).messages(m).single.body, 'yo');
  });

  test('older days than what is read ask for the next page', () {
    final f = HistoryFilter(range: DateTimeRange(start: DateTime(2026, 11, 1), end: DateTime(2026, 11, 30)));
    expect(f.needsOlder(calls, 4), isTrue); // a full page, all newer than the range
    expect(f.needsOlder(calls, 300), isFalse); // everything is read
    expect(const HistoryFilter().needsOlder(calls, 4), isFalse);
  });
}
