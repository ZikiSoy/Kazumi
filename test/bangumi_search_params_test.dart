import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/utils/search_parser.dart';

void main() {
  group('BangumiApi.buildBangumiSearchParams', () {
    test('keeps default search params compatible', () {
      final params = BangumiApi.buildBangumiSearchParams('frieren');
      final filter = params['filter'] as Map<String, dynamic>;

      expect(params['keyword'], 'frieren');
      expect(params['sort'], 'heat');
      expect(filter['type'], [2]);
      expect(filter['tag'], isEmpty);
      expect(filter['rank'], [">=0", "<=99999"]);
      expect(filter['nsfw'], isFalse);
    });

    test('builds advanced filter params', () {
      final params = BangumiApi.buildBangumiSearchParams(
        'bocchi',
        tags: ['音乐', '漫画改'],
        sort: 'score',
        dateRange: const SearchDateRange(
          start: '2022-09-01',
          end: '2022-12-01',
        ),
        rankRange: const SearchIntRange(min: 1, max: 1000),
        scoreRange: const SearchDoubleRange(min: 8.0, max: 10.0),
        weekdays: const [6, 1],
      );
      final filter = params['filter'] as Map<String, dynamic>;

      expect(params['keyword'], 'bocchi');
      expect(params['sort'], 'score');
      expect(filter['tag'], ['音乐', '漫画改']);
      expect(filter['air_date'], [">=2022-09-01", "<2022-12-01"]);
      expect(filter['rank'], [">=1", "<=1000"]);
      expect(filter['rating'], [">=8.0", "<=10.0"]);
      expect(filter['air_weekday'], [1, 6]);
      expect(filter['nsfw'], isFalse);
    });
  });

  group('BangumiApi.buildBangumiNextSearchParams', () {
    test('uses date filter and p1-compatible integer rating bounds', () {
      final params = BangumiApi.buildBangumiNextSearchParams(
        'frieren',
        tags: ['奇幻'],
        sort: 'score',
        dateRange: const SearchDateRange(
          start: '2023-09-01',
          end: '2023-12-01',
        ),
        scoreRange: const SearchDoubleRange(min: 8.5, max: 10.0),
      );
      final filter = params['filter'] as Map<String, dynamic>;

      expect(params['keyword'], 'frieren');
      expect(params['sort'], 'score');
      expect(filter['type'], [2]);
      expect(filter['tag'], ['奇幻']);
      expect(filter['date'], ['>=2023-09-01', '<2023-12-01']);
      expect(filter.containsKey('air_date'), isFalse);
      // Max 10.0 is omitted because next.bgm.tv/p1 rejects `<=10`.
      expect(filter['rating'], ['>=8']);
      expect(filter['nsfw'], isFalse);
    });

    test('includes upper integer rating bound when below 10', () {
      final params = BangumiApi.buildBangumiNextSearchParams(
        'frieren',
        scoreRange: const SearchDoubleRange(min: 7.0, max: 9.0),
      );
      final filter = params['filter'] as Map<String, dynamic>;
      expect(filter['rating'], ['>=7', '<=9']);
    });
  });
}
