import 'dart:math' as math;
import 'dart:typed_data';

/// Half-open sample range `[start, end)` decoded in one engine call.
typedef AudioWindow = ({int start, int end});

/// Splits [samples] into windows no longer than [maxSeconds].
///
/// Local engines cannot take arbitrarily long audio: sherpa-onnx's Whisper
/// keeps only the first 30 seconds and silently drops the rest. Each cut is
/// placed at the quietest 50 ms inside the last [searchSeconds] of a window so
/// words are rarely split in half. Recordings that already fit yield a single
/// window covering everything. The last window keeps at least [minTailSeconds],
/// because engines often misread or skip a leftover of only a word or two.
List<AudioWindow> planAudioWindows(
  Float32List samples,
  int sampleRate, {
  required double maxSeconds,
  double searchSeconds = 4,
  double minTailSeconds = 3,
}) {
  if (samples.isEmpty || sampleRate <= 0) return const [];

  final maxSamples = (maxSeconds * sampleRate).floor();
  if (maxSamples <= 0 || samples.length <= maxSamples) {
    return [(start: 0, end: samples.length)];
  }

  final searchSamples =
      (searchSeconds * sampleRate).floor().clamp(0, maxSamples ~/ 2);
  final tailSamples =
      (minTailSeconds * sampleRate).floor().clamp(0, maxSamples ~/ 2);
  final frame = sampleRate ~/ 20 > 0 ? sampleRate ~/ 20 : 1;
  final windows = <AudioWindow>[];
  var start = 0;

  while (samples.length - start > maxSamples) {
    final hardEnd =
        math.min(start + maxSamples, samples.length - tailSamples);
    var cut = hardEnd;
    var quietest = double.infinity;
    for (var f = hardEnd - searchSamples; f + frame <= hardEnd; f += frame) {
      var energy = 0.0;
      for (var i = f; i < f + frame; i++) {
        energy += samples[i].abs();
      }
      // `<=` prefers the later frame when equally quiet, keeping windows full.
      if (energy <= quietest) {
        quietest = energy;
        cut = f + frame ~/ 2;
      }
    }
    windows.add((start: start, end: cut));
    start = cut;
  }
  windows.add((start: start, end: samples.length));
  return windows;
}

/// Splits [samples] at natural pauses into speech-only pieces for engines that
/// return no per-word times.
///
/// Whisper as shipped for sherpa-onnx has no timestamp output, so each piece's
/// own start and end become the subtitle times. Pieces are cut where the audio
/// stays quiet for [pauseSeconds], merged until they reach [minSeconds], and
/// never exceed [maxSeconds] (an over-long stretch is cut at its quietest
/// point). Leading and trailing silence is trimmed and pure silence is dropped.
/// If no speech is detected at all, this falls back to [planAudioWindows] so a
/// very quiet recording is still transcribed.
List<AudioWindow> planSpeechWindows(
  Float32List samples,
  int sampleRate, {
  double minSeconds = 3,
  double maxSeconds = 12,
  double pauseSeconds = 0.4,
}) {
  if (samples.isEmpty || sampleRate <= 0) return const [];

  final frame = sampleRate ~/ 50 > 0 ? sampleRate ~/ 50 : 1;
  final frames = samples.length ~/ frame;
  final rms = List<double>.filled(frames, 0);
  for (var f = 0; f < frames; f++) {
    var sum = 0.0;
    for (var i = f * frame; i < (f + 1) * frame; i++) {
      sum += samples[i] * samples[i];
    }
    rms[f] = sum / frame; // mean square; compared against a squared threshold
  }

  final sorted = [...rms]..sort();
  double level(double q) =>
      sorted.isEmpty ? 0 : sorted[(q * (sorted.length - 1)).round()];
  // Thresholds are on mean-square values, so "4x the noise floor" in amplitude
  // is 16x here. Never below a faint hiss, never above 30% of loud speech.
  var threshold = level(0.1) * 16;
  final ceiling = level(0.9) * 0.09;
  if (threshold > ceiling) threshold = ceiling;
  if (threshold < 0.003 * 0.003) threshold = 0.003 * 0.003;

  final voiced = [for (final e in rms) e >= threshold];
  if (!voiced.contains(true)) {
    return planAudioWindows(
      samples,
      sampleRate,
      maxSeconds: 28,
      minTailSeconds: 0,
    );
  }

  final pauseFrames = (pauseSeconds * 50).round();
  // Speech runs, bridging quiet gaps shorter than a pause.
  final runs = <({int start, int end})>[];
  var runStart = -1;
  var lastVoiced = -1;
  for (var f = 0; f < frames; f++) {
    if (!voiced[f]) continue;
    if (runStart < 0) {
      runStart = f;
    } else if (f - lastVoiced > pauseFrames) {
      runs.add((start: runStart, end: lastVoiced + 1));
      runStart = f;
    }
    lastVoiced = f;
  }
  if (runStart >= 0) runs.add((start: runStart, end: lastVoiced + 1));

  final minFrames = (minSeconds * 50).round();
  final maxFrames = (maxSeconds * 50).round();
  final grouped = <({int start, int end})>[];
  var current = runs.first;
  for (final run in runs.skip(1)) {
    if (current.end - current.start < minFrames &&
        run.end - current.start <= maxFrames) {
      current = (start: current.start, end: run.end);
    } else {
      grouped.add(current);
      current = run;
    }
  }
  grouped.add(current);

  final pad = (0.1 * sampleRate).round();
  final windows = <AudioWindow>[];
  for (var g = 0; g < grouped.length; g++) {
    final lower = g == 0 ? 0 : windows.last.end;
    final upper = g + 1 < grouped.length
        ? grouped[g + 1].start * frame
        : samples.length;
    final start = (grouped[g].start * frame - pad).clamp(lower, samples.length);
    final end = (grouped[g].end * frame + pad).clamp(start, upper);
    if (end - start <= maxFrames * frame) {
      windows.add((start: start, end: end));
      continue;
    }
    // One unbroken stretch longer than the limit: cut it at quiet points.
    final part = samples.sublist(start, end);
    for (final w in planAudioWindows(
      part,
      sampleRate,
      maxSeconds: maxSeconds,
      minTailSeconds: 0,
    )) {
      windows.add((start: start + w.start, end: start + w.end));
    }
  }
  return windows;
}

