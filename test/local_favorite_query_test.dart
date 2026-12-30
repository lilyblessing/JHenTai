import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/local_favorite_query.dart';

void main() {
  group('combineLocalFavoriteSearchKeyword', () {
    test('keeps only local OR group when user keyword is empty', () {
      expect(combineLocalFavoriteSearchKeyword(r'~artist:"a$" ~artist:"b$"', null), r'~artist:"a$" ~artist:"b$"');
      expect(combineLocalFavoriteSearchKeyword(r'~artist:"a$"', '   '), r'~artist:"a$"');
    });

    test('appends language or exclusion keyword as AND constraint', () {
      expect(
        combineLocalFavoriteSearchKeyword(r'~artist:"a$"', r' language:"japanese$" '),
        r'~artist:"a$" language:"japanese$"',
      );
      expect(
        combineLocalFavoriteSearchKeyword(r'~group:"g$" ~artist:"a$"', '-"COMIC BAVEL"'),
        r'~group:"g$" ~artist:"a$" -"COMIC BAVEL"',
      );
    });
  });
}
