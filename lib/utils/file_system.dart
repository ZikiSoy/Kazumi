import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

Future<String> getDefaultDownloadDirectory() async {
  final appSupport = await getApplicationSupportDirectory();
  return path.join(appSupport.path, 'downloads');
}

/// App-private directory for temporary download segments, resume validators,
/// and cached danmaku files so user-visible download directories remain flat
/// with no subdirectories or temporary clutter.
Future<String> getDownloadStagingDirectory() async {
  final appSupport = await getApplicationSupportDirectory();
  return path.join(appSupport.path, 'download_staging');
}

/// Moves [source] to [destinationPath], falling back to streaming copy+delete
/// when source and destination reside on different filesystems/mount points
/// (such as internal app storage vs SD card on Android).
Future<File> moveOrCopyFile(File source, String destinationPath) async {
  final destination = File(destinationPath);
  await destination.parent.create(recursive: true);
  if (await destination.exists()) {
    await destination.delete();
  }
  try {
    return await source.rename(destinationPath);
  } on FileSystemException {
    final tmpDest = File('$destinationPath.moving_${DateTime.now().microsecondsSinceEpoch}');
    try {
      await source.copy(tmpDest.path);
      final moved = await tmpDest.rename(destinationPath);
      if (await source.exists()) {
        await source.delete();
      }
      return moved;
    } catch (_) {
      if (await tmpDest.exists()) {
        try {
          await tmpDest.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }
}

Future<void> ensureDirectoryWritable(String directoryPath) async {
  final directory = Directory(directoryPath);
  await directory.create(recursive: true);

  final probe = File(path.join(
    directoryPath,
    '.kazumi_write_test_${DateTime.now().microsecondsSinceEpoch}.tmp',
  ));

  try {
    await probe.writeAsString('ok', flush: true);
  } finally {
    try {
      if (await probe.exists()) {
        await probe.delete();
      }
    } on FileSystemException {
      // The write check already succeeded; a leftover probe is not fatal.
    }
  }
}
