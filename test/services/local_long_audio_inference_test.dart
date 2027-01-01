// Opt-in check that runs the real local engines on a long recording.
//
// Skipped unless the models and a speech WAV are provided, e.g.:
//   SPOKENLOG_TEST_MODELS=/path/models \       (tiny/, base/, small/, turbo/, sv/ with the model files)
//   SPOKENLOG_TEST_SPEECH=/path/one.wav \      (short speech clip, 16 kHz mono)
//   SPOKENLOG_TEST_LONG=/path/long.wav \       (that clip repeated, > 60 s)
//   SPOKENLOG_TEST_KOREAN=/path/ko.wav \       (optional: Korean clip containing
//       "회의를", "피드백을" and "화면")
//   SPOKENLOG_TEST_FAST=/path/fast.wav \       (optional: that Korean clip sped up,
//       e.g. ffmpeg -i ko.wav -af atempo=1.6 fast.wav)
//   LD_LIBRARY_PATH=<sherpa_onnx_linux>/linux/x64 flutter test <this file>
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:voice_transcriber/models/recording_item.dart';
import 'package:voice_transcriber/models/transcription_language.dart';
import 'package:voice_transcriber/services/sensevoice_model_manager.dart';
import 'package:voice_transcriber/services/sensevoice_transcription_service.dart';
import 'package:voice_transcriber/services/sherpa_runtime.dart';
import 'package:voice_transcriber/services/whisper_model_manager.dart';
import 'package:voice_transcriber/services/whisper_transcription_service.dart';

final _models = Platform.environment['SPOKENLOG_TEST_MODELS'];
final _speech = Platform.environment['SPOKENLOG_TEST_SPEECH'];
final _long = Platform.environment['SPOKENLOG_TEST_LONG'];
final _korean = Platform.environment['SPOKENLOG_TEST_KOREAN'];
final _fast = Platform.environment['SPOKENLOG_TEST_FAST'];
final _skip = (_models == null || _speech == null || _long == null)
    ? 'set SPOKENLOG_TEST_MODELS / _SPEECH / _LONG to run real inference'
    : false;

RecordingItem _recording(String path) => RecordingItem(
      id: 'test',
      createdAt: DateTime(2026),
      storagePath: File(path).parent.path,
      chunks: [RecordingChunk(audioPath: path, durationMs: 0)],
    );

class _FixedWhisper extends WhisperModelManager {
  _FixedWhisper(WhisperModelSize size, this.dir) : super(size: size);
  final String dir;

  @override
  Future<WhisperModelPaths> paths() async => WhisperModelPaths(
        encoder: '$dir/${size.prefix}-encoder.int8.onnx',
        decoder: '$dir/${size.prefix}-decoder.int8.onnx',
        tokens: '$dir/${size.prefix}-tokens.txt',
      );

  @override
  Future<bool> isInstalled() async => true;
}

class _FixedSenseVoice extends SenseVoiceModelManager {
  _FixedSenseVoice(this.dir);
  final String dir;

  @override
  Future<SenseVoiceModelPaths> paths() async => SenseVoiceModelPaths(
        model: '$dir/model.int8.onnx',
        tokens: '$dir/tokens.txt',
      );

  @override
  Future<bool> isInstalled() async => true;
}

int _words(String text) =>
    RegExp(r'\w+').allMatches(text.toLowerCase()).length;

Future<int> _syllables(
    String engine, String audio, TranscriptionLanguage language) async {
  final result = engine == 'sensevoice'
      ? await SenseVoiceTranscriptionService(_FixedSenseVoice('$_models/sv'))
          .transcribeRecording(recording: _recording(audio), language: language)
      : await WhisperTranscriptionService(_FixedWhisper(
              WhisperModelSize.values.byName(engine), '$_models/$engine'))
          .transcribeRecording(
              recording: _recording(audio), language: language);
  return RegExp('[가-힣]').allMatches(result.text).length;
}

