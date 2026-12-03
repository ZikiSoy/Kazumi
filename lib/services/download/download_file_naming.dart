import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

const Set<String> _knownVideoExtensions = {
  'mp4',
  'mkv',
  'webm',
  'mov',
  'flv',
  'ts',
  'avi',
  'm4v',
  'm3u8',
};

const Map<String, String> _contentTypeToExtension = {
  'video/mp4': 'mp4',
  'video/x-m4v': 'm4v',
  'video/x-matroska': 'mkv',
  'video/webm': 'webm',
  'video/quicktime': 'mov',
  'video/mp2t': 'ts',
  'video/x-flv': 'flv',
  'video/x-msvideo': 'avi',
  'application/vnd.apple.mpegurl': 'm3u8',
  'application/x-mpegurl': 'm3u8',
};

final _illegalFilenameChars = RegExp(r'[<>:"/\\|?*\x00-\x1F]');
final _multiWhitespace = RegExp(r'\s+');
final _multiDots = RegExp(r'\.{2,}');

// Explicit season patterns checked in priority order.
final List<RegExp> _seasonPatterns = [
  // Chinese / Japanese explicit season markers: 第二季, 第2季, 第3期, 第十季, 第2部
  RegExp(r'第\s*([0-9]{1,2}|[一二三四五六七八九十百零两]+)\s*[季期部]'),
  // English ordinal season markers: 2nd Season, 3rd season
  RegExp(
    r'(?:^|[\s\.\-_\(\[\【（:])(\d{1,2})(?:st|nd|rd|th)\s+season(?=$|[\s\.\-_\)\]】）:~～])',
    caseSensitive: false,
  ),
  // English Season N: Season 2, Season 02
  RegExp(
    r'(?:^|[\s\.\-_\(\[\【（:])season\s*0?(\d{1,2})(?=$|[\s\.\-_\)\]】）:~～])',
    caseSensitive: false,
  ),
  // Compact S2 / S02 marker as a standalone token
  RegExp(
    r'(?:^|[\s\.\-_\(\[\【（:])S0?(\d{1,2})(?=$|[\s\.\-_\)\]】）:~～])',
    caseSensitive: false,
  ),
];

// Trailing season suffix patterns stripped from display title when season is emitted as sXX.
final List<RegExp> _trailingSeasonSuffixPatterns = [
  RegExp(r'[\s\.\-_]*第\s*(?:[0-9]{1,2}|[一二三四五六七八九十百零两]+)\s*[季期部]\s*$'),
  RegExp(
    r'[\s\.\-_:]*(?:\d{1,2})(?:st|nd|rd|th)\s+season\s*$',
    caseSensitive: false,
  ),
  RegExp(
    r'[\s\.\-_:]*season\s*0?\d{1,2}\s*$',
    caseSensitive: false,
  ),
  RegExp(
    r'[\s\.\-_:]*S0?\d{1,2}\s*$',
    caseSensitive: false,
  ),
];

/// Parses an Arabic or simple Chinese numeral (1..99) into an integer.
int? parseSeasonNumberToken(String raw) {
  final token = raw.trim();
  if (token.isEmpty) return null;

  final arabic = int.tryParse(token);
  if (arabic != null) {
    return (arabic >= 1 && arabic <= 99) ? arabic : null;
  }

  const digits = <String, int>{
    '零': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };

  if (token == '十') return 10;
  if (token.contains('十')) {
    final parts = token.split('十');
    if (parts.length != 2) return null;
    final tens = parts[0].isEmpty ? 1 : digits[parts[0]];
    final ones = parts[1].isEmpty ? 0 : digits[parts[1]];
    if (tens == null || ones == null) return null;
    final value = tens * 10 + ones;
    return (value >= 1 && value <= 99) ? value : null;
  }

  if (token.length == 1) {
    final value = digits[token];
    return (value != null && value >= 1) ? value : null;
  }
  return null;
}

/// Extracts season number from Bangumi metadata (display name, original name,
/// and aliases). Returns `null` when no explicit season metadata exists.
int? extractSeasonMetadata({
  String? bangumiName,
  String? bangumiOriginalName,
  Iterable<String> aliases = const [],
}) {
  final candidates = <String>[
    if (bangumiName != null && bangumiName.trim().isNotEmpty) bangumiName,
    if (bangumiOriginalName != null && bangumiOriginalName.trim().isNotEmpty)
      bangumiOriginalName,
    ...aliases.where((alias) => alias.trim().isNotEmpty),
  ];

  for (final candidate in candidates) {
    for (final pattern in _seasonPatterns) {
      final match = pattern.firstMatch(candidate);
      if (match == null) continue;
      final token = match.group(1);
      if (token == null) continue;
      final season = parseSeasonNumberToken(token);
      if (season != null) return season;
    }
  }
  return null;
}

/// Removes a redundant trailing season suffix from [title] when the season is
/// already encoded as `sXX` in the filename.
String stripTrailingSeasonSuffix(String title) {
  var result = title.trim();
  for (final pattern in _trailingSeasonSuffixPatterns) {
    final stripped = result.replaceFirst(pattern, '').trim();
    if (stripped.isNotEmpty && stripped != result) {
      result = stripped;
      break;
    }
  }
  return result.isEmpty ? title.trim() : result;
}

