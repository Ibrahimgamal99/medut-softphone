import 'dart:math' as math;
import 'dart:typed_data';

/// [pcm] (16-bit samples, [channels] interleaved, [rate] Hz) played [speed]
/// times as fast at the same pitch, for players that cannot change speed.
///
/// WSOLA: 20 ms Hann windows are laid every 10 ms in the output, each cut
/// from within ±7.5 ms of where [speed] puts it in the input, at the point
/// that best continues the window before it. The search runs on a ~4 kHz
/// mono copy and is then refined sample by sample, so the windows stay in
/// phase and a voice stays clear, without a doubled or warbling sound.
Int16List timeStretch(Int16List pcm, {required int channels, required int rate, required double speed}) {
  final frames = pcm.length ~/ channels;
  if (speed == 1 || frames == 0) return pcm;
  final win = (rate * 0.020).round() & ~1; // window, even
  final hop = win ~/ 2; // output hop
  final tol = (rate * 0.0075).round(); // search ±
  if (frames < win + 2 * tol) return pcm;

  // Mono for the search, and a box-averaged copy at about 4 kHz.
  final mono = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    var s = 0;
    for (var c = 0; c < channels; c++) {
      s += pcm[i * channels + c];
    }
    mono[i] = s / channels;
  }
  final dec = math.max(1, rate ~/ 4000);
  final small = Float32List(frames ~/ dec);
  for (var i = 0; i < small.length; i++) {
    var s = 0.0;
    for (var j = 0; j < dec; j++) {
      s += mono[i * dec + j];
    }
    small[i] = s / dec;
  }
  // Running sums of squares: a candidate's energy in O(1).
  final energy = Float64List(small.length + 1);
  for (var i = 0; i < small.length; i++) {
    energy[i + 1] = energy[i] + small[i] * small[i];
  }
  final winSmall = win ~/ dec;

  final hann = Float32List(win);
  for (var i = 0; i < win; i++) {
    hann[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / win);
  }

  final windows = ((frames - win - tol) / (hop * speed)).floor() + 1;
  final out = Float32List((windows * hop + hop) * channels);
  final last = frames - win;
  var prev = 0;
  for (var k = 0; k < windows; k++) {
    var at = 0;
    if (k > 0) {
      final want = (k * hop * speed).round();
      final lo = math.max(0, want - tol), hi = math.min(last, want + tol);
      // The input that naturally follows the previous window.
      final next = math.min(prev + hop, last);
      final ref = next ~/ dec;

      // Coarse: the best match on the small copy, energy-normalised.
      var best = lo, bestScore = double.negativeInfinity;
      for (var q = (lo + dec - 1) ~/ dec; q * dec <= hi && q + winSmall <= small.length; q++) {
        var dot = 0.0;
        for (var j = 0; j < winSmall; j++) {
          dot += small[q + j] * small[ref + j];
        }
        final e = energy[q + winSmall] - energy[q];
        final score = dot / math.sqrt(e + 1);
        if (score > bestScore) {
          bestScore = score;
          best = q * dec;
        }
      }
      // Fine: sample by sample around it, over the half that overlaps.
      if (dec > 1) {
        final from = math.max(lo, best - dec), to = math.min(hi, best + dec);
        var fineScore = double.negativeInfinity;
        for (var p = from; p <= to; p++) {
          var dot = 0.0, e = 0.0;
          for (var j = 0; j < hop; j += 2) {
            final v = mono[p + j];
            dot += v * mono[next + j];
            e += v * v;
          }
          final score = dot / math.sqrt(e + 1);
          if (score > fineScore) {
            fineScore = score;
            at = p;
          }
        }
      } else {
        at = best;
      }
    }
    final o = k * hop * channels;
    for (var i = 0; i < win; i++) {
      final w = hann[i];
      final src = (at + i) * channels, dst = o + i * channels;
      for (var c = 0; c < channels; c++) {
        out[dst + c] += pcm[src + c] * w;
      }
    }
    prev = at;
  }

  final res = Int16List(out.length);
  for (var i = 0; i < out.length; i++) {
    res[i] = out[i].round().clamp(-32768, 32767);
  }
  return res;
}
