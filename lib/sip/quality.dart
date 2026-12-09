/// Call quality: the grade, the weak-link rule, and the figures a call keeps
/// for its history. Quality.kt and ios/Runner/EngineSupport.swift hold the
/// same rules: keep the three the same.
///
/// Targets are the usual VoIP ones (ITU-T G.114 / Cisco): round trip up to
/// 300 ms (G.114's 150 ms is one way), jitter up to 30 ms, loss up to 1 %.
/// A figure misses only when it is above its target.
library;

const qosRttTargetMs = 300.0;
const qosJitterTargetMs = 30.0;
const qosLossTargetPct = 1.0;

/// Where a call sounds bad, not the healthy-network targets above, which a
/// call can miss while still scoring MOS 4+: MOS under 3.6 (E-model R < 70),
/// or one figure in the poor band on its own, for [weakAfterBadTicks] ticks in
/// a row so a one-tick spike does not flash the warning.
const weakMosBelow = 3.6;
const weakLossPct = 3.0;
const weakJitterMs = 50.0;
const weakRttMs = 400.0;
const weakAfterBadTicks = 2;

/// Grade 0–4: MOS and the network weighed together, so the bars, the word and
/// their colour always agree. 4 excellent · 3 good · 2 fair · 1 poor ·
/// 0 checking (nothing measured yet). Missing a target counts once, missing it
/// twice over counts twice; a figure not measured is skipped, never a pass.
int callQualityLevel({double? mos, double? rttMs, double? jitterMs, double? lossPct}) {
  // Graded as shown (one decimal): 4.27 reads "4.3", the same as 4.31.
  if (mos != null) mos = (mos * 10).round() / 10;
  final int? byMos = mos == null || mos <= 0
      ? null
      : mos >= 4.3
          ? 4
          : mos >= 3.6
              ? 3
              : mos >= 3.1
                  ? 2
                  : 1;
  var measured = 0;
  var misses = 0;
  void judge(double? v, double target) {
    if (v == null) return;
    measured++;
    if (v > target * 2) {
      misses += 2;
    } else if (v > target) {
      misses += 1;
    }
  }

  judge(rttMs, qosRttTargetMs);
  judge(jitterMs, qosJitterTargetMs);
  judge(lossPct, qosLossTargetPct);
  final int? byNetwork = measured == 0 ? null : (misses == 0 ? 4 : (misses == 1 ? 2 : 1));
  // Excellent needs a MOS: clean counters alone are not evidence of one.
  if (byMos == null) return byNetwork == null ? 0 : (byNetwork > 3 ? 3 : byNetwork);
  if (byNetwork == null) return byMos;
  return byMos < byNetwork ? byMos : byNetwork;
}

/// Translation key for the grade's word.
/// A codec as people write it: "opus" is Opus, the rest in capitals (PCMU, G722).
String codecLabel(String name) => name.toLowerCase() == 'opus' ? 'Opus' : name.toUpperCase();

String qualityWordKey(int level) => switch (level) {
      4 => 'signalExcellent',
      3 => 'signalGood',
      2 => 'signalFair',
      1 => 'signalPoor',
      _ => 'signalChecking',
    };

/// One stats tick, reduced to what it measured: a figure is null until there
/// is something behind it. The SDK scores a stream from zeros until its first
/// RTCP figures exist, which reads as a flawless MOS 4.4 with 0 ms jitter, so
/// this side's figures count only once audio has arrived and one of them has
/// moved off zero. Round trip needs the other side's receiver report: 0 is
/// "not measured", never "no delay".
class QualityTick {
  const QualityTick({
    this.mos,
    this.mosThem,
    this.jitterMs,
    this.lossPct,
    this.audibleLossPct,
    this.rttMs,
    this.audio = false,
  });

