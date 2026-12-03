import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/download/download_file_naming.dart';
import 'package:path/path.dart' as path;

void main() {
  group('extractSeasonMetadata', () {
    test('extracts Chinese and Arabic season numbers from title', () {
      expect(extractSeasonMetadata(bangumiName: '进击的巨人 第二季'), 2);
      expect(extractSeasonMetadata(bangumiName: '进击的巨人 第3季'), 3);
      expect(extractSeasonMetadata(bangumiName: '夏目友人帐 第七期'), 7);
      expect(extractSeasonMetadata(bangumiName: '某番剧 第十季'), 10);
      expect(extractSeasonMetadata(bangumiName: '某番剧 第十二季'), 12);
    });

    test('extracts English season markers from original name or aliases', () {
      expect(
        extractSeasonMetadata(
          bangumiName: 'Re：从零开始的异世界生活',
          bangumiOriginalName: 'Re:ゼロから始める異世界生活 3rd season',
        ),
        3,
      );
      expect(
        extractSeasonMetadata(
          bangumiName: '某动画',
          aliases: const ['Some Anime Season 2'],
        ),
        2,
      );
      expect(
        extractSeasonMetadata(
          bangumiName: '某动画 S04',
        ),
        4,
      );
    });

    test('returns null when no explicit season metadata exists', () {
      expect(extractSeasonMetadata(bangumiName: '葬送的芙莉莲'), isNull);
      expect(extractSeasonMetadata(bangumiName: '鬼灭之刃 游郭篇'), isNull);
      expect(extractSeasonMetadata(bangumiName: '86 -不存在的战区-'), isNull);
    });
  });

  group('buildDownloadFileName', () {
    test('formats filename with season when metadata exists', () {
      final name = buildDownloadFileName(
        bangumiName: '进击的巨人 第二季',
        episodeNumber: 1,
        pluginName: '樱花动漫',
        roadName: '播放线路1',
        extension: 'mp4',
      );
      expect(name, '进击的巨人.s02e01.樱花动漫.播放线路1.mp4');
    });

    test('omits sXX and zero-pads episode when no season metadata exists', () {
      final ep1 = buildDownloadFileName(
        bangumiName: '葬送的芙莉莲',
        episodeNumber: 1,
        pluginName: 'MuteFun',
        roadName: '高清源',
        extension: 'mp4',
      );
      expect(ep1, '葬送的芙莉莲.e01.MuteFun.高清源.mp4');

      final ep12 = buildDownloadFileName(
        bangumiName: '葬送的芙莉莲',
        episodeNumber: 12,
        pluginName: 'MuteFun',
        roadName: '高清源',
        extension: 'mp4',
      );
      expect(ep12, '葬送的芙莉莲.e12.MuteFun.高清源.mp4');

      final ep105 = buildDownloadFileName(
        bangumiName: '名侦探柯南',
        episodeNumber: 105,
        pluginName: 'NyaFun',
        roadName: '',
        extension: 'mp4',
      );
      expect(ep105, '名侦探柯南.e105.NyaFun.mp4');
    });

    test('sanitizes illegal filesystem characters and deduplicates source', () {
      final name = buildDownloadFileName(
        bangumiName: 'Re:从零/开始? *异世界* ',
        bangumiOriginalName: 'Re:Zero Season 2',
        episodeNumber: 5,
        pluginName: '站:名',
        roadName: '站:名',
        extension: '.MKV',
      );
      expect(name, 'Re_从零_开始_ _异世界_.s02e05.站_名.mkv');
    });
  });

  group('inferVideoExtension', () {
    test('prefers known URL extension and falls back to Content-Type', () {
      expect(
        inferVideoExtension(url: 'https://cdn.example.com/a/video.mkv?t=1'),
        'mkv',
      );
      expect(
        inferVideoExtension(
          url: 'https://cdn.example.com/stream?id=42',
          contentType: 'video/webm; charset=binary',
        ),
        'webm',
      );
      expect(
        inferVideoExtension(
          url: 'https://cdn.example.com/stream?id=42',
          contentType: 'application/octet-stream',
        ),
        'mp4',
      );
    });
  });

  group('resolveFlatOutputPath', () {
    test('avoids clobbering unrelated files while reusing owned path', () async {
      final tempDir = await Directory.systemTemp.createTemp('kazumi-naming-');
      addTearDown(() => tempDir.delete(recursive: true));

      final first = await resolveFlatOutputPath(
        outputDir: tempDir.path,
        fileName: '番剧.e01.源站.线路1.mp4',
      );
      expect(path.basename(first), '番剧.e01.源站.线路1.mp4');

      await File(first).writeAsString('existing');

      final owned = await resolveFlatOutputPath(
        outputDir: tempDir.path,
        fileName: '番剧.e01.源站.线路1.mp4',
        existingOwnedPath: first,
      );
      expect(owned, first);

      final colliding = await resolveFlatOutputPath(
        outputDir: tempDir.path,
        fileName: '番剧.e01.源站.线路1.mp4',
      );
      expect(path.basename(colliding), '番剧.e01.源站.线路1.2.mp4');
    });
  });
}
