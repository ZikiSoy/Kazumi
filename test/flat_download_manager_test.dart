import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/download/download_manager.dart';
import 'package:kazumi/services/download/hls_converter_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/file_system.dart';
import 'package:logger/logger.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _FakeMp4HlsConverter extends HlsConverterService {
  int callCount = 0;

  @override
  Future<HlsConversionResult?> convert({
    required List<HlsSegmentInput> segments,
    required String tempDir,
    required String outputMp4Path,
    required String fallbackTsPath,
    String? localM3u8Path,
  }) async {
    callCount++;
    final outFile = File(outputMp4Path);
    await outFile.parent.create(recursive: true);
    final bytes = BytesBuilder();
    for (final seg in segments) {
      bytes.add(await File(seg.filePath).readAsBytes());
    }
    await outFile.writeAsBytes(bytes.toBytes(), flush: true);
    return HlsConversionResult(outputPath: outputMp4Path, format: 'mp4');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory appSupportRoot;
  late Directory customDownloadDir;
  late HttpServer server;
  late PathProviderPlatform originalPaths;
  late HttpOverrides? originalOverrides;
  late Level originalLogLevel;

  // Build synthetic MPEG-TS packets with 0x47 sync bytes every 188 bytes.
  Uint8List makeTsPayload(int marker, {bool prependFakePng = false}) {
    final ts = Uint8List(188 * 3);
    for (var i = 0; i < 3; i++) {
      ts[i * 188] = 0x47;
      ts[i * 188 + 1] = marker;
    }
    if (!prependFakePng) return ts;
    final fakeHeader = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]);
    return Uint8List.fromList([...fakeHeader, ...ts]);
  }

  setUpAll(() async {
    originalLogLevel = Logger.level;
    Logger.level = Level.off;
    DioFactory.reset();
    originalOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    originalPaths = PathProviderPlatform.instance;
    appSupportRoot = await Directory.systemTemp.createTemp('kazumi-flat-dl-');
    customDownloadDir =
        await Directory.systemTemp.createTemp('kazumi-custom-dir-');
    PathProviderPlatform.instance = _TestPaths(appSupportRoot.path);
    Hive.init(appSupportRoot.path);
    await GStorage.init();
    await GStorage.putSetting(
      SettingsKeys.downloadDirectory,
      customDownloadDir.path,
    );

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final reqPath = request.uri.path;
      if (reqPath == '/direct.mkv') {
        request.response.headers.contentType =
            ContentType('video', 'x-matroska');
        request.response.add(List<int>.generate(2048, (i) => i % 251));
      } else if (reqPath == '/index.m3u8') {
        request.response.headers.contentType =
            ContentType('application', 'vnd.apple.mpegurl');
        request.response.write(
          '#EXTM3U\n'
          '#EXT-X-VERSION:3\n'
          '#EXT-X-TARGETDURATION:10\n'
          '#EXTINF:10.0,\n'
          'seg0.ts\n'
          '#EXTINF:10.0,\n'
          'seg1.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      } else if (reqPath == '/seg0.ts') {
        request.response.add(makeTsPayload(1, prependFakePng: true));
      } else if (reqPath == '/seg1.ts') {
        request.response.add(makeTsPayload(2));
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
  });

  tearDownAll(() async {
    DioFactory.reset();
    await server.close(force: true);
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    HttpOverrides.global = originalOverrides;
    await appSupportRoot.delete(recursive: true);
    await customDownloadDir.delete(recursive: true);
    Logger.level = originalLogLevel;
  });

  Future<void> runRequest(DownloadManager manager, DownloadRequest request) async {
    final done = Completer<void>();
    manager.onProgress = (_, _, current, _) {
      if (!done.isCompleted &&
          (current.status == DownloadStatus.completed ||
              current.status == DownloadStatus.failed)) {
        done.complete();
      }
    };
    await manager.enqueue(request);
    await done.future.timeout(const Duration(seconds: 15));
  }

  DownloadEpisode newEpisode(int ep, {String roadName = '播放线路1'}) =>
      DownloadEpisode(
        ep,
        '第$ep集',
        0,
        DownloadStatus.pending,
        0,
        0,
        0,
        '',
        '',
        '',
        null,
        '',
        0,
        '',
        roadName: roadName,
      );

  test('direct download saves renamed file flat in download dir without subdirs',
      () async {
    final episode = newEpisode(3, roadName: '高清源');
    final manager = DownloadManager();

    await runRequest(
      manager,
      DownloadRequest(
        recordKey: '樱花动漫_101',
        bangumiId: 101,
        pluginName: '樱花动漫',
        episodeNumber: 3,
        m3u8Url: 'http://127.0.0.1:${server.port}/direct.mkv',
        httpHeaders: const {},
        adBlockerEnabled: false,
        episode: episode,
        bangumiName: '进击的巨人 第二季',
        roadName: '高清源',
      ),
    );

    expect(episode.status, DownloadStatus.completed, reason: episode.errorMessage);
    final outputRoot = await getDefaultDownloadDirectory();
    expect(path.dirname(episode.localM3u8Path), outputRoot);
    expect(
      path.basename(episode.localM3u8Path),
      '进击的巨人.s02e03.樱花动漫.高清源.mkv',
    );
    expect(await File(episode.localM3u8Path).exists(), isTrue);

    // Ensure no subdirectories were created in the download root.
    final entries = await Directory(outputRoot).list().toList();
    expect(entries.whereType<Directory>(), isEmpty);
  });

  test('M3U8 download remuxes to flat MP4 and cleans up staging segments',
      () async {
    final fakeConverter = _FakeMp4HlsConverter();
    final manager = DownloadManager(hlsConverter: fakeConverter);
    final episode = newEpisode(1, roadName: '线路A');

    await runRequest(
      manager,
      DownloadRequest(
        recordKey: 'MuteFun_202',
        bangumiId: 202,
        pluginName: 'MuteFun',
        episodeNumber: 1,
        m3u8Url: 'http://127.0.0.1:${server.port}/index.m3u8',
        httpHeaders: const {},
        adBlockerEnabled: false,
        episode: episode,
        bangumiName: '葬送的芙莉莲',
        roadName: '线路A',
      ),
    );

    expect(episode.status, DownloadStatus.completed, reason: episode.errorMessage);
    expect(fakeConverter.callCount, 1);
    expect(
      path.basename(episode.localM3u8Path),
      '葬送的芙莉莲.e01.MuteFun.线路A.mp4',
    );
    expect(await File(episode.localM3u8Path).exists(), isTrue);
    // Staging TS segments must be removed after conversion.
    final stagingFiles = await Directory(episode.downloadDirectory)
        .list()
        .where((e) => e.path.endsWith('.ts') || e.path.endsWith('.m3u8'))
        .toList();
    expect(stagingFiles, isEmpty);
  });

  test('deleting one episode removes only its file and never the flat root',
      () async {
    final outputRoot = await getDefaultDownloadDirectory();
    await Directory(outputRoot).create(recursive: true);

    final keepFile = File(path.join(outputRoot, '保留剧集.e01.源.mp4'));
    await keepFile.writeAsString('keep');

    final fakeConverter = _FakeMp4HlsConverter();
    final manager = DownloadManager(hlsConverter: fakeConverter);
    final ep = newEpisode(2, roadName: '线路B');

    await runRequest(
      manager,
      DownloadRequest(
        recordKey: 'NyaFun_303',
        bangumiId: 303,
        pluginName: 'NyaFun',
        episodeNumber: 2,
        m3u8Url: 'http://127.0.0.1:${server.port}/index.m3u8',
        httpHeaders: const {},
        adBlockerEnabled: false,
        episode: ep,
        bangumiName: '待删除番剧',
        roadName: '线路B',
      ),
    );

    expect(await File(ep.localM3u8Path).exists(), isTrue);

    await manager.deleteEpisodeFiles(303, 'NyaFun', 2, episode: ep);

    expect(await File(ep.localM3u8Path).exists(), isFalse);
    expect(await Directory(outputRoot).exists(), isTrue);
    expect(await keepFile.exists(), isTrue);
  });

  test('findTsSyncOffset strips fake PNG header before MPEG-TS sync bytes', () {
    final data = makeTsPayload(7, prependFakePng: true);
    final offset = HlsConverterService.findTsSyncOffset(data);
    expect(offset, 6);
    expect(data[offset], 0x47);
    expect(data[offset + 188], 0x47);
  });
}