/// Formats `[sXX]eYY` with zero-padded episode (and season when present).
/// When [season] is null or <= 0, omits `sXX` and returns `eYY`.
String formatEpisodeCode({
  int? season,
  required int episodeNumber,
}) {
  final safeEpisode = episodeNumber < 0 ? 0 : episodeNumber;
  final episodePart = 'e${safeEpisode.toString().padLeft(2, '0')}';
  if (season != null && season > 0) {
    final seasonPart = 's${season.toString().padLeft(2, '0')}';
    return '$seasonPart$episodePart';
  }
  return episodePart;
}

/// Sanitizes a single dot-delimited filename component.
String sanitizeFileNameSegment(
  String raw, {
  int maxUtf8Bytes = 120,
}) {
  var value = raw
      .replaceAll(_illegalFilenameChars, '_')
      .replaceAll(_multiWhitespace, ' ')
      .trim();
  // Trim leading/trailing dots and collapse consecutive dots so segments join cleanly.
  value = value.replaceAll(_multiDots, '.');
  while (value.startsWith('.') || value.startsWith(' ')) {
    value = value.substring(1);
  }
  while (value.endsWith('.') || value.endsWith(' ')) {
    value = value.substring(0, value.length - 1);
  }
  if (value.isEmpty) return '';

  return _truncateUtf8(value, maxUtf8Bytes).trim();
}

String _truncateUtf8(String input, int maxBytes) {
  if (utf8.encode(input).length <= maxBytes) return input;
  final buffer = StringBuffer();
  var used = 0;
  for (final rune in input.runes) {
    final ch = String.fromCharCode(rune);
    final chBytes = utf8.encode(ch).length;
    if (used + chBytes > maxBytes) break;
    buffer.write(ch);
    used += chBytes;
  }
  var truncated = buffer.toString().trim();
  while (truncated.endsWith('.')) {
    truncated = truncated.substring(0, truncated.length - 1).trim();
  }
  return truncated;
}

/// Formats `[source]` as `下载站.下载源` (`pluginName.roadName`).
String formatSourceTag({
  required String pluginName,
  String roadName = '',
}) {
  final site = sanitizeFileNameSegment(pluginName, maxUtf8Bytes: 48);
  final road = sanitizeFileNameSegment(roadName, maxUtf8Bytes: 48);
  if (site.isNotEmpty && road.isNotEmpty && site != road) {
    return '$site.$road';
  }
  if (site.isNotEmpty) return site;
  if (road.isNotEmpty) return road;
  return 'unknown';
}

/// Infers the video file extension from URL path and/or HTTP `Content-Type`.
String inferVideoExtension({
  required String url,
  String? contentType,
  String fallback = 'mp4',
}) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.pathSegments.isNotEmpty) {
    final last = uri.pathSegments.last;
    final ext = path.extension(last).replaceFirst('.', '').toLowerCase();
    if (_knownVideoExtensions.contains(ext) && ext != 'm3u8') {
      return ext;
    }
  }
  if (contentType != null && contentType.trim().isNotEmpty) {
    final mime = contentType.split(';').first.trim().toLowerCase();
    final mapped = _contentTypeToExtension[mime];
    if (mapped != null && mapped != 'm3u8') {
      return mapped;
    }
  }
  return fallback;
}

/// Builds the renamed flat download filename:
/// - With season metadata: `剧名.s[season]e[episode].[下载站].[下载源].[ext]`
/// - Without season metadata: `剧名.e[episode].[下载站].[下载源].[ext]`
String buildDownloadFileName({
  required String bangumiName,
  String? bangumiOriginalName,
  Iterable<String> aliases = const [],
  int? seasonOverride,
  required int episodeNumber,
  required String pluginName,
  String roadName = '',
  required String extension,
}) {
  final season = seasonOverride ??
      extractSeasonMetadata(
        bangumiName: bangumiName,
        bangumiOriginalName: bangumiOriginalName,
        aliases: aliases,
      );
  final rawTitle =
      season != null ? stripTrailingSeasonSuffix(bangumiName) : bangumiName;
  final title = sanitizeFileNameSegment(rawTitle, maxUtf8Bytes: 110);
  final effectiveTitle = title.isEmpty ? 'video' : title;
  final episodeCode = formatEpisodeCode(
    season: season,
    episodeNumber: episodeNumber,
  );
  final sourceTag = formatSourceTag(
    pluginName: pluginName,
    roadName: roadName,
  );
  final cleanExt = sanitizeFileNameSegment(
    extension.replaceFirst('.', '').toLowerCase(),
    maxUtf8Bytes: 12,
  );
  final effectiveExt = cleanExt.isEmpty ? 'mp4' : cleanExt;
  return '$effectiveTitle.$episodeCode.$sourceTag.$effectiveExt';
}

/// Resolves a destination path inside [outputDir]. If an unrelated file already
/// occupies the exact name (different from [existingOwnedPath]), appends a
/// numeric suffix to avoid clobbering another show's file.
Future<String> resolveFlatOutputPath({
  required String outputDir,
  required String fileName,
  String existingOwnedPath = '',
}) async {
  final primaryPath = path.join(outputDir, fileName);
  if (existingOwnedPath.isNotEmpty &&
      path.equals(primaryPath, existingOwnedPath)) {
    return primaryPath;
  }
  if (!await File(primaryPath).exists()) {
    return primaryPath;
  }
  final ext = path.extension(fileName);
  final stem = fileName.substring(0, fileName.length - ext.length);
  for (var index = 2; index <= 999; index++) {
    final candidate = path.join(outputDir, '$stem.$index$ext');
    if ((existingOwnedPath.isNotEmpty &&
            path.equals(candidate, existingOwnedPath)) ||
        !await File(candidate).exists()) {
      return candidate;
    }
  }
  return primaryPath;
}