/// Like [planSpeechWindows], but with limits that follow the recording's own
/// levels, so that soft speech is kept and long background noise is not decoded.
///
/// SenseVoice skips sentences when a piece holds several, and Whisper as
/// shipped for sherpa-onnx has no timestamp output, so there each piece's own
/// start and end become the subtitle times. Pieces are cut where the audio
/// stays quiet for [pauseSeconds], merged until they reach [minSeconds], and
/// never exceed [maxSeconds] (an over-long stretch is cut where the loud voices
/// rest, or else at its quietest point). Leading and trailing silence is
/// trimmed and pure silence is dropped. If no speech is detected at all, this
/// falls back to [planAudioWindows] so a very quiet recording is still
/// transcribed.
List<AudioWindow> planAdaptiveSpeechWindows(
  Float32List samples,
  int sampleRate, {
  double minSeconds = 3,
  double maxSeconds = 12,
  double pauseSeconds = 0.4,
}) {
  if (samples.isEmpty || sampleRate <= 0) return const [];

  final frame = sampleRate ~/ 50 > 0 ? sampleRate ~/ 50 : 1;
  final frames = samples.length ~/ frame;
  // Loudness per 20 ms as a mean square, so "2x the amplitude" is 4x here. The
  // average of each frame is taken out first: a microphone offset or low rumble
  // (wind, handling, ventilation) swings slowly and would pass for speech.
  final power = List<double>.filled(frames, 0);
  for (var f = 0; f < frames; f++) {
    var sum = 0.0;
    var squares = 0.0;
    for (var i = f * frame; i < (f + 1) * frame; i++) {
      sum += samples[i];
      squares += samples[i] * samples[i];
    }
    final average = sum / frame;
    power[f] = math.max(0.0, squares / frame - average * average);
  }

  final limits = _speechLimits(power);
  final pauseFrames = (pauseSeconds * 50).round();
  final minFrames = (minSeconds * 50).round();
  final maxFrames = (maxSeconds * 50).round();
  final runs = <({int start, int end})>[];
  void addIfSpeech(int start, int end) {
    // Background noise hovers just above its own floor. Speech is clearly
    // louder for at least 0.1 s, and then keeps its soft first and last sounds.
    var clearFrames = 0;
    for (var f = start; f < end; f++) {
      if (power[f] > limits.clear) clearFrames++;
    }
    if (clearFrames >= 5) runs.add((start: start, end: end));
  }

  void addRun(int start, int end) {
    var from = start;
    if (end - start > maxFrames) {
      // When several people talk, or over music or room sound, it may take
      // longer than one piece can last until everything is silent. Such a
      // stretch is cut where the loud voices rest rather than inside a word. A
      // softer voice may be heard there, so the rest itself is not left out.
      var lastLoud = -1;
      for (var f = start; f < end; f++) {
        if (power[f] <= limits.loud) continue;
        if (lastLoud >= 0 && f - lastLoud > pauseFrames) {
          final cut = _quietestFrame(power, lastLoud + 1, f);
          addIfSpeech(from, cut);
          from = cut;
        }
        lastLoud = f;
      }
    }
    addIfSpeech(from, end);
  }

  // Audible runs, bridging quiet gaps shorter than a pause.
  var runStart = -1;
  var lastAudible = -1;
  for (var f = 0; f < frames; f++) {
    if (power[f] <= limits.audible) continue;
    if (runStart < 0 || f - lastAudible > pauseFrames) {
      if (runStart >= 0) addRun(runStart, lastAudible + 1);
      runStart = f;
    }
    lastAudible = f;
  }
  if (runStart >= 0) addRun(runStart, lastAudible + 1);
  if (runs.isEmpty) {
    return planAudioWindows(samples, sampleRate, maxSeconds: 28);
  }

  final grouped = [runs.first];
  for (final run in runs.skip(1)) {
    final last = grouped.last;
    if (last.end - last.start < minFrames && run.end - last.start <= maxFrames) {
      grouped.last = (start: last.start, end: run.end);
    } else {
      grouped.add(run);
    }
  }
  // Whatever is still short, usually the last word after a brief pause, is
  // decoded together with the phrase before it instead of on its own.
  for (var g = grouped.length - 1; g > 0; g--) {
    final (previous, piece) = (grouped[g - 1], grouped[g]);
    if (piece.end - piece.start < minFrames &&
        piece.start - previous.end <= 50 &&
        piece.end - previous.start <= maxFrames) {
      grouped[g - 1] = (start: previous.start, end: piece.end);
      grouped.removeAt(g);
    }
  }

  final pad = (0.1 * sampleRate).round();
  final windows = <AudioWindow>[];
  for (var g = 0; g < grouped.length; g++) {
    final lower = g == 0 ? 0 : windows.last.end;
    final upper = g + 1 < grouped.length
        ? grouped[g + 1].start * frame
        : samples.length;
    final start = (grouped[g].start * frame - pad).clamp(lower, samples.length);
    final end = (grouped[g].end * frame + pad).clamp(start, upper);
    if (end - start <= maxFrames * frame) {
      windows.add((start: start, end: end));
      continue;
    }
    // One unbroken stretch longer than the limit: cut it at quiet points.
    final part = samples.sublist(start, end);
    for (final w in planAudioWindows(part, sampleRate, maxSeconds: maxSeconds)) {
      windows.add((start: start + w.start, end: start + w.end));
    }
  }
  return windows;
}

