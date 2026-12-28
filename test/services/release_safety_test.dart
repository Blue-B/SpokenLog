import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:voice_transcriber/models/recording_item.dart';
import 'package:voice_transcriber/models/transcription_language.dart';
import 'package:voice_transcriber/models/transcription_result.dart';
import 'package:voice_transcriber/services/cloudflare_transcription_service.dart';
import 'package:voice_transcriber/services/local_wav_input.dart';
import 'package:voice_transcriber/services/recording_service.dart';
import 'package:voice_transcriber/services/library_backup.dart';
import 'package:voice_transcriber/services/groq_transcription_service.dart';
import 'package:voice_transcriber/services/wav_upload_chunk_service.dart';

Uint8List wav({
  int seconds = 1,
  int rate = 16000,
  int channels = 1,
  int? declaredSize,
}) {
  final size = seconds * rate * channels * 2;
  final bytes = Uint8List(44 + size);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, ascii.encode('RIFF'));
  data.setUint32(4, 36 + (declaredSize ?? size), Endian.little);
  bytes.setRange(8, 16, ascii.encode('WAVEfmt '));
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * channels * 2, Endian.little);
  data.setUint16(32, channels * 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, ascii.encode('data'));
  data.setUint32(40, declaredSize ?? size, Endian.little);
  return bytes;
}