  factory QualityTick.of({
    required int packetsReceived,
    required double mosRx,
    required double mosTx,
    required double jitterMs,
    required double txJitterMs,
    required double lossPctRx,
    required double lossPctTx,
    required int packetsLostRx,
    required double rttMs,
    required int fecRecovered,
    required int plcConcealed,
  }) {
    final audio = packetsReceived > 0;
    final heard = audio && mosRx > 0 && (jitterMs > 0 || rttMs > 0 || lossPctRx > 0 || packetsLostRx > 0);
    // The other side's receiver report is what moves these.
    final theirReport = mosTx > 0 && (rttMs > 0 || txJitterMs > 0 || lossPctTx > 0);
    final loss = heard ? lossPctRx : null;
    final gaps = fecRecovered + plcConcealed;
    return QualityTick(
      mos: heard ? mosRx : null,
      mosThem: theirReport ? mosTx : null,
      jitterMs: heard ? jitterMs : null,
      lossPct: loss,
      audibleLossPct: loss == null ? null : (gaps == 0 ? loss : loss * plcConcealed / gaps),
      rttMs: rttMs > 0 ? rttMs : null,
      audio: audio,
    );
  }

  /// What this end hears (receive-path listening MOS).
  final double? mos;

  /// What the other side hears (send-path listening MOS).
  final double? mosThem;
  final double? jitterMs;

  /// Receive-side loss over the last window.
  final double? lossPct;

  /// [lossPct] less the share of lost frames Opus FEC rebuilt: what is heard.
  final double? audibleLossPct;
  final double? rttMs;

  /// Audio from the other side has arrived.
  final bool audio;

  int get level => callQualityLevel(mos: mos, rttMs: rttMs, jitterMs: jitterMs, lossPct: audibleLossPct);

  /// In the poor band: one tick toward the weak-link warning.
  bool get bad =>
      (mos != null && mos! < weakMosBelow) ||
      (audibleLossPct != null && audibleLossPct! > weakLossPct) ||
      (jitterMs != null && jitterMs! > weakJitterMs) ||
      (rttMs != null && rttMs! > weakRttMs);
}

/// A call's quality from its ticks: the latest one for the live grade, the
/// weak-link run, and the talk-time averages the history keeps. Only ticks
/// while talking count toward the averages and the weak link.
class CallFigures {
  QualityTick? _last;
  bool _audio = false;
  int _badRun = 0;
  double _mosSum = 0, _mosLow = 0, _jitterSum = 0, _lossSum = 0, _rttSum = 0, _themSum = 0;
  int _mosN = 0, _rttN = 0, _themN = 0;

  QualityTick? get last => _last;

  /// Audio has arrived at some point: the call had a media path.
  bool get audio => _audio;

  void add(QualityTick t, {required bool talking}) {
    _last = t;
    if (t.audio) _audio = true;
    if (!talking) return;
    _badRun = t.bad ? _badRun + 1 : 0;
    final m = t.mos;
    if (m != null) {
      _mosSum += m;
      _mosLow = _mosN == 0 ? m : (m < _mosLow ? m : _mosLow);
      _mosN++;
      _jitterSum += t.jitterMs ?? 0;
      _lossSum += t.lossPct ?? 0;
    }
    if (t.rttMs case final r?) {
      _rttSum += r;
      _rttN++;
    }
    if (t.mosThem case final m?) {
      _themSum += m;
      _themN++;
    }
  }

  /// Bad ticks in a row: the link is weak even with no SDK event saying so.
  bool get weak => _badRun >= weakAfterBadTicks;

  double? get mos => _mosN > 0 ? _mosSum / _mosN : null;
  double? get mosMin => _mosN > 0 ? _mosLow : null;
  double? get mosThem => _themN > 0 ? _themSum / _themN : null;
  double? get jitterMs => _mosN > 0 ? _jitterSum / _mosN : null;
  double? get lossPct => _mosN > 0 ? _lossSum / _mosN : null;
  double? get rttMs => _rttN > 0 ? _rttSum / _rttN : null;
}
