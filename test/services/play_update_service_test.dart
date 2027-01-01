import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_transcriber/services/play_update_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('de.ffuf.in_app_update/methods');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  // Codes from Google's Play Core: availability 1 none, 2 available, 3 started;
  // install status 0 unknown, 2 downloading, 11 downloaded.
  Future<(bool, List<String>)> run({
    required int availability,
    int status = 0,
    bool allowed = true,
    bool canAsk = true,
    String? error,
  }) async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'checkForUpdate') {
        return {
          'updateAvailability': availability,
          'immediateAllowed': allowed,
          'flexibleAllowed': allowed,
          'availableVersionCode': 99,
          'installStatus': status,
          'packageName': 'io.github.blueb.spokenlog',
          'updatePriority': 0,
        };
      }
      if (error != null) throw PlatformException(code: error);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final ready = await PlayUpdateService().download(canAsk: () => canAsk);
    return (ready, calls);
  }

  test('downloads an available update and reports it ready', () async {
    final (ready, calls) = await run(availability: 2);
    expect(ready, isTrue);
    expect(calls, ['checkForUpdate', 'startFlexibleUpdate']);
  });

  test('an update downloaded earlier only needs the restart', () async {
    final (ready, calls) = await run(availability: 3, status: 11);
    expect(ready, isTrue);
    expect(calls, ['checkForUpdate']);
  });

  test('does not ask when up to date, not allowed, downloading or busy', () async {
    for (final result in [
      await run(availability: 1),
      await run(availability: 2, allowed: false),
      await run(availability: 3, status: 2),
      await run(availability: 2, canAsk: false),
    ]) {
      expect(result.$1, isFalse);
      expect(result.$2, ['checkForUpdate']);
    }
  });

  test('declining or a failed start is not reported as ready', () async {
    for (final code in ['USER_DENIED_UPDATE', 'IN_APP_UPDATE_FAILED']) {
      final (ready, _) = await run(availability: 2, error: code);
      expect(ready, isFalse);
    }
  });
}
