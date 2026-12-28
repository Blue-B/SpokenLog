import 'dart:io';
import 'package:flutter/material.dart';

import '../models/recording_collection.dart';
import '../models/recording_item.dart';
import '../services/backup_service.dart';
import '../services/recording_service.dart';

class BackupDialog extends StatefulWidget {
  const BackupDialog({
    super.key,
    required this.service,
    required this.recordings,
    required this.english,
  });
  final BackupService service;
  final RecordingService recordings;
  final bool english;
  @override
  State<BackupDialog> createState() => _BackupDialogState();
}

class _BackupDialogState extends State<BackupDialog> {
  String t(String ko, String en) => widget.english ? en : ko;
  List<RecordingItem> _items = const [];
  List<RecordingCollection> _groups = const [];
  Map<String, dynamic>? _state;
  bool _busy = true, _failed = false, _loaded = false;
  late DateTime _captured;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _run(() async {
      await _refresh();
      return null;
    });
  }

  Future<void> _refresh() async {
    _captured = DateTime.now();
    _items = await widget.recordings.loadRecordings();
    _groups = await widget.recordings.loadCollections();
    _state = await widget.service.status();
    _loaded = true;
  }

  Future<void> _run(Future<String?> Function() action) async {
    setState(() {
      _busy = true;
      _notice = null;
      _failed = false;
    });
    try {
      _notice = await action();
    } catch (_) {
      _failed = true;
      _notice = t(
        '작업을 완료하지 못했어요. 백업 파일, 저장 공간과 폴더 권한을 확인해 주세요.',
        'Could not finish. Check the backup file, free space and folder permissions.',
      );
      try {
        await _refresh();
      } catch (_) {
        _loaded = false;
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _save() async {
    final box = context.findRenderObject() as RenderBox?;
    final saved = await widget.service.save(
      _items,
      _groups,
      box == null ? null : box.localToGlobal(Offset.zero) & box.size,
    );
    if (!saved) return null;
    return Platform.isIOS
        ? t('공유를 마쳤어요. 파일 앱에서 저장을 확인해 주세요.', 'Check Files for your saved copy.')
        : t('백업 파일을 저장했어요.', 'Backup saved.');
  }

  Future<String?> _restore() async {
    final result = await widget.service.restore(widget.recordings);
    if (result == null) return null;
    await _refresh();
    return t(
      '${result.added}개 복원 · 기존 기록 ${result.skipped}개 건너뜀',
      '${result.added} restored · ${result.skipped} already here',
    );
  }

  Future<String?> _toggle() async {
    if (_state != null) {
      await widget.service.disable();
      _state = null;
      return t('자동 백업을 껐어요. 저장한 파일은 남아 있어요.', 'Off. Existing copies are kept.');
    }
    if (!await widget.service.enable()) return null;
    await widget.service.automatic(_items, _groups, captured: _captured);
    _state = await widget.service.status();
    return t('자동 백업을 켰어요.', 'Automatic backup is on.');
  }

  @override
  Widget build(BuildContext context) {
    final saved = DateTime.tryParse(_state?['saved'] ?? '')?.toLocal();
    final count = _items.length;
    final canSave = !_busy && _loaded && (count > 0 || _groups.isNotEmpty);
    const play = bool.fromEnvironment('SPOKENLOG_PLAY');
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(t('백업 및 복원', 'Backup and restore')),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (Platform.isAndroid)
                  Text(
                    t(
                      '${play ? 'Google Play' : 'GitHub APK'} 버전 · 앱을 지우거나 설치 경로를 바꾸기 전에 백업하세요.',
                      '${play ? 'Google Play' : 'GitHub APK'} · Back up before uninstalling or switching versions.',
                    ),
                  ),
                const SizedBox(height: 12),
                Text(
                  t(
                    '녹음 날짜, 받아쓰기, 화자 이름, 즐겨찾기, 보관함과 휴지통을 포함해요. API 키와 모델은 제외돼요.',
                    'Includes audio, dates, transcripts, speakers, favorites, collections and Trash. No keys or models.',
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  t(
                    'ZIP은 암호화되지 않아요. 본인만 접근할 수 있는 곳에 저장하세요.',
                    'ZIP files are not encrypted. Choose a private location.',
                  ),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                if (_busy) const LinearProgressIndicator(),
                if (_notice != null)
                  Text(
                    _notice!,
                    style: TextStyle(
                      color: _failed
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.primary,
                    ),
                  ),
                FilledButton.icon(
                  onPressed: canSave ? () => _run(_save) : null,
                  icon: const Icon(Icons.save_alt),
                  label: Text(
                    t(
                      '전체 백업 · 녹음 $count개',
                      'Back up all · $count ${count == 1 ? 'recording' : 'recordings'}',
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _busy ? null : () => _run(_restore),
                  icon: const Icon(Icons.restore),
                  label: Text(t('백업 ZIP에서 복원', 'Restore from backup ZIP')),
                ),
                Text(
                  t(
                    '기존 기록은 덮어쓰지 않고 없는 기록만 추가해요. 다시 받아쓸 필요가 없어요.',
                    'Adds missing recordings only. Existing entries stay unchanged. No re-transcription.',
                  ),
                ),
                if (Platform.isAndroid) ...[
                  const Divider(height: 28),
                  Text(
                    t('폴더 자동 백업', 'Automatic folder backup'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    t(
                      '앱이 열려 있을 때 변경된 기록이 있으면 전체 ZIP을 다시 저장해요. 최근 자동 백업 2개를 유지해요. 재설치 후에는 ZIP을 직접 골라 복원하세요.',
                      'While the app is open, changes trigger a full ZIP. Keeps two recent automatic copies. Pick a ZIP to restore after reinstalling.',
                    ),
                  ),
                  if (_state != null)
                    Text(
                      saved == null
                          ? t('아직 백업되지 않았어요.', 'No backup yet.')
                          : t(
                              '마지막 자동 백업: ${saved.toString().substring(0, 16)}',
                              'Last automatic backup: ${saved.toString().substring(0, 16)}',
                            ),
                    ),
                  TextButton(
                    onPressed: _busy || !_loaded ? null : () => _run(_toggle),
                    child: Text(
                      _state == null
                          ? t('폴더 선택하고 켜기', 'Select folder and enable')
                          : t('자동 백업 끄기', 'Turn off automatic backup'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(t('닫기', 'Close')),
          ),
        ],
      ),
    );
  }
}
