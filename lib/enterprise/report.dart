import '../core/db.dart';
import '../sip/quality.dart';

/// Today's local calendar day and the preceding six, versus the week before.
/// Construct local midnights rather than subtracting 24-hour durations across DST.
class WeeklyReport {
  WeeklyReport(DateTime today)
    : from = DateTime(today.year, today.month, today.day - 13),
      start = DateTime(today.year, today.month, today.day - 6),
      end = DateTime(today.year, today.month, today.day + 1);

  final DateTime from, start, end;
  final lines = <String, LineReport>{};

  void addAll(Iterable<CallRecord> records) {
    for (final call in records) {
      if (call.startedAt.isBefore(from) || !call.startedAt.isBefore(end)) continue;
      final line = lines.putIfAbsent(call.accountId, () => LineReport(call.accountName));
      (call.startedAt.isBefore(start) ? line.previous : line.current)._add(call);
    }
  }

  static Future<WeeklyReport> load(LocalDb db, DateTime today) async {
    final report = WeeklyReport(today);
    report.addAll(await db.calls(from: report.from, to: report.end, limit: -1));
    return report;
  }
}

class LineReport {
  LineReport(this.name);

  final String name;
  final current = WeekStats(), previous = WeekStats();
  double? get lossChange {
    final before = previous.meanLoss, after = current.meanLoss;
    return before == null || after == null ? null : after - before;
  }
}

class WeekStats {
  int calls = 0, missed = 0, answered = 0, talkSeconds = 0;
  int measured = 0, poor = 0, lossSamples = 0;
  double _lossSum = 0;

  double? get poorPercent => measured == 0 ? null : poor * 100 / measured;
  double? get meanLoss => lossSamples == 0 ? null : _lossSum / lossSamples;

  void _add(CallRecord call) {
    calls++;
    if (call.result == CallResult.missed) missed++;
    if (call.result != CallResult.answered) return;
    answered++;
    talkSeconds += call.durationSec;
    final mos = call.mos, loss = call.lossPct, rtt = call.rttMs, jitter = call.jitterMs;
    final validLoss = loss != null && loss >= 0 && loss <= 100 ? loss : null;
    final grade = callQualityLevel(
      mos: mos != null && mos >= 1 && mos <= 5 ? mos : null,
      rttMs: rtt != null && rtt.isFinite && rtt > 0 ? rtt : null,
      jitterMs: jitter != null && jitter.isFinite && jitter >= 0 ? jitter : null,
      lossPct: validLoss,
    );
    if (grade == 0) return;
    measured++;
    if (grade == 1) poor++;
    if (validLoss != null) {
      lossSamples++;
      _lossSum += validLoss;
    }
  }
}
