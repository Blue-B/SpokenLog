import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../models/recording_item.dart';
import '../models/transcription_error.dart';
import '../models/transcription_language.dart';
import '../models/transcription_result.dart';
import 'local_audio_windows.dart';
import 'local_wav_input.dart';
import 'whisper_model_manager.dart';
import 'sherpa_runtime.dart';

/// Whisper drops everything past ~29.5 s. Pieces also become subtitle lines,
/// so they are kept much shorter than that.
const double _whisperMaxPieceSeconds = 12;

/// Sizes whose pieces are cut by the recording's own levels. In conversations
/// that was no worse than the plain cuts for these two; the other sizes were not
/// compared and keep the plain cuts.
bool whisperUsesAdaptivePieces(WhisperModelSize size) =>
    size == WhisperModelSize.base || size == WhisperModelSize.small;

/// sherpa-onnx stops Whisper after 6 tokens per second of audio. Korean takes
/// about one token per syllable, so fast speech lost the end of its sentences.
const int whisperTokensPerSecond = 10;

/// Whether Whisper was stopped at [whisperTokensPerSecond] instead of ending the
/// text itself. 224 is the most sherpa-onnx lets it write for one piece, and one
/// token less counts too because the two sides round the length differently.
bool whisperStoppedAtLimit({required int tokenCount, required double seconds}) {
  final limit = math.min(224, (seconds * whisperTokensPerSecond).floor());
  return tokenCount >= limit - 1;
}

class WhisperTranscriptionService {
  WhisperTranscriptionService(this._modelManager);

  final WhisperModelManager _modelManager;

  Future<TranscriptionResult> transcribeRecording({
    required RecordingItem recording,
    required TranscriptionLanguage language,
  }) async {
    if (recording.chunks.isEmpty) {
      throw const TranscriptionException(
        kind: TranscriptionErrorKind.invalidRequest,
        provider: 'Local Whisper',
        message: '전사할 녹음 파일이 없습니다.',
      );
    }

    final unsupported = recording.chunks
        .where((chunk) => !chunk.audioPath.toLowerCase().endsWith('.wav'))
        .toList();
    if (unsupported.isNotEmpty) {
      throw const TranscriptionException(
        kind: TranscriptionErrorKind.unsupportedFormat,
        provider: 'Local Whisper',
        message:
            '로컬 Whisper는 WAV 녹음만 지원합니다. '
            'WAV로 자동 변환하지 못한 파일은 클라우드 전사를 사용해 주세요.',
      );
    }

    await ensureLocalWavInputs(
      audioPaths: recording.audioPaths,
      provider: 'Local Whisper',
      containerHint: 'WAV로 변환되지 않은 파일은 클라우드 전사를 사용해 주세요.',
    );

    if (!language.supportedByWhisper) {
      throw TranscriptionException(
        kind: TranscriptionErrorKind.invalidRequest,
        provider: 'Local Whisper',
        message:
            'Whisper 다국어 모델에는 ${language.label} 언어 토큰이 없습니다. '
            '자동 감지를 사용하거나 SenseVoice를 선택해 주세요.',
      );
    }

    if (!await _modelManager.isInstalled()) {
      throw TranscriptionException(
        kind: TranscriptionErrorKind.modelNotInstalled,
        provider: 'Local Whisper',
        message:
            'Whisper ${_modelManager.size.prefix} 모델이 설치되어 있지 않습니다. '
            '전사 설정에서 모델을 먼저 다운로드해 주세요.',
      );
    }

    final paths = await _modelManager.paths();
    final request = _WhisperDecodeRequest(
      encoderPath: paths.encoder,
      decoderPath: paths.decoder,
      tokensPath: paths.tokens,
      language: language.cloudCode ?? '',
      audioPaths: recording.audioPaths,
      adaptivePieces: whisperUsesAdaptivePieces(_modelManager.size),
      // Phones: about four fast cores. PCs: 8 threads made Turbo ~28% faster than 4.
      numThreads: Platform.numberOfProcessors
          .clamp(1, Platform.isAndroid || Platform.isIOS ? 4 : 8)
          .toInt(),
    );

    try {
      final decoded = await Isolate.run(
        () => _decodeWhisperBatch(request),
      );

      final texts = <String>[];
      final segments = <TranscriptSegment>[];
      var offsetSeconds = 0.0;

      for (final chunk in decoded) {
        final text = chunk['text']?.toString().trim() ?? '';
        if (text.isNotEmpty) texts.add(text);

        final rawSegments = chunk['segments'];
        if (rawSegments is List) {
          for (final raw in rawSegments.whereType<Map>()) {
            segments.add(
              TranscriptSegment.fromJson(
                Map<String, dynamic>.from(raw),
              ).shifted(offsetSeconds),
            );
          }
        }

        offsetSeconds += (chunk['duration'] as num?)?.toDouble() ?? 0;
      }

      final text = texts.join('\n\n').trim();
      if (text.isEmpty) {
        throw const TranscriptionException(
          kind: TranscriptionErrorKind.unknown,
          provider: 'Local Whisper',
          message: 'Whisper에서 전사 결과를 만들지 못했습니다.',
        );
      }

      return TranscriptionResult(
        text: text,
        segments: segments,
        durationSeconds: offsetSeconds > 0
            ? offsetSeconds
            : recording.durationMs > 0
                ? recording.durationMs / 1000
                : null,
      );
    } on TranscriptionException {
      rethrow;
    } catch (e) {
      throw TranscriptionException(
        kind: TranscriptionErrorKind.unknown,
        provider: 'Local Whisper',
        message: 'Whisper 로컬 전사 중 오류가 발생했습니다.',
        detail: e.toString(),
      );
    }
  }
}

