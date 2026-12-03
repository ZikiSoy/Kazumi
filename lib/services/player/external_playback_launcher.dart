import 'dart:io';

import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/services/player/external_player.dart';
import 'package:kazumi/services/storage/storage.dart';

class ExternalPlaybackLauncher {
  final String Function() videoUrl;
  final String Function() referer;
  final Map<String, String> Function()? httpHeaders;
  final String Function()? title;
  final int Function()? positionMs;
  final bool Function()? isLocalPlayback;
  final Future<void> Function()? onBeforeLaunch;

  ExternalPlaybackLauncher({
    required this.videoUrl,
    required this.referer,
    this.httpHeaders,
    this.title,
    this.positionMs,
    this.isLocalPlayback,
    this.onBeforeLaunch,
  });

  Future<void> launch({bool forceMxPlayerPro = false}) async {
    final currentVideoUrl = videoUrl().trim();
    if (currentVideoUrl.isEmpty) {
      KazumiDialog.showToast(message: '当前没有可播放的视频');
      return;
    }

    final currentReferer = referer();
    final currentHeaders = _effectiveHeaders(currentReferer);
    final currentTitle = title?.call() ?? '';
    final currentPositionMs = positionMs?.call() ?? 0;
    final local = isLocalPlayback?.call() ?? false;

    if (Platform.isAndroid) {
      final preferred = GStorage.getSetting(SettingsKeys.androidExternalPlayer);
      final useMxPlayerPro = forceMxPlayerPro ||
          preferred == AndroidExternalPlayerOption.mxPlayerPro;
      if (useMxPlayerPro) {
        await onBeforeLaunch?.call();
        final result = await ExternalPlayer.launchMxPlayerPro(
          url: currentVideoUrl,
          mimeType: ExternalPlayer.inferMimeType(currentVideoUrl),
          title: currentTitle,
          headers: local ? const {} : currentHeaders,
          positionMs: currentPositionMs,
        );
        switch (result) {
          case ExternalPlayerLaunchResult.launched:
            KazumiDialog.showToast(message: '尝试唤起 MX Player Pro');
          case ExternalPlayerLaunchResult.notInstalled:
            KazumiDialog.showToast(message: '未安装 MX Player Pro');
          case ExternalPlayerLaunchResult.failed:
            KazumiDialog.showToast(message: '唤起 MX Player Pro 失败');
        }
        return;
      }

      if (local || currentReferer.isEmpty) {
        await onBeforeLaunch?.call();
        if (await ExternalPlayer.launchUrlWithMime(
          currentVideoUrl,
          ExternalPlayer.inferMimeType(currentVideoUrl),
          title: currentTitle,
        )) {
          KazumiDialog.showToast(message: '尝试唤起外部播放器');
        } else {
          KazumiDialog.showToast(message: '唤起外部播放器失败');
        }
      } else {
        KazumiDialog.showToast(
          message: '该规则需要 Referer，请使用 MX Player Pro 播放',
        );
      }
      return;
    }

    if (Platform.isWindows && currentReferer.isEmpty) {
      await onBeforeLaunch?.call();
      if (await ExternalPlayer.launchUrlWithMime(
          currentVideoUrl, 'video/mp4')) {
        KazumiDialog.showToast(
          message: '尝试唤起外部播放器',
        );
      } else {
        KazumiDialog.showToast(
          message: '唤起外部播放器失败',
        );
      }
    } else if (Platform.isMacOS || Platform.isIOS) {
      await onBeforeLaunch?.call();
      if (await ExternalPlayer.launchUrlWithReferer(
          currentVideoUrl, currentReferer)) {
        KazumiDialog.showToast(
          message: '尝试唤起外部播放器',
        );
      } else {
        KazumiDialog.showToast(
          message: '唤起外部播放器失败',
        );
      }
    } else if (Platform.isLinux && currentReferer.isEmpty) {
      await onBeforeLaunch?.call();
      final result =
          await ExternalPlayer.launchLinuxDesktopPlayer(currentVideoUrl);
      switch (result) {
        case LinuxExternalPlayerResult.launched:
          KazumiDialog.showToast(message: '尝试唤起外部播放器');
        case LinuxExternalPlayerResult.cancelled:
          break;
        case LinuxExternalPlayerResult.unavailable:
          KazumiDialog.showToast(message: '系统应用选择器不可用');
        case LinuxExternalPlayerResult.failed:
          KazumiDialog.showToast(message: '唤起外部播放器失败');
      }
    } else {
      if (currentReferer.isEmpty) {
        KazumiDialog.showToast(
          message: '暂不支持该设备',
        );
      } else {
        KazumiDialog.showToast(
          message: '暂不支持该规则',
        );
      }
    }
  }

  Map<String, String> _effectiveHeaders(String currentReferer) {
    final headers = <String, String>{...?httpHeaders?.call()};
    final hasReferer = headers.keys.any((k) => k.toLowerCase() == 'referer');
    if (!hasReferer && currentReferer.isNotEmpty) {
      headers['Referer'] = currentReferer;
    }
    return headers;
  }
}
