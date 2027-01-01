import 'dart:async';
import 'dart:io';

import 'package:in_app_update/in_app_update.dart';

/// Updates the Google Play build through Play's own in-app update.
///
/// Play asks the user and downloads in the background while the app stays
/// usable; the new version is installed only when the app restarts.
class PlayUpdateService {
  static bool get supported =>
      const bool.fromEnvironment('SPOKENLOG_PLAY') && Platform.isAndroid;

  /// True once a new version is downloaded and waits for [restart].
  ///
  /// [canAsk] is checked right before Play's prompt would cover the app.
  Future<bool> download({required bool Function() canAsk}) async {
    final info = await InAppUpdate.checkForUpdate();
    // Downloaded earlier, but the app was closed before restarting.
    if (info.installStatus == InstallStatus.downloaded) return true;
    if (info.updateAvailability != UpdateAvailability.updateAvailable ||
        !info.flexibleUpdateAllowed ||
        !canAsk()) {
      return false;
    }
    return await InAppUpdate.startFlexibleUpdate() == AppUpdateResult.success;
  }

  /// Installs the downloaded version; Play closes and reopens the app.
  ///
  /// The plugin never answers this call, so it must not be awaited.
  void restart() =>
      unawaited(InAppUpdate.completeFlexibleUpdate().catchError((_) {}));
}
