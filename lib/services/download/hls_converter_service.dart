import 'dart:io';

import 'package:flutter/services.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/utils/file_system.dart';
import 'package:path/path.dart' as path;

class HlsSegmentInput {
  const HlsSegmentInput({
    required this.filePath,
    required this.discontinuityGroup,
    this.keyFilePath,
    this.ivHex,
    this.mediaSequence = 0,
  });

  final String filePath;
  final int discontinuityGroup;
  final String? keyFilePath;
  final String? ivHex;
  final int mediaSequence;

  Map<String, Object?> toChannelMap() => {
        'path': filePath,
        'discontinuityGroup': discontinuityGroup,
        if (keyFilePath != null) 'keyPath': keyFilePath,
        if (ivHex != null) 'ivHex': ivHex,
        'sequence': mediaSequence,
      };
}

class HlsConversionResult {
  const HlsConversionResult({
    required this.outputPath,
    required this.format,
  });

  final String outputPath;
  final String format; // 'mp4' or 'ts'
}

/// Converts downloaded HLS (M3U8) segments into a single playable MP4 (or TS fallback).
class HlsConverterService {
  static const _channel = MethodChannel('com.predidit.kazumi/hls_converter');
  static const _tsPacketSize = 188;
  static const _tsSyncByte = 0x47;

  Future<HlsConversionResult?> convert({
    required List<HlsSegmentInput> segments,
    required String tempDir,
    required String outputMp4Path,
    required String fallbackTsPath,
    String? localM3u8Path,
  }) async {
    if (segments.isEmpty) return null;

    if (Platform.isAndroid) {
      try {
        final raw = await _channel.invokeMapMethod<String, dynamic>(
          'convertToMp4',
          {
            'segments': segments.map((s) => s.toChannelMap()).toList(),
            'tempDir': tempDir,
            'outputPath': outputMp4Path,
            'fallbackTsPath': fallbackTsPath,
          },
        );
        final outPath = raw?['path'] as String?;
        final format = raw?['format'] as String?;
        if (outPath != null &&
            format != null &&
            await File(outPath).exists() &&
            await File(outPath).length() > 0) {
          return HlsConversionResult(outputPath: outPath, format: format);
        }
      } on MissingPluginException {
        // Test environment or unsupported platform; fall through to Dart fallback.
      } on PlatformException catch (e) {
        KazumiLogger().w(
          'HlsConverterService: Android native MP4 conversion failed, falling back',
          error: e,
        );
      }
    }

    if ((Platform.isWindows || Platform.isMacOS || Platform.isLinux) &&
        localM3u8Path != null &&
        await File(localM3u8Path).exists()) {
      final desktopMp4 = await _tryDesktopFfmpegRemux(
        localM3u8Path: localM3u8Path,
        tempDir: tempDir,
        outputMp4Path: outputMp4Path,
      );
      if (desktopMp4 != null) {
        return desktopMp4;
      }
    }

    // Pure-Dart fallback: merge unencrypted MPEG-TS segments into a single .ts file.
    final hasEncryptedSegments =
        segments.any((s) => s.keyFilePath != null && s.keyFilePath!.isNotEmpty);
    if (!hasEncryptedSegments) {
      return _mergeUnencryptedTsSegments(
        segments: segments,
        tempDir: tempDir,
        fallbackTsPath: fallbackTsPath,
      );
    }

    return null;
  }

  Future<HlsConversionResult?> _tryDesktopFfmpegRemux({
    required String localM3u8Path,
    required String tempDir,
    required String outputMp4Path,
  }) async {
    final tmpMp4 = File(
      path.join(tempDir, 'ffmpeg_${DateTime.now().microsecondsSinceEpoch}.mp4'),
    );
    try {
      final result = await Process.run(
        'ffmpeg',
        [
          '-y',
          '-allowed_extensions',
          'ALL',
          '-i',
          localM3u8Path,
          '-c',
          'copy',
          '-movflags',
          '+faststart',
          tmpMp4.path,
        ],
      );
      if (result.exitCode == 0 &&
          await tmpMp4.exists() &&
          await tmpMp4.length() > 0) {
        await moveOrCopyFile(tmpMp4, outputMp4Path);
        return HlsConversionResult(outputPath: outputMp4Path, format: 'mp4');
      }
    } catch (_) {
      // ffmpeg not installed or failed; fall through gracefully.
    } finally {
      if (await tmpMp4.exists()) {
        try {
          await tmpMp4.delete();
        } catch (_) {}
      }
    }
    return null;
  }

  Future<HlsConversionResult?> _mergeUnencryptedTsSegments({
    required List<HlsSegmentInput> segments,
    required String tempDir,
    required String fallbackTsPath,
  }) async {
    final tmpTs = File(
      path.join(tempDir, 'merged_${DateTime.now().microsecondsSinceEpoch}.ts.tmp'),
    );
    IOSink? sink;
    try {
      await Directory(tempDir).create(recursive: true);
      sink = tmpTs.openWrite();
      var totalWritten = 0;
      for (final seg in segments) {
        final segFile = File(seg.filePath);
        if (!await segFile.exists()) continue;
        final bytes = await segFile.readAsBytes();
        if (bytes.isEmpty) continue;
        final offset = findTsSyncOffset(bytes);
        final slice = offset == 0 ? bytes : Uint8List.sublistView(bytes, offset);
        sink.add(slice);
        totalWritten += slice.length;
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (totalWritten <= 0) return null;
      await moveOrCopyFile(tmpTs, fallbackTsPath);
      return HlsConversionResult(outputPath: fallbackTsPath, format: 'ts');
    } catch (e) {
      KazumiLogger().w('HlsConverterService: TS merge fallback failed', error: e);
      return null;
    } finally {
      await sink?.close();
      if (await tmpTs.exists()) {
        try {
          await tmpTs.delete();
        } catch (_) {}
      }
    }
  }

  /// Finds the offset of the first valid MPEG-TS 0x47 sync byte sequence so
  /// fake PNG/JPEG headers prepended to HLS segments are skipped.
  static int findTsSyncOffset(Uint8List bytes) {
    if (bytes.length < _tsPacketSize) return 0;
    if (bytes.length >= 8 &&
        bytes[4] == 0x66 && // f
        bytes[5] == 0x74 && // t
        bytes[6] == 0x79 && // y
        bytes[7] == 0x70) {
      // p (fMP4)
      return 0;
    }
    if (bytes[0] == _tsSyncByte && bytes[_tsPacketSize] == _tsSyncByte) {
      return 0;
    }
    final limit = bytes.length - _tsPacketSize < 65536
        ? bytes.length - _tsPacketSize
        : 65536;
    for (var i = 0; i < limit; i++) {
      if (bytes[i] == _tsSyncByte && bytes[i + _tsPacketSize] == _tsSyncByte) {
        if (i + _tsPacketSize * 2 >= bytes.length ||
            bytes[i + _tsPacketSize * 2] == _tsSyncByte) {
          return i;
        }
      }
    }
    return 0;
  }
}
