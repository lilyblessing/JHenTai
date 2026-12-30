import 'package:jhentai/src/database/dao/local_favorite_tag_store.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/utils/local_favorite_tag_key.dart';

/// Result counts for one validated import attempt.
class LocalFavoriteImportResult {
  final int imported;
  final int duplicates;
  final int skipped;

  const LocalFavoriteImportResult({
    required this.imported,
    required this.duplicates,
    required this.skipped,
  });
}

/// Validates and atomically writes local-favorite export data.
///
/// Storage and builtin-banned knowledge are injected. The whole import runs in
/// one [LocalFavoriteTagStore.transaction], so any write failure rolls back the
/// earlier rows of this batch. Counts are returned for UI feedback/tests.
class LocalFavoriteImportService {
  final LocalFavoriteTagStore _store;
  final bool Function(String tag) _isBuiltinBanned;

  LocalFavoriteImportService({
    required LocalFavoriteTagStore store,
    required bool Function(String tag) isBuiltinBanned,
  }) : _store = store,
       _isBuiltinBanned = isBuiltinBanned;

  Future<LocalFavoriteImportResult> importTags(Object? decoded) async {
    if (decoded is! List) {
      throw const FormatException('local favorite import expects a JSON list');
    }
    int imported = 0;
    int duplicates = 0;
    int skipped = 0;

    await _store.transaction(() async {
      List<LocalFavoriteTagData> existingRows = await _store.selectAll();
      Map<String, List<String>> existingByKey = {};
      for (LocalFavoriteTagData row in existingRows) {
        String key = LocalFavoriteTagKey.tryParse(row.tag)?.canonical ?? row.tag.toLowerCase();
        existingByKey.putIfAbsent(key, () => []).add(row.tag);
      }
      for (Object? item in decoded) {
        String? rawTag;
        bool blocked = false;
        int? color;
        if (item is String) {
          rawTag = item;
        } else if (item is Map) {
          Object? tagValue = item['tag'];
          Object? blockedValue = item['blockedOnEhSite'];
          Object? colorValue = item['color'];
          if (tagValue is String &&
              (blockedValue == null || blockedValue is bool) &&
              (colorValue == null || (colorValue is int && colorValue >= 0 && colorValue <= 0xFFFFFFFF))) {
            rawTag = tagValue;
            blocked = blockedValue == true;
            color = colorValue as int?;
          }
        }

        String? tag = LocalFavoriteTagKey.tryParse(rawTag)?.canonical;
        if (tag == null) {
          skipped++;
          continue;
        }
        List<String> rows = existingByKey[tag] ?? [];
        if (rows.isNotEmpty) {
          duplicates++;
        } else {
          await _store.insertIfAbsent(tag);
          rows = [tag];
          existingByKey[tag] = rows;
          imported++;
        }
        /// 历史别名行（如 f:key）与规范行同一逻辑 tag：更新要落到所有命中的原始行，
        /// 否则 duplicates 会吞掉 blocked/color 更新。
        for (String rawRow in rows) {
          if (blocked || _isBuiltinBanned(tag)) {
            await _store.updateBlockedFlag(rawRow, true);
          }
          if (color != null) {
            await _store.updateColor(rawRow, color);
          }
        }
      }
    });

    return LocalFavoriteImportResult(imported: imported, duplicates: duplicates, skipped: skipped);
  }
}
