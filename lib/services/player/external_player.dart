import 'package:flutter/services.dart';
import 'package:kazumi/services/logging/logger.dart';

enum LinuxExternalPlayerResult {
  launched,
  cancelled,
  unavailable,
  failed,
}

enum ExternalPlayerLaunchResult {
  launched,
  notInstalled,
  failed,
}

class AndroidExternalPlayerOption {
  static const String system = 'system';
  static const String mxPlayerPro = 'mx_player_pro';

  static const Map<String, String> labels = {
    system: '系统默认',
    mxPlayerPro: 'MX Player Pro',
  };
}

class ExternalPlayer {
  ExternalPlayer._();

  static const _platform = MethodChannel('com.predidit.kazumi/intent');

  static String inferMimeType(String urlOrPath) {
    final lower = (Uri.tryParse(urlOrPath)?.path ?? urlOrPath).toLowerCase();
    if (lower.endsWith('.m3u8')) return 'application/x-mpegURL';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.flv')) return 'video/x-flv';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    return 'video/*';
  }

  static Future<bool> launchUrlWithMime(
    String url,
    String mimeType, {
    String? title,
  }) async {
    try {
      await _platform.invokeMethod('openWithMime', <String, Object?>{
        'url': url,
        'mimeType': mimeType,
        if (title != null && title.isNotEmpty) 'title': title,
      });
      return true;
    } on PlatformException catch (e) {
      KazumiLogger().e("ExternalPlayer: failed to open with mime", error: e);
      return false;
    }
  }

  static Future<bool> isMxPlayerProInstalled() async {
    try {
      final installed =
          await _platform.invokeMethod<bool>('isMxPlayerProInstalled');
      return installed ?? false;
    } on PlatformException catch (e) {
      KazumiLogger()
          .w("ExternalPlayer: failed to check MX Player Pro", error: e);
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<ExternalPlayerLaunchResult> launchMxPlayerPro({
    required String url,
    String? mimeType,
    String? title,
    Map<String, String> headers = const {},
    int positionMs = 0,
  }) async {
    try {
      await _platform.invokeMethod('openWithMxPlayerPro', <String, Object?>{
        'url': url,
        'mimeType': mimeType ?? inferMimeType(url),
        if (title != null && title.isNotEmpty) 'title': title,
        if (headers.isNotEmpty) 'headers': headers,
        if (positionMs > 0) 'positionMs': positionMs,
      });
      return ExternalPlayerLaunchResult.launched;
    } on PlatformException catch (e) {
      if (e.code == 'NOT_INSTALLED') {
        return ExternalPlayerLaunchResult.notInstalled;
      }
      KazumiLogger()
          .e("ExternalPlayer: failed to open MX Player Pro", error: e);
      return ExternalPlayerLaunchResult.failed;
    } on MissingPluginException {
      return ExternalPlayerLaunchResult.failed;
    }
  }

  static Future<bool> launchUrlWithReferer(String url, String referer) async {
    try {
      await _platform.invokeMethod(
          'openWithReferer', <String, String>{'url': url, 'referer': referer});
      return true;
    } on PlatformException catch (e) {
      KazumiLogger().e("ExternalPlayer: failed to open with referer", error: e);
      return false;
    }
  }

  static Future<LinuxExternalPlayerResult> launchLinuxDesktopPlayer(
      String url) async {
    try {
      final result = await _platform.invokeMethod<String>(
        'openWithDesktopPlayer',
        <String, String>{'url': url},
      );
      return switch (result) {
        'launched' => LinuxExternalPlayerResult.launched,
        'cancelled' => LinuxExternalPlayerResult.cancelled,
        'unavailable' => LinuxExternalPlayerResult.unavailable,
        _ => LinuxExternalPlayerResult.failed,
      };
    } on PlatformException catch (e) {
      KazumiLogger().e(
        "ExternalPlayer: failed to open Linux desktop player",
        error: e,
      );
      return LinuxExternalPlayerResult.failed;
    }
  }
}