RecordingItem item(List<File> files, {int durationMs = 0}) => RecordingItem(
  id: 'fixture',
  createdAt: DateTime(2026),
  storagePath: files.first.parent.path,
  chunks: files
      .map((f) => RecordingChunk(audioPath: f.path, durationMs: durationMs))
      .toList(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const recordChannel = MethodChannel('com.llfbandit.record/messages');
  late Directory root;
  late RecordingService service;
  var recording = false;
  var failMetadata = false;
  var starts = 0;
  String? audioPath;
  Completer<void>? permissionGate;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('spokenlog-release-test-');
    recording = false;
    failMetadata = false;
    starts = 0;
    audioPath = null;
    permissionGate = null;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => root.path,
    );
    messenger.setMockMethodCallHandler(recordChannel, (call) async {
      switch (call.method) {
        case 'create':
          final id = (call.arguments as Map)['recorderId'];
          messenger.setMockMethodCallHandler(
            MethodChannel('com.llfbandit.record/events/$id'),
            (_) async => null,
          );
          return null;
        case 'hasPermission':
          await permissionGate?.future;
          return true;
        case 'isRecording':
          return recording;
        case 'start':
          starts++;
          audioPath = (call.arguments as Map)['path'] as String;
          await File(audioPath!).writeAsBytes(wav());
          recording = true;
          if (failMetadata) {
            await Directory(
              '${File(audioPath!).parent.path}/session.json',
            ).create();
          }
          return null;
        case 'stop':
          recording = false;
          return audioPath;
        case 'dispose':
          recording = false;
          return null;
        default:
          return null;
      }
    });
    service = RecordingService();
  });
  tearDown(() async {
    await service.dispose();
    messenger.setMockMethodCallHandler(recordChannel, null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await root.delete(recursive: true);
  });

  test('high-rate stereo WAV parts stay within the upload limit', () async {
    final source = await File(
      '${root.path}/stereo.wav',
    ).writeAsBytes(wav(seconds: 180, rate: 48000, channels: 2));
    final prepared = await WavUploadChunkService().prepare(item([source]));
    try {
      expect(prepared.files.length, greaterThan(1));
      for (final part in prepared.files) {
        expect(
          await File(part.path).length(),
          lessThanOrEqualTo(WavUploadChunkService.maxUploadBytes),
        );
        expect(await localWavProblem(part.path), isNull);
      }
      expect(
        prepared.files.fold<double>(0, (n, f) => n + f.durationSeconds),
        closeTo(180, 0.001),
      );
    } finally {
      await prepared.cleanup();
    }
  });

  test(
    'Cloudflare offsets include trailing silence and unknown WAV duration',
    () async {
      final first = await File(
        '${root.path}/first.wav',
      ).writeAsBytes(wav(seconds: 10));
      final second = await File(
        '${root.path}/second.wav',
      ).writeAsBytes(wav(seconds: 10));
      var requests = 0;
      final result = await http.runWithClient(
        () => CloudflareTranscriptionService().transcribeRecording(
          recording: item([first, second]),
          accountId: 'test-only',
          apiToken: 'not-a-secret',
          language: TranscriptionLanguage.auto,
        ),
        () => MockClient((_) async {
          requests++;
          return http.Response(
            jsonEncode({
              'result': {
                'text': 'speech',
                'segments': [
                  {'text': 'speech', 'start': 1, 'end': 5},
                ],
              },
            }),
            200,
          );
        }),
      );
      expect(requests, 2);
      expect(result.segments.last.startSeconds, 11);
      expect(result.durationSeconds, 20);
    },
  );

  test('metadata failure after microphone start stops recording', () async {
    failMetadata = true;
    await expectLater(service.start(), throwsA(isA<FileSystemException>()));
    expect(recording, isFalse);
    expect(await File(audioPath!).exists(), isTrue);
  });

  test(
    'rapid sessions get different directories and preserve first audio',
    () async {
      final first = await service.start();
      final firstPath = audioPath!;
      await service.stop();
      final second = await service.start();
      await service.stop();
      expect(second, isNot(first));
      expect(await File(firstPath).exists(), isTrue);
      expect((await service.loadRecordings()).length, 2);
    },
  );

  test('concurrent start while permission is pending is rejected', () async {
    permissionGate = Completer<void>();
    final first = service.start();
    final second = service.start();
    final rejection = expectLater(second, throwsException);
    permissionGate!.complete();
    await first;
    await rejection;
    expect(starts, 1);
    await service.stop();
  });

  for (final declared in [0, 0x7fffffff]) {
    test(
      'interrupted WAV size $declared is repaired before recovery',
      () async {
        final dir = await Directory(
          '${root.path}/recordings/interrupted',
        ).create(recursive: true);
        final file = await File(
          '${dir.path}/recording.wav',
        ).writeAsBytes(wav(declaredSize: declared));
        await File('${dir.path}/session.json').writeAsString(
          jsonEncode({
            'id': 'interrupted',
            'state': 'recording',
            'chunks': [
              {'file': 'recording.wav', 'durationMs': 0},
            ],
          }),
        );
        expect(await localWavProblem(file.path), isNotNull);
        final recovered = (await service.loadRecordings()).single;
        expect(recovered.durationMs, 1000);
        expect(await localWavProblem(file.path), isNull);
      },
    );
  }

  test(
    'stop metadata failure clears active state and allows a new session',
    () async {
      await service.start();
      final metadata = File('${File(audioPath!).parent.path}/session.json');
      await metadata.delete();
      await Directory(metadata.path).create();
      await expectLater(service.stop(), throwsA(isA<FileSystemException>()));
      expect(recording, isFalse);
      await service.start();
      await service.stop();
      expect(starts, 2);
    },
  );

  test(
    'repair preserves the original and leaves unrelated malformed WAVs alone',
    () async {
      final original = wav(declaredSize: 0);
      final file = await File(
        '${root.path}/interrupted.wav',
      ).writeAsBytes(original);
      expect(await repairInterruptedWav(file), isTrue);
      expect(
        await File('${file.path}.recovery-original').readAsBytes(),
        original,
      );
      final invalid = await File(
        '${root.path}/invalid.wav',
      ).writeAsBytes(Uint8List(44));
      expect(await repairInterruptedWav(invalid), isFalse);
      expect(await invalid.readAsBytes(), Uint8List(44));
    },
  );

  test('failed split removes already-prepared temporary files', () async {
    final first = await File(
      '${root.path}/first.wav',
    ).writeAsBytes(wav(seconds: 800));
    final invalid = await File(
      '${root.path}/invalid.wav',
    ).writeAsBytes(Uint8List(WavUploadChunkService.maxUploadBytes + 1));
    await expectLater(
      WavUploadChunkService().prepare(item([first, invalid])),
      throwsException,
    );
    expect(await root.list().where((e) => e is Directory).toList(), isEmpty);
  });

  for (final legacy in [false, true]) {
    test('JSON keeps transcript and segments consistent (legacy=$legacy)', () async {
      final directory = await Directory('${root.path}/recordings/session')
          .create(recursive: true);
      final audio = await File(legacy
              ? '${root.path}/recordings/legacy.wav'
              : '${directory.path}/recording.wav')
          .writeAsBytes(wav());
      if (legacy) await directory.delete();
      final fixture = RecordingItem(
        id: 'fixture',
        createdAt: DateTime(2026),
        chunks: [RecordingChunk(audioPath: audio.path, durationMs: 1000)],
        storagePath: legacy ? audio.path : directory.path,
        isLegacy: legacy,
      );
      const result = TranscriptionResult(
        text: 'new transcript',
        segments: [TranscriptSegment(
          startSeconds: 0, endSeconds: 1, text: 'new transcript', speaker: 0,
        )],
        speakerLabels: {0: 'Speaker'},
      );
      await File(fixture.transcriptPath).writeAsString('stale text');
      await File(fixture.transcriptJsonPath)
          .writeAsString(jsonEncode(result.toJson()));
      final loaded = (await service.loadRecordings()).single;
      expect(loaded.transcript, result.text);
      expect(loaded.segments.single.text, result.text);
      expect(loaded.speakerLabels, result.speakerLabels);
    });
  }

  test('WAV import stores duration and preserves the source', () async {
    final source = await File('${root.path}/source.wav')
        .writeAsBytes(wav(seconds: 7, rate: 48000, channels: 2));
    final original = await source.readAsBytes();
    final imported = await service.importAudioFile(source.path);
    expect(imported.durationMs, 7000);
    final metadata = jsonDecode(await File(imported.metadataPath).readAsString());
    expect(metadata['chunks'][0]['durationMs'], 7000);
    expect((await service.loadRecordings()).single.durationMs, 7000);
    expect(await source.readAsBytes(), original);
    expect(await File(imported.audioPaths.single).readAsBytes(), original);
  });

  test('old zero-duration imports and legacy WAVs load without rewriting files', () async {
    final source = await File('${root.path}/source.wav')
        .writeAsBytes(wav(seconds: 7));
    final imported = await service.importAudioFile(source.path);
    final metadataFile = File(imported.metadataPath);
    final metadata = jsonDecode(await metadataFile.readAsString());
    metadata['chunks'][0]['durationMs'] = 0;
    final originalMetadata = jsonEncode(metadata);
    await metadataFile.writeAsString(originalMetadata);
    final legacy = await File('${root.path}/recordings/legacy.wav')
        .writeAsBytes(wav(seconds: 2));
    final loaded = await service.loadRecordings();
    expect(loaded.firstWhere((r) => r.id == imported.id).durationMs, 7000);
    expect(loaded.firstWhere((r) => r.isLegacy).durationMs, 2000);
    expect(await metadataFile.readAsString(), originalMetadata);
    expect(await legacy.readAsBytes(), wav(seconds: 2));
  });

  test('unknown or invalid audio duration does not prevent import', () async {
    for (final extension in ['wav', 'mp3']) {
      final source = await File('${root.path}/unknown.$extension')
          .writeAsBytes([1, 2, 3]);
      final imported = await service.importAudioFile(source.path);
      expect(imported.durationMs, 0);
      expect(await File(imported.audioPaths.single).readAsBytes(), [1, 2, 3]);
    }
  });

  test('failed JSON replacement preserves the previous text copy', () async {
    final source = await File('${root.path}/source.wav').writeAsBytes(wav());
    final recordingItem = await service.importAudioFile(source.path);
    await File(recordingItem.transcriptPath).writeAsString('previous text');
    await Directory(recordingItem.transcriptJsonPath).create();
    await expectLater(
      service.saveTranscript(recordingItem,
        const TranscriptionResult(text: 'new text', segments: [])),
      throwsA(isA<FileSystemException>()),
    );
    expect(await File(recordingItem.transcriptPath).readAsString(),
        'previous text');
  });

  test('a failed TXT copy does not discard the committed transcript', () async {
    final source = await File('${root.path}/source.wav').writeAsBytes(wav());
    final recordingItem = await service.importAudioFile(source.path);
    await Directory(recordingItem.transcriptPath).create();
    await service.saveTranscript(recordingItem,
        const TranscriptionResult(text: 'saved JSON', segments: []));
    expect((await service.loadRecordings()).single.transcript, 'saved JSON');
  });

  test('old TXT-only recordings still load', () async {
    final source = await File('${root.path}/source.wav').writeAsBytes(wav());
    final recordingItem = await service.importAudioFile(source.path);
    await File(recordingItem.transcriptPath).writeAsString('old text');
    expect((await service.loadRecordings()).single.transcript, 'old text');
    await File(recordingItem.transcriptJsonPath).writeAsString('{broken JSON');
    expect((await service.loadRecordings()).single.transcript, 'old text');
  });

  test('an empty committed JSON does not resurrect stale TXT content', () async {
    final source = await File('${root.path}/source.wav').writeAsBytes(wav());
    final recordingItem = await service.importAudioFile(source.path);
    await File(recordingItem.transcriptPath).writeAsString('old text');
    await File(recordingItem.transcriptJsonPath).writeAsString(
        jsonEncode(const TranscriptionResult(text: '', segments: []).toJson()));
    expect((await service.loadRecordings()).single.transcript, isEmpty);
  });

  test('restore after a clean install keeps dates, audio, edits, groups and Trash', () async {
    final source = await File('${root.path}/회의.wav').writeAsBytes(wav(seconds: 40));
    final date = DateTime(2024, 3, 9, 14, 20);
    await source.setLastModified(date);
    final first = await service.importAudioFile(source.path);
    expect(first.createdAt, date);
    final folder = await service.createCollection('프로젝트');
    await service.renameRecording(first, '첫 회의');
    await service.setCollection(first, folder.id);
    await service.setFavorite(first, true);
    await service.saveTranscript(first, const TranscriptionResult(
      text: '내용 수정', speakerLabels: {0: '담당자'},
      segments: [TranscriptSegment(startSeconds: 5, endSeconds: 7, text: '내용 수정', speaker: 0)],
    ));
    final second = await service.importAudioFile(source.path);
    await service.moveToTrash(second);
    final library = await service.backupRoot();
    final zip = File('${root.path}/outside.zip');
    await LibraryBackup.export(zip, await service.loadRecordings(), await service.loadCollections());
    await library.rename('${root.path}/old-install');
    final fresh = await service.backupRoot();
    expect(await service.loadRecordings(), isEmpty);
    expect(await LibraryBackup.restore(zip, fresh, {}), (added: 2, skipped: 0));
    final restored = await service.loadRecordings();
    final meeting = restored.singleWhere((r) => !r.isDeleted);
    expect(meeting.createdAt, date);
    expect(meeting.title, '첫 회의');
    expect(meeting.isFavorite, isTrue);
    expect(meeting.collectionId, (await service.loadCollections()).single.id);
    expect(meeting.transcript, '내용 수정');
    expect(meeting.speakerLabels, {0: '담당자'});
    expect(meeting.segments.single.startSeconds, 5);
    expect(await File(meeting.audioPaths.single).readAsBytes(), await source.readAsBytes());
    expect(restored.singleWhere((r) => r.isDeleted).id, second.id);
    await service.renameRecording(meeting, '새 제목');
    final ids = restored.map((r) => r.id).toSet();
    expect(await LibraryBackup.restore(zip, fresh, ids), (added: 0, skipped: 2));
    expect((await service.loadRecordings()).singleWhere((r) => !r.isDeleted).title, '새 제목');
  });

  test('a damaged second audio entry commits nothing; legacy TXT also restores', () async {
    final library = await service.backupRoot();
    for (final name in ['a', 'b']) {
      final file = await File('${library.path}/$name.wav').writeAsBytes(wav());
      await File('${file.path}.txt').writeAsString('legacy');
    }
    final zip = File('${root.path}/legacy.zip');
    await LibraryBackup.export(zip, await service.loadRecordings(), []);
    final original = await zip.readAsBytes();
    final damaged = Uint8List.fromList(original);
    final secondHeader = latin1.decode(damaged).lastIndexOf('RIFF');
    expect(secondHeader, greaterThan(0));
    damaged[secondHeader] ^= 1;
    await zip.writeAsBytes(damaged);
    final fresh = await library.parent.createTemp('empty-');
    await expectLater(LibraryBackup.restore(zip, fresh, {}), throwsFormatException);
    expect(await fresh.list().toList(), isEmpty);
    await zip.writeAsBytes(original);
    await library.rename('${root.path}/old');
    await LibraryBackup.restore(zip, await service.backupRoot(), {});
    expect((await service.loadRecordings()).map((r) => r.transcript), ['legacy', 'legacy']);
  });

  test('backups exclude unrelated files and reject extra paths without writing', () async {
    final source = await File('${root.path}/in.wav').writeAsBytes(wav());
    final recording = await service.importAudioFile(source.path);
    await File('${recording.storagePath}/unrelated.txt').writeAsString('not a transcript');
    final zip = File('${root.path}/outside.zip');
    await LibraryBackup.export(zip, [recording], []);
    final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
    expect(archive.files.map((f) => f.name), ['audio/0/0.wav', 'spokenlog.json']);
    archive.addFile(ArchiveFile.string('../outside.txt', 'not allowed')
      ..compression = CompressionType.none);
    await zip.writeAsBytes(ZipEncoder().encode(archive));
    final empty = await root.createTemp('fresh-');
    await expectLater(LibraryBackup.restore(zip, empty, {}), throwsFormatException);
    expect(empty.listSync(), isEmpty);
    expect(File('${root.path}/outside.txt').existsSync(), isFalse);
  });

  test('different legacy files with the same name coexist; duplicate IDs fail export', () async {
    final library = await service.backupRoot();
    final file = await File('${library.path}/meeting.wav').writeAsBytes(wav());
    final first = (await service.loadRecordings()).single;
    final zip = File('${root.path}/one.zip');
    await expectLater(LibraryBackup.export(zip, [first, first], []), throwsFormatException);
    await LibraryBackup.export(zip, [first], []);
    await file.writeAsBytes(wav(seconds: 3));
    final second = (await service.loadRecordings()).single;
    final ids = {await LibraryBackup.portableId(second)};
    expect(await LibraryBackup.restore(zip, library, ids), (added: 1, skipped: 0));
    final both = await service.loadRecordings();
    expect(both, hasLength(2));
    final all = await Future.wait(both.map(LibraryBackup.portableId));
    expect(await LibraryBackup.restore(zip, library, all.toSet()), (added: 0, skipped: 1));
  });

  test('Groq accepts a silent part without losing the next timestamp', () async {
    final first = await File('${root.path}/1.wav').writeAsBytes(wav());
    final next = await File('${root.path}/2.wav').writeAsBytes(wav());
    var part = 0;
    final result = await http.runWithClient(
      () => GroqTranscriptionService().transcribeRecording(
        recording: item([first, next]), apiKey: 'test', model: 'test',
        language: TranscriptionLanguage.auto),
      () => MockClient((_) async => http.Response(part++ == 0
          ? '{"text":"","duration":3}'
          : '{"text":"ok","segments":[{"text":"ok","start":1,"end":2}]}', 200)),
    );
    expect(result.text, 'ok');
    expect(result.segments.single.startSeconds, 4);
  });

  test('reload does not recover the currently active recording', () async {
    await service.start();
    final metadata = File('${File(audioPath!).parent.path}/session.json');
    expect(await service.loadRecordings(), isEmpty);
    final live = RecordingItem(
      id: 'live',
      storagePath: metadata.parent.path,
      createdAt: DateTime.now(),
      chunks: [RecordingChunk(audioPath: audioPath!, durationMs: 1)],
    );
    await expectLater(service.moveToTrash(live), throwsStateError);
    await expectLater(service.permanentlyDeleteRecording(live), throwsStateError);
    expect(jsonDecode(await metadata.readAsString())['state'], 'recording');
    await service.stop();
    expect(await service.loadRecordings(), hasLength(1));
  });
}
