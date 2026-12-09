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

  bool _inRange(DateTime t) {
    final r = range;
    if (r == null) return true;
    final from = DateTime(r.start.year, r.start.month, r.start.day);
    final to = DateTime(r.end.year, r.end.month, r.end.day).add(const Duration(days: 1));
    return !t.isBefore(from) && t.isBefore(to);
  }

  List<CallRecord> calls(List<CallRecord> all) =>
      [for (final c in all) if ((direction == null || c.direction == direction) && _inRange(c.startedAt)) c];

  List<ChatMessage> messages(List<ChatMessage> all) => [
        for (final m in all)
          if ((direction == null || m.outgoing == (direction == CallDirection.outgoing)) && _inRange(m.at)) m,
      ];

  /// Whether [loaded] (newest first, a full page of [limit]) may stop short
  /// of the chosen days: then the next page is wanted.
  bool needsOlder(List<CallRecord> loaded, int limit) {
    final r = range;
    if (r == null || loaded.length < limit || loaded.isEmpty) return false;
    return !loaded.last.startedAt.isBefore(DateTime(r.start.year, r.start.month, r.start.day));
  }
}
