import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/local_favorite_tag_key.dart';

void main() {
  group('LocalFavoriteTagKey', () {
    test('normalizes namespace abbreviation and lower-cases key', () {
      expect(LocalFavoriteTagKey.tryParse('f:SomeKey')?.canonical, 'female:somekey');
      expect(LocalFavoriteTagKey.tryParse('F:KEY')?.canonical, 'female:key');
      expect(LocalFavoriteTagKey.tryParse('female:  Mixed Case  ')?.canonical, 'female:mixed case');
    });

    test('builds a quoted exact OR term from canonical key', () {
      expect(LocalFavoriteTagKey.tryParse('f:SomeKey')?.searchTerm, r'~female:"somekey$"');
    });

    test('rejects unknown namespaces, missing parts and query metacharacters', () {
      for (final String raw in [
        'notans:abc',
        'female:',
        ':key',
        'female:a"b',
        r'female:a$b',
        r'female:a\b',
        'female:a\nb',
      ]) {
        expect(LocalFavoriteTagKey.tryParse(raw), isNull, reason: raw);
      }
    });

    test('fromParts matches tryParse', () {
      expect(LocalFavoriteTagKey.fromParts('cos', 'Actor Name')?.canonical, 'cosplayer:actor name');
    });
  });
}
