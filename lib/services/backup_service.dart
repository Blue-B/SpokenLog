import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/recording_collection.dart';
import '../models/recording_item.dart';
import 'library_backup.dart';
import 'recording_service.dart';

/// Manual snapshots are independent of automatic ones. Only the user can
/// grant a folder; the grant and its history never go into a portable ZIP.
class BackupService {
  static const _channel = MethodChannel('spokenlog_audio');
  static const _storage = FlutterSecureStorage();
  static const _key = 'spokenlog_backup_destination';
  Timer? _timer;
  bool running = false;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  Future<Map<String, dynamic>?> status() async {
    if (!Platform.isAndroid) return null;
    final raw = await _storage.read(key: _key);
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<bool> enable() async {
    final tree = await _channel.invokeMethod<String>('chooseBackupFolder');
    if (tree == null) return false;
    await _storage.write(key: _key, value: jsonEncode({'tree': tree}));
    return true;
  }

  Future<void> disable() async {
    _timer?.cancel();
    final state = await status();
    if (state == null) return;
    await _storage.delete(key: _key);
    try {
      await _channel.invokeMethod<void>('forgetBackupFolder', {
        'tree': state['tree'],
      });
    } on PlatformException {
      // Revoked or moved folders must still be removable from settings.
    }
  }

  // Batch imports/transcriptions may cause many reloads. Coalesce them and
  // never let a failed backup turn a successful recording into an error.
  void schedule(
    List<RecordingItem> items,
    List<RecordingCollection> groups, {
    required DateTime captured,
    required bool Function() busy,
    required void Function() onFailure,
  }) {
    if (!Platform.isAndroid || _disposed) return;
    _timer?.cancel();
    if (items.isEmpty) return;
    _timer = Timer(const Duration(seconds: 3), () async {
      if (running || busy()) {
        schedule(
          items,
          groups,
          captured: captured,
          busy: busy,
          onFailure: onFailure,
        );
        return;
      }
      try {
        await automatic(items, groups, captured: captured);
      } catch (_) {
        if (!_disposed) onFailure();
      }
    });
  }

  Future<void> automatic(
    List<RecordingItem> items,
    List<RecordingCollection> groups, {
    required DateTime captured,
  }) async {
    _timer?.cancel();
    if (items.isEmpty || running) return;
    running = true;
    try {
      final state = await status();
      if (state == null) return;
      // Retry unfinished work on the next launch without re-copying an
      // unchanged library every time the app opens.
      final groupHash = sha256
          .convert(utf8.encode(jsonEncode(groups)))
          .toString();
      final previous = DateTime.tryParse(state['saved'] ?? '');
      if (previous != null &&
          state['count'] == items.length &&
          state['groups'] == groupHash) {
        var changed = false;
        for (final item in items) {
          for (final path in [
            item.metadataPath,
            item.transcriptJsonPath,
            item.transcriptPath,
            ...item.audioPaths,
          ]) {
            if ((await File(path).stat()).modified.isAfter(previous)) {
              changed = true;
              break;
            }
          }
          if (changed) break;
        }
        if (!changed) return;
      }
      await _withZip(items, groups, (file) async {
        final result = await _channel
            .invokeMapMethod<String, String>('autoBackup', {
              'path': file.path,
              'tree': state['tree'],
              'name': 'Auto-${file.uri.pathSegments.last}',
              'oldUri': state['previous']?['uri'],
              'oldDigest': state['previous']?['digest'],
            });
        if (result == null) {
          throw const FileSystemException('Incomplete backup');
        }
        await _storage.write(
          key: _key,
          value: jsonEncode({
            'tree': state['tree'],
            // Save the time before the library was read, not after the debounce.
            'saved': captured.toUtc().toIso8601String(),
            'count': items.length,
            'groups': groupHash,
            'latest': result,
            'previous': state['latest'],
          }),
        );
        return true;
      });
    } finally {
      running = false;
    }
  }

  Future<bool> _withZip(
    List<RecordingItem> items,
    List<RecordingCollection> groups,
    Future<bool> Function(File) save,
  ) async {
    final temp = await (await getTemporaryDirectory()).createTemp(
      'spokenlog-backup-',
    );
    try {
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      final file = File('${temp.path}/SpokenLog-$stamp.zip');
      await LibraryBackup.export(file, items, groups);
      return await save(file);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<bool> save(
    List<RecordingItem> items,
    List<RecordingCollection> groups,
    Rect? origin,
  ) => _withZip(items, groups, (file) async {
    final name = file.uri.pathSegments.last;
    if (Platform.isAndroid) {
      return await _channel.invokeMethod<bool>('saveBackup', {
            'name': name,
            'path': file.path,
          }) ??
          false;
    }
    if (Platform.isIOS) {
      final share = await SharePlus.instance.share(
        ShareParams(files: [XFile(file.path)], sharePositionOrigin: origin),
      );
      return share.status == ShareResultStatus.success;
    }
    final folder = await FilePicker.getDirectoryPath();
    if (folder == null) return false;
    final target = File('$folder/$name');
    await target.create(exclusive: true);
    await file.copy(target.path);
    return true;
  });

  Future<({int added, int skipped})?> restore(RecordingService service) async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (files.isEmpty || files.first.path == null) return null;
    final file = File(files.first.path!);
    try {
      final root = await service.backupRoot();
      final ids = <String>{};
      for (final item in await service.loadRecordings()) {
        ids.add(await LibraryBackup.portableId(item));
      }
      return await LibraryBackup.restore(file, root, ids);
    } finally {
      // Android file_picker returns its own timestamped copy. Don't clear
      // other picker data, or touch a source selected on desktop.
      if (Platform.isAndroid) {
        try {
          final cache = await getTemporaryDirectory();
          final slot = file.parent.path.split(Platform.pathSeparator).last;
          // Android may report the same directory as /data/data or /data/user/0.
          if (int.tryParse(slot) != null &&
              await FileSystemEntity.identical(
                file.parent.parent.path,
                '${cache.path}/file_picker',
              ) &&
              !await FileSystemEntity.isLink(file.parent.path)) {
            await file.delete();
          }
        } on FileSystemException {
          // Cache eviction is best effort.
        }
      }
    }
  }
}
