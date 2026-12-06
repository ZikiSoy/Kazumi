import 'package:kazumi/services/network/acceleration_mode.dart';
import 'package:kazumi/services/storage/storage.dart';

enum BangumiSearchApi implements AccelerationMode {
  auto,
  next,
  v0;

  static BangumiSearchApi get current =>
      values.asNameMap()[GStorage.getSetting(
        SettingsKeys.bangumiSearchApi,
      )] ??
      auto;

  @override
  String get label => switch (this) {
    auto => '自动',
    next => 'next (p1)',
    v0 => '官方 (v0)',
  };

  @override
  String get description => switch (this) {
    auto => '优先 next.bgm.tv，失败回退 api.bgm.tv（默认）',
    next => 'next.bgm.tv/p1/search/subjects（免密钥）',
    v0 => 'api.bgm.tv/v0/search/subjects',
  };
}
