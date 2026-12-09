import 'package:flutter/material.dart' show DateTimeRange;

import '../core/db.dart';

/// The Calls tab's extra filters, behind its filter button: which way the
/// calls went, which days, and the order. Defaults show everything, newest
/// first; [active] is the number on the button's badge.
class HistoryFilter {
  const HistoryFilter({this.direction, this.range, this.oldestFirst = false});

  /// null: both ways.
  final CallDirection? direction;

  /// Whole days, both ends included; null: any time.
  final DateTimeRange? range;
  final bool oldestFirst;

  int get active => (direction != null ? 1 : 0) + (range != null ? 1 : 0) + (oldestFirst ? 1 : 0);

  HistoryFilter copyWith({CallDirection? Function()? direction, DateTimeRange? Function()? range, bool? oldestFirst}) =>
      HistoryFilter(
        direction: direction == null ? this.direction : direction(),
        range: range == null ? this.range : range(),
        oldestFirst: oldestFirst ?? this.oldestFirst,
      );

  /// The chosen days as times: from the first day's start ...
  DateTime? get from {
    final r = range;
    return r == null ? null : DateTime(r.start.year, r.start.month, r.start.day);
  }

  /// ... to the start of the day after the last.
  DateTime? get to {
    final r = range;
    return r == null ? null : DateTime(r.end.year, r.end.month, r.end.day + 1);
  }

  bool _inRange(DateTime t) => range == null || (!t.isBefore(from!) && t.isBefore(to!));

  List<CallRecord> calls(List<CallRecord> all) =>
      [for (final c in all) if ((direction == null || c.direction == direction) && _inRange(c.startedAt)) c];

  List<ChatMessage> messages(List<ChatMessage> all) => [
        for (final m in all)
          if ((direction == null || m.outgoing == (direction == CallDirection.outgoing)) && _inRange(m.at)) m,
      ];
}
