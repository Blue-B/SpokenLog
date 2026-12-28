import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

import 'recording_service.dart';

import '../models/recording_collection.dart';
import '../models/recording_item.dart';
import '../models/transcription_result.dart';
import '../utils/atomic_file.dart';

/// Only library data crosses the boundary. No absolute paths, settings, tokens,
/// downloaded models or temporary files. Legacy recordings become sessions.
class LibraryBackup {
  static const _index = 'spokenlog.json';
  static const _indexLimit = 32 * 1024 * 1024;
  static const _collections = '.spokenlog_collections.json';

  // Legacy IDs are just filenames; two devices may each have a different
  // recording named 'meeting.wav'. Identify these by name and audio together.
  static Future<String> portableId(RecordingItem item) async {
    if (!item.isLegacy) return item.id;
    final hash = await sha256
        .bind(File(item.audioPaths.single).openRead())
        .first;
    return 'legacy_${sha256.convert(utf8.encode('${item.id}:$hash'))}';
  }

  static Future<void> export(
    File target,
    List<RecordingItem> items,
    List<RecordingCollection> collections,
  ) => Isolate.run(() async {
    final ids = <String>{};
    final rows = <Map<String, dynamic>>[];
    final output = OutputFileStream(target.path);
    try {
      final zip = ZipEncoder()..startEncode(output);
      for (final item in items) {
        final id = await portableId(item);
        _check(id.isNotEmpty && ids.add(id));
        final chunks = <Map<String, dynamic>>[];
        for (final chunk in item.chunks) {
          final file = File(chunk.audioPath);
          _check(
            FileSystemEntity.typeSync(file.path, followLinks: false) ==
                FileSystemEntityType.file,
          );
          final ext = _extension(chunk.fileName.split('.').last.toLowerCase());
          final name = 'audio/${rows.length}/${chunks.length}.$ext';
          final input = InputFileStream(file.path);
          try {
            // CompressionType.none is essential: even deflate level 0 buffers
            // a complete recording in memory in archive 4.x.
            zip.add(
              ArchiveFile.stream(name, input)
                ..compression = CompressionType.none,
              autoClose: false,
            );
          } finally {
            input.closeSync();
          }
          _check(chunk.durationMs >= 0 && chunk.durationMs < 1 << 48);
          chunks.add({'extension': ext, 'durationMs': chunk.durationMs});
        }
        _check(chunks.isNotEmpty);
        rows.add({
          'id': id,
          'title': item.title,
          'createdAt': item.createdAt.toIso8601String(),
          'collectionId': item.collectionId,
          'isFavorite': item.isFavorite,
          'deletedAt': item.deletedAt?.toIso8601String(),
          'chunks': chunks,
          if (item.transcript != null)
            'transcript': TranscriptionResult(
              text: item.transcript!,
              segments: item.segments,
              speakerLabels: item.speakerLabels,
              durationSeconds: item.durationMs / 1000,
            ).toJson(),
        });
      }
      final bytes = utf8.encode(
        jsonEncode({
          'spokenlog': 1,
          'recordings': rows,
          'collections': collections.map((c) => c.toJson()).toList(),
        }),
      );
      _check(bytes.length <= _indexLimit);
      zip.add(
        ArchiveFile.bytes(_index, bytes)..compression = CompressionType.none,
      );
      zip.endEncode();
    } finally {
      output.closeSync();
    }
  });

  static void _check(bool ok) {
    if (!ok) {
      throw const FormatException('Invalid or unsupported SpokenLog backup');
    }
  }

  static String _extension(String ext) {
    _check(RecordingService.supportedImportExtensions.contains(ext));
    return ext;
  }

  // Read raw STORE entries only. No generic extract-to-disk, no expansion,
  // and never interpret a ZIP name, title or recording id as a disk path.
  static Map<String, ZipFileHeader> _entries(InputFileStream input) {
    final length = input.length;
    final directory = ZipDirectory()..read(input);
    final entries = <String, ZipFileHeader>{};
    var total = 0;
    for (final h in directory.fileHeaders) {
      final f = h.file!;
      total += h.uncompressedSize;
      _check(
        h.compressionMethod == 0 &&
            f.compressionMethod == CompressionType.none &&
            h.generalPurposeBitFlag & 1 == 0 &&
            f.flags & 1 == 0 &&
            (h.externalFileAttributes >> 16) & 0xf000 != 0xa000 &&
            h.filename == f.filename &&
            h.crc32 == f.crc32 &&
            h.uncompressedSize >= 0 &&
            h.uncompressedSize == h.compressedSize &&
            h.uncompressedSize == f.getStream(decompress: false).length &&
            total <= length &&
            !entries.containsKey(h.filename),
      );
      entries[h.filename] = h;
    }
    _check(
      entries.length == directory.totalCentralDirectoryEntries &&
          entries.containsKey(_index),
    );
    return entries;
  }