void main() {
  // sherpa-onnx before 2.0 dropped Korean syllables that span byte-level BPE
  // tokens ("회의를" came out as "회를") with every Whisper size.
  test('Whisper keeps every Korean syllable',
      skip: _models == null || _korean == null
          ? 'set SPOKENLOG_TEST_MODELS and SPOKENLOG_TEST_KOREAN'
          : false,
      timeout: const Timeout(Duration(minutes: 10)), () async {
    final result = await WhisperTranscriptionService(
      _FixedWhisper(WhisperModelSize.small, '$_models/small'),
    ).transcribeRecording(
      recording: _recording(_korean!),
      language: TranscriptionLanguage.ko,
    );
    for (final word in ['회의를', '피드백을', '화면']) {
      expect(result.text, contains(word));
    }
  });

  // Whisper was never given the softer sentences, and SenseVoice skipped them
  // inside a 30 s window, although both read the same sentence fine on its own.
  // (Tiny still has the plain cuts and can miss them.)
  for (final engine in ['base', 'sensevoice']) {
    for (final language in [TranscriptionLanguage.ko, TranscriptionLanguage.auto]) {
      test('$engine (${language.name}) keeps soft sentences between loud ones',
          skip: _models == null || _korean == null
              ? 'set SPOKENLOG_TEST_MODELS and SPOKENLOG_TEST_KOREAN'
              : false,
          timeout: const Timeout(Duration(minutes: 10)), () async {
        initializeSherpaRuntime();
        final clip = sherpa.readWave(_korean!);
        final gap = Float32List((0.7 * clip.sampleRate).round());
        final mixed = Float32List.fromList([
          for (final gain in [1.0, 0.1, 1.0, 0.1]) ...[
            ...clip.samples.map((sample) => sample * gain),
            ...gap,
          ],
        ]);
        final folder = await Directory.systemTemp.createTemp('spokenlog-soft-');
        addTearDown(() => folder.delete(recursive: true));
        final path = '${folder.path}/mixed.wav';
        sherpa.writeWave(
            filename: path, samples: mixed, sampleRate: clip.sampleRate);

        final single = await _syllables(engine, _korean!, language);
        final all = await _syllables(engine, path, language);
        // ignore: avoid_print
        print('[$engine ${language.name}] Korean syllables: '
            'one sentence=$single, four sentences=$all');
        expect(single, greaterThan(0));
        expect(all, greaterThan(single * 4 * 0.85));
      });
    }
  }

  // sherpa-onnx's own limit of 6 tokens per second stopped Whisper in the middle
  // of a fast sentence.
  for (final engine in ['tiny', 'base', 'small']) {
    test('Whisper $engine reads fast Korean to the end',
        skip: _models == null || _korean == null || _fast == null
            ? 'set SPOKENLOG_TEST_MODELS, SPOKENLOG_TEST_KOREAN and '
                'SPOKENLOG_TEST_FAST'
            : false,
        timeout: const Timeout(Duration(minutes: 10)), () async {
      const language = TranscriptionLanguage.ko;
      final normal = await _syllables(engine, _korean!, language);
      final fast = await _syllables(engine, _fast!, language);
      // ignore: avoid_print
      print('[$engine] Korean syllables: normal=$normal, fast=$fast');
      expect(normal, greaterThan(0));
      expect(fast, greaterThan(normal * 0.9));
    });
  }

  for (final size in WhisperModelSize.values) {
    test('Whisper ${size.name} transcribes the whole long recording',
        skip: _skip, timeout: const Timeout(Duration(minutes: 10)), () async {
      final service = WhisperTranscriptionService(
        _FixedWhisper(size, '$_models/${size.name}'),
      );
      final short = await service.transcribeRecording(
        recording: _recording(_speech!),
        language: TranscriptionLanguage.en,
      );
      final long = await service.transcribeRecording(
        recording: _recording(_long!),
        language: TranscriptionLanguage.en,
      );

      // ignore: avoid_print
      print('[whisper ${size.name}] short words=${_words(short.text)} '
          'long words=${_words(long.text)} '
          'segments=${long.segments.length}');

      // The clip is repeated 8 times: far more than the first 30 s survives.
      expect(_words(long.text), greaterThan(_words(short.text) * 5));
      expect(long.segments.last.endSeconds, greaterThan(90));
      // Subtitle lines: several per repetition, none longer than a few seconds
      // past the piece limit, and always moving forward in time.
      expect(long.segments.length, greaterThanOrEqualTo(8));
      var previousEnd = 0.0;
      for (final segment in long.segments) {
        expect(segment.startSeconds, greaterThanOrEqualTo(previousEnd - 0.001));
        expect(segment.endSeconds, greaterThan(segment.startSeconds));
        expect(segment.endSeconds - segment.startSeconds, lessThan(13));
        previousEnd = segment.endSeconds;
      }
      // ignore: avoid_print
      print(long.segments
          .take(4)
          .map((s) => '${s.startSeconds.toStringAsFixed(1)}-'
              '${s.endSeconds.toStringAsFixed(1)} ${s.text}')
          .join('\n'));
    });
  }

  test('SenseVoice transcribes the whole long recording',
      skip: _skip, timeout: const Timeout(Duration(minutes: 10)), () async {
    final service =
        SenseVoiceTranscriptionService(_FixedSenseVoice('$_models/sv'));
    final short = await service.transcribeRecording(
      recording: _recording(_speech!),
      language: TranscriptionLanguage.en,
    );
    final long = await service.transcribeRecording(
      recording: _recording(_long!),
      language: TranscriptionLanguage.en,
    );

    // ignore: avoid_print
    print('[sensevoice] short words=${_words(short.text)} '
        'long words=${_words(long.text)} '
        'segments=${long.segments.length}');

    expect(_words(long.text), greaterThan(_words(short.text) * 5));
    expect(long.segments.last.endSeconds, greaterThan(90));
  });
}
