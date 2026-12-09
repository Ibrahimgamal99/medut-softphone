import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/desktop/time_stretch.dart';

/// [seconds] of [f] at [rate] Hz; [channels] interleaved, the first carrying the tone.
Int16List tone(double Function(double t) f, {required int rate, double seconds = 3, int channels = 1}) {
  final n = (rate * seconds).round();
  final out = Int16List(n * channels);
  for (var i = 0; i < n; i++) {
    out[i * channels] = (f(i / rate) * 12000).round();
  }
  return out;
}

double sine(double t) => math.sin(2 * math.pi * 440 * t);

/// A voice-like sound: a 120 Hz fundamental and its harmonics.
double voice(double t) =>
    [for (var h = 1; h <= 8; h++) math.sin(2 * math.pi * 120 * h * t + h) / h].reduce((a, b) => a + b) / 2;

/// The channel [c] of [pcm], without the first and last quarter second.
List<int> middle(Int16List pcm, int rate, {int channels = 1, int c = 0}) {
  final frames = pcm.length ~/ channels;
  final cut = rate ~/ 4;
  return [for (var i = cut; i < frames - cut; i++) pcm[i * channels + c]];
}

double frequency(List<int> x, int rate) {
  var crossings = 0;
  for (var i = 1; i < x.length; i++) {
    if ((x[i - 1] < 0) != (x[i] < 0)) crossings++;
  }
  return crossings / 2 / (x.length / rate);
}

double rms(List<int> x) => math.sqrt(x.fold<double>(0, (s, v) => s + v * v) / x.length);

void main() {
  for (final rate in [8000, 16000, 48000]) {
    for (final speed in [1.25, 1.5, 2.0]) {
      test('$rate Hz at $speed×: as long as it should be, same pitch', () {
        final input = tone(sine, rate: rate);
        final out = timeStretch(input, channels: 1, rate: rate, speed: speed);
        expect(out.length, closeTo(input.length / speed, rate * 0.05));
        expect(frequency(middle(out, rate), rate), closeTo(440, 440 * 0.01));
      });
    }
  }

  test('windows stay in phase: a voice keeps its loudness all through', () {
    const rate = 16000;
    final input = tone(voice, rate: rate);
    final level = rms(middle(input, rate));
    for (final speed in [1.25, 1.5, 2.0]) {
      final out = middle(timeStretch(input, channels: 1, rate: rate, speed: speed), rate);
      const step = rate ~/ 50; // 20 ms
      for (var i = 0; i + step <= out.length; i += step) {
        expect(rms(out.sublist(i, i + step)), closeTo(level, level * 0.1), reason: '$speed× at ${i / rate} s');
      }
    }
  });

  test('stereo: each channel stays its own', () {
    const rate = 48000;
    final input = tone(sine, rate: rate, channels: 2);
    final out = timeStretch(input, channels: 2, rate: rate, speed: 1.5);
    expect(out.length.isEven, isTrue);
    expect(frequency(middle(out, rate, channels: 2), rate), closeTo(440, 4.4));
    expect(middle(out, rate, channels: 2, c: 1).every((v) => v == 0), isTrue);
  });

  test('normal speed and a clip too short to stretch come back as they were', () {
    final input = tone(sine, rate: 8000);
    expect(identical(timeStretch(input, channels: 1, rate: 8000, speed: 1), input), isTrue);
    final short = Int16List(100);
    expect(identical(timeStretch(short, channels: 1, rate: 8000, speed: 2), short), isTrue);
  });

  test('ten minutes at 48 kHz stretch in seconds', () {
    const rate = 48000;
    final input = tone(voice, rate: rate, seconds: 600);
    final clock = Stopwatch()..start();
    final out = timeStretch(input, channels: 1, rate: rate, speed: 1.25);
    // ignore: avoid_print
    print('10 min at 48 kHz, 1.25×: ${clock.elapsedMilliseconds} ms');
    expect(out.length, closeTo(input.length / 1.25, rate * 0.05));
    expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
  });
}