/// Loudness limits (mean square) that tell speech from background.
///
/// A frame above `audible` may belong to speech; a run of them is speech once
/// some frames are above `clear`, and `loud` is where the main voices are. All
/// follow the recording's own levels: with a fixed limit, the softer half of a
/// quiet recording, soft Korean sentence endings and a speaker further from the
/// microphone all counted as silence and were never transcribed.
({double audible, double clear, double loud}) _speechLimits(
  List<double> power,
) {
  if (power.isEmpty) return (audible: 0, clear: 0, loud: 0);
  final sorted = [...power]..sort();
  double level(double q, [int from = 0]) =>
      sorted[from + (q * (sorted.length - 1 - from)).round()];

  final noise = level(0.1);
  // Speech level, measured on what rises above the noise so that a recording
  // that is mostly silence is not judged by its silence.
  final risen = sorted.indexWhere((e) => e > noise * 4);
  final speech = level(0.9, risen < 0 ? 0 : risen);

  // The caps relative to `speech` matter when there are hardly any pauses and
  // `noise` is really soft speech.
  var audible = math.max(
    math.min(noise * 4, speech * 0.02),
    math.min(0.003 * 0.003, speech * 0.0004),
  );
  var clear = math.max(audible, math.min(noise * 16, speech * 0.01));

  // Speech never stays at one level, a fan or a busy room does. The caps would
  // then put both limits inside that background, and every stretch without
  // speech would be decoded and come back as invented words.
  if (level(0.4) < noise * 3) {
    audible = math.max(audible, math.min(noise * 4, speech * 0.09));
    clear = math.max(clear, math.min(noise * 8, speech * 0.25));
  }
  return (
    audible: audible,
    clear: clear,
    loud: math.max(audible, math.min(noise * 16, speech * 0.09)),
  );
}

/// Middle of the quietest 0.2 s between two frames.
int _quietestFrame(List<double> power, int from, int to) {
  var quietest = double.infinity;
  var middle = from;
  for (var f = from; f + 10 <= to; f++) {
    var sum = 0.0;
    for (var i = f; i < f + 10; i++) {
      sum += power[i];
    }
    if (sum < quietest) {
      quietest = sum;
      middle = f + 5;
    }
  }
  return middle;
}

// CJK punctuation, kana, ideographs, compatibility ideographs, full-width forms.
final RegExp _unspacedScript = RegExp(
  r'[\u3000-\u303f\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff\uff00-\uffef]',
);

/// Joins per-window transcripts back into one text.
///
/// Windows are pieces of the same passage, so they are joined with a space,
/// or with nothing when either side is Chinese/Japanese text (no word spaces).
String joinTranscriptPieces(Iterable<String> pieces) {
  final buffer = StringBuffer();
  var previousLast = '';
  for (final raw in pieces) {
    final piece = raw.trim();
    if (piece.isEmpty) continue;
    if (previousLast.isNotEmpty &&
        !_unspacedScript.hasMatch(previousLast) &&
        !_unspacedScript.hasMatch(piece[0])) {
      buffer.write(' ');
    }
    buffer.write(piece);
    previousLast = piece[piece.length - 1];
  }
  return buffer.toString();
}
