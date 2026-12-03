import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/player/external_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.predidit.kazumi/intent');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('inferMimeType resolves common video formats', () {
    expect(ExternalPlayer.inferMimeType('/storage/emulated/0/a.mp4'),
        'video/mp4');
    expect(ExternalPlayer.inferMimeType('https://example.com/live.m3u8?k=1'),
        'application/x-mpegURL');
    expect(ExternalPlayer.inferMimeType('/storage/emulated/0/a.mkv'),
        'video/x-matroska');
    expect(ExternalPlayer.inferMimeType('/storage/emulated/0/a.ts'),
        'video/mp2t');
    expect(ExternalPlayer.inferMimeType('https://example.com/stream'),
        'video/*');
  });

  test('launchMxPlayerPro passes headers, title, mimeType, and position',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });

    final result = await ExternalPlayer.launchMxPlayerPro(
      url: 'https://cdn.example.com/video.m3u8',
      title: '葬送的芙莉莲 · 第 1 集',
      headers: const {
        'Referer': 'https://example.com/',
        'User-Agent': 'KazumiTest',
      },
      positionMs: 125000,
    );

    expect(result, ExternalPlayerLaunchResult.launched);
    expect(calls, hasLength(1));
    expect(calls.single.method, 'openWithMxPlayerPro');
    expect(calls.single.arguments, {
      'url': 'https://cdn.example.com/video.m3u8',
      'mimeType': 'application/x-mpegURL',
      'title': '葬送的芙莉莲 · 第 1 集',
      'headers': {
        'Referer': 'https://example.com/',
        'User-Agent': 'KazumiTest',
      },
      'positionMs': 125000,
    });
  });

  test('launchMxPlayerPro reports notInstalled when Android returns NOT_INSTALLED',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'NOT_INSTALLED');
    });

    final result = await ExternalPlayer.launchMxPlayerPro(
      url: '/storage/emulated/0/Download/test.mp4',
    );
    expect(result, ExternalPlayerLaunchResult.notInstalled);
  });
}