class _WhisperDecodeRequest {
  const _WhisperDecodeRequest({
    required this.encoderPath,
    required this.decoderPath,
    required this.tokensPath,
    required this.language,
    required this.audioPaths,
    required this.adaptivePieces,
    required this.numThreads,
  });

  final String encoderPath;
  final String decoderPath;
  final String tokensPath;
  final String language;
  final List<String> audioPaths;
  final bool adaptivePieces;
  final int numThreads;
}

List<Map<String, dynamic>> _decodeWhisperBatch(
  _WhisperDecodeRequest request,
) {
  initializeSherpaRuntime();

  final whisper = sherpa.OfflineWhisperModelConfig(
    encoder: request.encoderPath,
    decoder: request.decoderPath,
    language: request.language,
    task: 'transcribe',
    enableTokenTimestamps: true,
  );

  final model = sherpa.OfflineModelConfig(
    whisper: whisper,
    tokens: request.tokensPath,
    modelType: 'whisper',
    debug: false,
    numThreads: request.numThreads,
  );

  final recognizer = sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(model: model),
  );

  final outputs = <Map<String, dynamic>>[];

  try {
    for (final path in request.audioPaths) {
      final wave = sherpa.readWave(path);
      ensureDecodedWaveUsable(
        sampleCount: wave.samples.length,
        sampleRate: wave.sampleRate,
        provider: 'Local Whisper',
      );
      final durationSeconds = wave.sampleRate > 0
          ? wave.samples.length / wave.sampleRate
          : 0.0;

      // Whisper only reads the first 30 s of what it is given and the
      // sherpa-onnx models return no word times. So the recording is cut at
      // pauses, each piece is decoded on its own, and the piece's own start and
      // end become the subtitle times.
      final texts = <String>[];
      final segments = <Map<String, dynamic>>[];
      final planPieces = request.adaptivePieces
          ? planAdaptiveSpeechWindows
          : planSpeechWindows;
      for (final window in planPieces(
        wave.samples,
        wave.sampleRate,
        maxSeconds: _whisperMaxPieceSeconds,
      )) {
        final samples = wave.samples.sublist(window.start, window.end);
        final offset = window.start / wave.sampleRate;
        final pieceSeconds = samples.length / wave.sampleRate;
        final result = _decodeWhisperPiece(
          recognizer,
          samples,
          wave.sampleRate,
        );
        final text = _cleanWhisperText(result.text);
        if (text.isEmpty) continue;

        texts.add(text);
        final timed = _buildWhisperTimestampSegments(
          tokens: List<String>.from(result.tokens),
          timestamps:
              result.timestamps.map((value) => value.toDouble()).toList(),
          durationSeconds: pieceSeconds,
        );
        if (timed.isEmpty) {
          segments.add({
            'start': offset,
            'end': offset + pieceSeconds,
            'text': text,
          });
        } else {
          segments.addAll(
            timed.map(
              (segment) => {
                ...segment,
                'start': (segment['start'] as double) + offset,
                'end': (segment['end'] as double) + offset,
              },
            ),
          );
        }
      }

      outputs.add({
        'text': joinTranscriptPieces(texts),
        'duration': durationSeconds,
        'segments': segments,
      });
    }
  } finally {
    recognizer.free();
  }

  return outputs;
}

