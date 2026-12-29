import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/local_favorite_detection.dart';

void main() {
  group('detectLocalFavoriteBannedTags', () {
    const List<String> sixTags = ['x0', 'x1', 'x2', 'x3', 'x4', 'x5'];

    Future<List<String>> detect(
      List<String> tags,
      Set<String> dirty, {
      bool Function(String)? isBuiltin,
      bool exPermission = false,
      Future<bool?> Function(List<String>)? overrideTest,
      void Function(int done, int total)? onProgress,
      bool Function()? isCancelled,
    }) {
      return detectLocalFavoriteBannedTags(
        tags: tags,
        isBuiltinBanned: isBuiltin ?? (_) => false,
        hasExPermission: exPermission,
        test:
            overrideTest ??
            (List<String> arr) async => !arr.any(dirty.contains),
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }

    test('finds a dirty tag in the left half', () async {
      expect(await detect(sixTags, {'x0'}), ['x0']);
    });

    test('finds a dirty tag in the right half', () async {
      expect(await detect(sixTags, {'x5'}), ['x5']);
    });

    test('finds dirty tags in both halves', () async {
      expect((await detect(sixTags, {'x0', 'x5'})).toSet(), {'x0', 'x5'});
    });

    test('finds a dirty tag in the middle', () async {
      expect(await detect(sixTags, {'x3'}), ['x3']);
    });

    test('all clean finishes with a single request', () async {
      int calls = 0;
      final List<String> result = await detect(
        sixTags,
        {},
        overrideTest: (List<String> arr) async {
          calls++;
          return true;
        },
      );
      expect(result, isEmpty);
      expect(calls, 1);
    });

    test('unknown aborts and keeps only already confirmed results', () async {
      int calls = 0;
      final List<String> result = await detect(
        ['builtin', ...sixTags],
        {},
        isBuiltin: (String tag) => tag == 'builtin',
        overrideTest: (List<String> arr) async {
          calls++;
          if (calls == 1) return false; // whole remaining batch is dirty
          if (arr.contains('x0')) return false; // left half dirty
          return null; // later test unknown -> abort
        },
      );
      expect(result, contains('builtin'));
      expect(result, isNot(contains('x1')));
    });

    test('EX permission skips every network test', () async {
      int calls = 0;
      final List<String> result = await detect(
        sixTags,
        {'x0'},
        exPermission: true,
        overrideTest: (List<String> arr) async {
          calls++;
          return false;
        },
      );
      expect(result, isEmpty);
      expect(calls, 0);
    });
  });
}
