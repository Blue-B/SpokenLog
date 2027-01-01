import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_transcriber/services/local_audio_windows.dart';

Float32List _tone(int seconds, int rate) =>
    Float32List(seconds * rate)..fillRange(0, seconds * rate, 0.5);

void main() {
  group('planAudioWindows', () {
    test('short audio stays one window', () {
      final samples = _tone(10, 16000);
      expect(
        planAudioWindows(samples, 16000, maxSeconds: 28),
        [(start: 0, end: samples.length)],
      );
    });

    test('empty audio or invalid rate gives no windows', () {
      expect(planAudioWindows(Float32List(0), 16000, maxSeconds: 28), isEmpty);
      expect(planAudioWindows(_tone(1, 16000), 0, maxSeconds: 28), isEmpty);
    });

    test('long audio is covered without gaps and never exceeds the limit', () {
      const rate = 16000;
      final samples = _tone(200, rate);
      final windows = planAudioWindows(samples, rate, maxSeconds: 28);

      expect(windows.first.start, 0);
      expect(windows.last.end, samples.length);
      for (var i = 0; i < windows.length; i++) {
        expect(windows[i].end - windows[i].start, lessThanOrEqualTo(28 * rate));
        expect(windows[i].end, greaterThan(windows[i].start));
        if (i > 0) expect(windows[i].start, windows[i - 1].end);
      }
      // 200 s in windows of at most 28 s needs at least 8 pieces.
      expect(windows.length, greaterThanOrEqualTo(8));
    });

    test('cuts at the quiet gap instead of mid-speech', () {
      const rate = 16000;
      final samples = _tone(70, rate);
      // Silence between 26.0 s and 26.4 s, inside the 4 s search area.
      samples.fillRange((26.0 * rate).round(), (26.4 * rate).round(), 0);

      final first = planAudioWindows(samples, rate, maxSeconds: 28).first;
      expect(first.end, inInclusiveRange((26.0 * rate).round(), (26.4 * rate).round()));
    });

    test('the last window is never a scrap of a word or two', () {
      const rate = 16000;
      for (final (seconds, max) in [(12.3, 12.0), (30.5, 30.0), (60.2, 30.0)]) {
        final samples = Float32List((seconds * rate).round())
          ..fillRange(0, (seconds * rate).round(), 0.5);
        final windows = planAudioWindows(samples, rate, maxSeconds: max);

        final last = windows.last;
        expect(last.end, samples.length);
        expect(last.end - last.start, greaterThanOrEqualTo(3 * rate));
        expect(windows.every((w) => w.end - w.start <= max * rate), isTrue);
        for (var i = 1; i < windows.length; i++) {
          expect(windows[i].start, windows[i - 1].end);
        }
      }
    });

    test('works at other sample rates', () {
      const rate = 8000;
      final samples = _tone(90, rate);
      final windows = planAudioWindows(samples, rate, maxSeconds: 30);
      expect(windows.last.end, samples.length);
      expect(windows.every((w) => w.end - w.start <= 30 * rate), isTrue);
    });
  });

  group('speech pieces', () {
    const rate = 16000;

    // Alternating speech-like bursts and silences: (seconds, isSpeech).
    Float32List build(List<(double, bool)> parts) {
      final out = <double>[];
      for (final (seconds, speech) in parts) {
        final n = (seconds * rate).round();
        for (var i = 0; i < n; i++) {
          out.add(speech ? (i.isEven ? 0.3 : -0.3) : 0.0);
        }
      }
      return Float32List.fromList(out);
    }

    // Whisper Tiny keeps the plain cuts of 0.2.7.
    for (final (name, plan) in [
      ('plain', planSpeechWindows),
      ('adaptive', planAdaptiveSpeechWindows),
    ]) {
      test('cuts at pauses and drops silence ($name)', () {
        final samples = build([
          (1.0, false),
          (2.0, true), (0.8, false), // first sentence
          (2.5, true), (1.5, false), // second sentence
          (3.5, true), (1.0, false), // third sentence
        ]);
        final windows = plan(samples, rate, minSeconds: 1.5);
        expect(windows.length, 3);
        // Every piece is roughly the spoken part plus a little padding.
        expect((windows[0].end - windows[0].start) / rate, closeTo(2.2, 0.2));
        expect((windows[1].end - windows[1].start) / rate, closeTo(2.7, 0.2));
        expect((windows[2].end - windows[2].start) / rate, closeTo(3.7, 0.2));
        // Nothing overlaps and nothing runs backwards.
        for (var i = 1; i < windows.length; i++) {
          expect(windows[i].start, greaterThanOrEqualTo(windows[i - 1].end));
        }
        // The leading second of silence is not included.
        expect(windows.first.start, greaterThan((0.8 * rate).round()));
      });

      test('merges short phrases until the minimum length ($name)', () {
        final samples = build([
          (1.0, true), (0.5, false),
          (1.0, true), (0.5, false),
          (1.0, true), (0.5, false),
          (4.0, true),
        ]);
        final windows = plan(samples, rate, minSeconds: 3);
        expect(windows.length, 2);
      });

      test('an unbroken stretch is cut so no piece exceeds the maximum ($name)', () {
        final samples = build([(40.0, true)]);
        final windows = plan(samples, rate, maxSeconds: 12);
        expect(windows.length, greaterThanOrEqualTo(4));
        expect(windows.every((w) => w.end - w.start <= 12 * rate), isTrue);
        expect(windows.last.end, samples.length);
      });

      test('pure silence falls back to transcribing everything ($name)', () {
        final samples = Float32List(20 * rate);
        final windows = plan(samples, rate);
        expect(windows, isNotEmpty);
        expect(windows.first.start, 0);
        expect(windows.last.end, samples.length);
      });

      test('empty audio gives no pieces ($name)', () {
        expect(plan(Float32List(0), rate), isEmpty);
      });
    }

    // Stretches of a given loudness: (seconds, amplitude).
    Float32List levels(List<(double, double)> parts, {double gain = 1}) {
      final out = <double>[];
      for (final (seconds, amplitude) in parts) {
        final n = (seconds * rate).round();
        for (var i = 0; i < n; i++) {
          out.add((i.isEven ? amplitude : -amplitude) * gain);
        }
      }
      return Float32List.fromList(out);
    }

    // Whether [windows] contain all of `from..to` seconds.
    bool covers(List<AudioWindow> windows, double from, double to) =>
        windows.any((w) => w.start <= from * rate && w.end >= to * rate);

    test('a quiet recording is cut exactly like a loud one', () {
      const parts = [
        (1.0, 0.002), // room noise
        (2.5, 0.3), (0.8, 0.03), // a sentence with a soft ending
        (0.8, 0.002),
        (3.0, 0.2), (0.6, 0.04),
        (1.0, 0.002),
      ];
      final loud = planAdaptiveSpeechWindows(levels(parts), rate);
      expect(covers(loud, 1.0, 4.3), isTrue);
      expect(covers(loud, 5.1, 8.7), isTrue);
      // 32 dB softer: the endings are now far below 0.003, which used to be
      // treated as silence whatever the rest of the recording was like.
      expect(planAdaptiveSpeechWindows(levels(parts, gain: 0.025), rate), loud);
    });

    test('a speaker far from the microphone is not dropped as noise', () {
      final samples = levels([
        (1.0, 0.012),
        (4.0, 0.3), (0.8, 0.012), // near speaker
        (4.0, 0.04), (0.8, 0.012), // far speaker, 17 dB softer
        (4.0, 0.3), (1.0, 0.012),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 3);
      expect(covers(windows, 5.8, 9.8), isTrue);
    });

    test('noise that only hovers above its floor is not decoded', () {
      final samples = levels([
        (4.0, 0.3), (1.0, 0.002),
        (3.0, 0.005), (0.1, 0.002), // hum, a little over the floor
        (0.04, 0.1), (1.0, 0.002), // a click
        (4.0, 0.3), (1.5, 0.002),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 2);
      expect(windows.first.end, lessThan(4.2 * rate));
      expect(windows.last.start, greaterThan(9.0 * rate));
    });

    test('one sentence in a long noisy silence gives one piece', () {
      final samples = levels([(40.0, 0.005), (3.0, 0.3), (40.0, 0.005)]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 1);
      expect(covers(windows, 40, 43), isTrue);
      expect((windows.first.end - windows.first.start) / rate, closeTo(3.2, 0.1));
    });

    test('a steady background close to the voice is not decoded', () {
      final samples = levels([
        (25.0, 0.02), // a fan, only 13 dB below the voice
        (4.0, 0.09), (30.0, 0.02),
        (4.0, 0.09), (20.0, 0.02),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 2);
      expect(covers(windows, 25, 29), isTrue);
      expect(covers(windows, 59, 63), isTrue);
      for (final w in windows) {
        expect((w.end - w.start) / rate, closeTo(4.2, 0.1));
      }
    });

    test('a soft voice over a steady background is still decoded', () {
      final samples = levels([
        (25.0, 0.012),
        (4.0, 0.3), (10.0, 0.012),
        (4.0, 0.04), (20.0, 0.012), // 17 dB softer, 10 dB over the background
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 2);
      expect(covers(windows, 39, 43), isTrue);
    });

    test('talk over room sound is cut where the voices rest', () {
      final samples = levels([
        (1.0, 0.05), // room sound or music, 16 dB below the voices
        (5.0, 0.3), (0.6, 0.05), // 6.0-6.6 s: nobody talks loudly
        (7.0, 0.3), (0.6, 0.05), // 13.6-14.2 s
        (5.0, 0.3), (1.0, 0.05),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate, maxSeconds: 12);
      expect(windows.length, 3);
      expect(windows[0].end / rate, inInclusiveRange(6.0, 6.6));
      expect(windows[1].end / rate, inInclusiveRange(13.6, 14.2));
      // A softer voice may be talking there, so nothing is left out.
      expect(windows[1].start, windows[0].end);
      expect(windows[2].start, windows[1].end);
      expect(covers(windows, 1.0, 6.0), isTrue);
      expect(covers(windows, 14.2, 19.2), isTrue);
      // An engine that takes the whole stretch gets it in one piece.
      expect(planAdaptiveSpeechWindows(samples, rate, maxSeconds: 30).length, 1);
    });

    test('a few clicks in a long hum are not decoded', () {
      final samples = levels([
        (6.0, 0.002),
        (8.0, 0.005), (0.06, 0.1), // hum, a little over the floor, and a click
        (8.0, 0.005), (0.06, 0.1),
        (8.0, 0.005), (0.06, 0.1),
        (8.0, 0.005), (2.0, 0.002),
        (4.0, 0.3), (1.0, 0.002),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate, maxSeconds: 12);
      expect(windows.length, 1);
      expect(windows.single.start / rate, closeTo(40.08, 0.05));
    });

    test('minutes of low rumble around one sentence are not decoded', () {
      // Slow random drift plus hiss, like wind or ventilation (about -47 dBFS).
      final random = math.Random(1);
      final samples = Float32List(90 * rate);
      var drift = 0.0;
      for (var i = 0; i < samples.length; i++) {
        drift = drift * 0.9995 + (random.nextDouble() - 0.5) * 0.0005;
        samples[i] = drift + (random.nextDouble() - 0.5) * 0.004;
      }
      for (var i = 40 * rate; i < 44 * rate; i++) {
        samples[i] += i.isEven ? 0.1 : -0.1;
      }
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 1);
      expect(covers(windows, 40, 44), isTrue);
      expect((windows.first.end - windows.first.start) / rate, lessThan(5));
    });

    test('a microphone offset does not hide soft speech', () {
      final samples = levels([
        (1.0, 0.002),
        (4.0, 0.3), (0.8, 0.002),
        (4.0, 0.03), (1.0, 0.002),
      ]);
      final shifted = Float32List.fromList([for (final s in samples) s + 0.02]);
      final windows = planAdaptiveSpeechWindows(shifted, rate);
      expect(windows, planAdaptiveSpeechWindows(samples, rate));
      expect(covers(windows, 5.8, 9.8), isTrue);
    });

    test('a short last word stays with the sentence before it', () {
      final samples = levels([
        (4.0, 0.3), (0.6, 0.0), (0.4, 0.3), // "... <pause> last word"
        (1.0, 0.0),
      ]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 1);
      expect(covers(windows, 0, 5.0), isTrue);
    });

    test('a short word after a long silence keeps its own time', () {
      final samples = levels([(4.0, 0.3), (5.0, 0.0), (0.4, 0.3), (1.0, 0.0)]);
      final windows = planAdaptiveSpeechWindows(samples, rate);
      expect(windows.length, 2);
      expect(windows.last.start / rate, closeTo(8.9, 0.05));
    });
  });

  group('joinTranscriptPieces', () {
    test('joins spaced languages with one space and skips blanks', () {
      expect(
        joinTranscriptPieces(['Hello there.', '', '  How are you?  ']),
        'Hello there. How are you?',
      );
      expect(joinTranscriptPieces(['안녕하세요.', '반갑습니다.']), '안녕하세요. 반갑습니다.');
    });

    test('does not insert spaces around Chinese or Japanese text', () {
      expect(joinTranscriptPieces(['今天天气很好。', '我们出去玩。']), '今天天气很好。我们出去玩。');
      expect(joinTranscriptPieces(['こんにちは。', 'よろしく。']), 'こんにちは。よろしく。');
    });

    test('empty input gives an empty string', () {
      expect(joinTranscriptPieces(const []), '');
    });
  });
}
