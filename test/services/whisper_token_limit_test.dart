import 'package:flutter_test/flutter_test.dart';
import 'package:voice_transcriber/services/whisper_model_manager.dart';
import 'package:voice_transcriber/services/whisper_transcription_service.dart';

void main() {
  test('only the sizes compared on conversations use the adaptive cuts', () {
    expect(
      WhisperModelSize.values.where(whisperUsesAdaptivePieces),
      [WhisperModelSize.base, WhisperModelSize.small],
    );
  });

  // The token counts and lengths are ones the real models gave.
  test('fast Korean may use more than 6 tokens per second', () {
    // sherpa-onnx's own limit stopped these at 27, 36 and 36 tokens.
    for (final (tokens, seconds) in [(35, 4.60), (47, 6.12), (43, 6.16)]) {
      expect(tokens, greaterThan((seconds * 6).floor()));
      expect(
        whisperStoppedAtLimit(tokenCount: tokens, seconds: seconds),
        isFalse,
        reason: '$tokens tokens in $seconds s',
      );
    }
  });

  test('text repeated over noise does not get the extra room', () {
    // Whisper small wrote "(끝-끝-끝-…" until the limit, whatever it was.
    for (final (tokens, seconds) in [(118, 11.88), (83, 8.33), (86, 8.63)]) {
      expect(
        whisperStoppedAtLimit(tokenCount: tokens, seconds: seconds),
        isTrue,
        reason: '$tokens tokens in $seconds s',
      );
    }
    // Long pieces hit sherpa-onnx's fixed limit first.
    expect(whisperStoppedAtLimit(tokenCount: 224, seconds: 28), isTrue);
  });
}