/// Reads one piece with room for fast speech. Speech ends on its own; what is
/// still going at the raised limit is Whisper repeating itself over noise, so
/// that piece keeps the shorter default limit and gets no longer than before.
sherpa.OfflineRecognizerResult _decodeWhisperPiece(
  sherpa.OfflineRecognizer recognizer,
  Float32List samples,
  int sampleRate,
) {
  sherpa.OfflineRecognizerResult decode({int? tokensPerSecond}) {
    final stream = recognizer.createStream();
    try {
      if (tokensPerSecond != null) {
        stream.setOption(
          key: 'max_tokens_per_second',
          value: '$tokensPerSecond',
        );
      }
      stream.acceptWaveform(samples: samples, sampleRate: sampleRate);
      recognizer.decode(stream);
      return recognizer.getResult(stream);
    } finally {
      stream.free();
    }
  }

  final result = decode(tokensPerSecond: whisperTokensPerSecond);
  return whisperStoppedAtLimit(
    tokenCount: result.tokens.length,
    seconds: samples.length / sampleRate,
  )
      ? decode()
      : result;
}

List<Map<String, dynamic>> _buildWhisperTimestampSegments({
  required List<String> tokens,
  required List<double> timestamps,
  required double durationSeconds,
}) {
  if (tokens.isEmpty ||
      timestamps.isEmpty ||
      tokens.length != timestamps.length) {
    return const [];
  }

  final segments = <Map<String, dynamic>>[];
  final buffer = StringBuffer();
  double? segmentStart;
  var segmentEnd = 0.0;
  var previousTimestamp = -1.0;

  void flush() {
    final start = segmentStart;
    final text = _cleanWhisperText(buffer.toString());
    if (start == null || text.isEmpty) {
      buffer.clear();
      segmentStart = null;
      return;
    }

    final safeEnd = segmentEnd > start
        ? segmentEnd
        : (start + 0.5).clamp(0.0, durationSeconds).toDouble();

    segments.add({
      'start': start,
      'end': safeEnd,
      'text': text,
    });
    buffer.clear();
    segmentStart = null;
  }

  for (var i = 0; i < tokens.length; i++) {
    final token = _cleanWhisperToken(tokens[i]);
    if (token.isEmpty) continue;

    final start = timestamps[i].clamp(0.0, durationSeconds).toDouble();
    final next = i + 1 < timestamps.length
        ? timestamps[i + 1].clamp(start, durationSeconds).toDouble()
        : durationSeconds > start
            ? durationSeconds
            : start + 0.5;

    final hasLargeGap =
        previousTimestamp >= 0 && start - previousTimestamp > 1.5;
    final tooLong = segmentStart != null && start - segmentStart! >= 7.0;

    if ((hasLargeGap || tooLong) && buffer.isNotEmpty) {
      flush();
    }

    segmentStart ??= start;
    buffer.write(token);
    segmentEnd = next;
    previousTimestamp = start;

    if (_endsWhisperSentence(token)) {
      flush();
    }
  }

  if (buffer.isNotEmpty) flush();
  return segments;
}

String _cleanWhisperToken(String token) {
  return token
      .replaceAll(RegExp(r'<\|[^>]+\|>'), '')
      .replaceAll('Ġ', ' ')
      .replaceAll('▁', ' ')
      .replaceAll('Ċ', '\n');
}

String _cleanWhisperText(String value) {
  return value
      .replaceAll(RegExp(r'<\|[^>]+\|>'), '')
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .replaceAll(RegExp(r'\s*\n\s*'), ' ')
      .trim();
}

bool _endsWhisperSentence(String token) {
  final value = token.trimRight();
  return value.endsWith('.') ||
      value.endsWith('?') ||
      value.endsWith('!') ||
      value.endsWith('。') ||
      value.endsWith('？') ||
      value.endsWith('！');
}