  static void _copy(ZipFileHeader entry, File? target) {
    final input = entry.file!.getStream(decompress: false);
    final output = target?.openSync(mode: FileMode.write);
    try {
      var crc = 0;
      while (!input.isEOS) {
        final bytes = input
            .readBytes(min(input.length, 1024 * 1024))
            .toUint8List();
        _check(bytes.isNotEmpty);
        crc = getCrc32(bytes, crc);
        output?.writeFromSync(bytes);
      }
      _check(crc == entry.crc32);
      output?.flushSync();
    } finally {
      output?.closeSync();
    }
  }

  static Future<({int added, int skipped})> restore(
    File source,
    Directory root,
    Set<String> existingIds,
  ) => Isolate.run(() async {
    _check(
      FileSystemEntity.typeSync(root.path, followLinks: false) ==
          FileSystemEntityType.directory,
    );
    final staging = root.createTempSync('.restore-');
    try {
      final input = InputFileStream(source.path);
      final sessions = <Directory>[];
      final collections = File('${root.path}/$_collections');
      final groups = <String, RecordingCollection>{};
      var skipped = 0;
      var newGroups = false;
      try {
        final entries = _entries(input);
        final index = entries.remove(_index)!;
        _check(index.uncompressedSize <= _indexLimit);
        final bytes = index.file!.getStream(decompress: false).toUint8List();
        _check(getCrc32(bytes) == index.crc32);
        final data = jsonDecode(utf8.decode(bytes)) as Map;
        _check(data['spokenlog'] == 1);
        if (collections.existsSync()) {
          _check(
            FileSystemEntity.typeSync(collections.path, followLinks: false) ==
                FileSystemEntityType.file,
          );
          for (final row
              in jsonDecode(collections.readAsStringSync()) as List) {
            _check(
              row['id'] is String &&
                  row['name'] is String &&
                  row['createdAt'] is String,
            );
            final group = RecordingCollection.fromJson(row);
            _check(!groups.containsKey(group.id));
            groups[group.id] = group;
          }
        }
        for (final row in data['collections'] as List) {
          _check(row['id'] is String && row['name'] is String);
          final group = RecordingCollection.fromJson(row);
          if (!groups.containsKey(group.id)) {
            newGroups = true;
            groups[group.id] = group;
          }
        }
        final ids = <String>{};
        final rows = data['recordings'] as List;
        for (var i = 0; i < rows.length; i++) {
          final row = rows[i] as Map<String, dynamic>;
          final id = row['id'] as String;
          _check(id.isNotEmpty && ids.add(id));
          final created = DateTime.parse(row['createdAt']);
          final deleted = row['deletedAt'] == null
              ? null
              : DateTime.parse(row['deletedAt']);
          final skip = existingIds.contains(id);
          final dir = skip ? null : staging.createTempSync('restored_');
          final chunks = row['chunks'] as List;
          _check(chunks.isNotEmpty);
          final parts = <Map<String, dynamic>>[];
          for (var j = 0; j < chunks.length; j++) {
            final ext = _extension(chunks[j]['extension']);
            final duration = chunks[j]['durationMs'] as int;
            _check(duration >= 0 && duration < 1 << 48);
            final entry = entries.remove('audio/$i/$j.$ext');
            _check(entry != null);
            final name = 'part_${j.toString().padLeft(8, '0')}.$ext';
            _copy(entry!, dir == null ? null : File('${dir.path}/$name'));
            parts.add({'file': name, 'durationMs': duration});
          }
          if (dir == null) {
            skipped++;
            continue;
          }
          final metadata = {
            'version': 5,
            'id': id,
            'title': row['title'] as String?,
            'createdAt': created.toIso8601String(),
            'state': 'completed',
            'collectionId': row['collectionId'] as String?,
            'isFavorite': row['isFavorite'] == true,
            'deletedAt': deleted?.toIso8601String(),
            'chunks': parts,
          };
          File(
            '${dir.path}/session.json',
          ).writeAsStringSync(jsonEncode(metadata), flush: true);
          if (row['transcript'] != null) {
            final result = TranscriptionResult.fromJson(row['transcript']);
            File(
              '${dir.path}/transcript.json',
            ).writeAsStringSync(jsonEncode(result.toJson()), flush: true);
            File('${dir.path}/transcript.txt').writeAsStringSync(result.text);
          }
          sessions.add(dir);
        }
        _check(entries.isEmpty);
      } finally {
        input.closeSync();
      }
      // Validate the entire file before publishing any sessions. Each move is
      // atomic; retrying after an interrupted commit skips ids already present.
      if (newGroups) {
        await writeStringAtomically(
          collections,
          jsonEncode(groups.values.toList()),
        );
      }
      for (final dir in sessions) {
        final name = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
        final target = '${root.path}/$name';
        _check(
          FileSystemEntity.typeSync(target, followLinks: false) ==
              FileSystemEntityType.notFound,
        );
        dir.renameSync(target);
      }
      return (added: sessions.length, skipped: skipped);
    } finally {
      staging.deleteSync(recursive: true);
    }
  });
}
