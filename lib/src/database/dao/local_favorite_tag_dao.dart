import 'package:drift/drift.dart';

import '../database.dart';

class LocalFavoriteTagDao {
  static Future<List<LocalFavoriteTagData>> selectAll() {
    return (appDb.select(appDb.localFavoriteTag)).get();
  }

  static Future<int> upsertTag(LocalFavoriteTagCompanion tag) {
    return appDb.into(appDb.localFavoriteTag).insertOnConflictUpdate(tag);
  }

  static Future<int> insertIfAbsent(String tag) {
    return appDb
        .into(appDb.localFavoriteTag)
        .insert(
          LocalFavoriteTagCompanion.insert(
            tag: tag,
            insertTime: DateTime.now(),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }

  static Future<int> deleteTag(String tag) {
    return (appDb.delete(
      appDb.localFavoriteTag,
    )..where((t) => t.tag.equals(tag))).go();
  }

  static Future<bool> existsTag(String tag) {
    return (appDb.select(
      appDb.localFavoriteTag,
    )..where((t) => t.tag.equals(tag))).get().then((value) => value.isNotEmpty);
  }

  static Future<void> updateColor(String tag, int? color) {
    return (appDb.update(appDb.localFavoriteTag)..where((t) => t.tag.equals(tag))).write(
      LocalFavoriteTagCompanion(color: Value(color)),
    );
  }

  static Future<void> updateBlockedFlag(String tag, bool blocked) {
    return (appDb.update(appDb.localFavoriteTag)
          ..where((t) => t.tag.equals(tag)))
        .write(LocalFavoriteTagCompanion(blockedOnEhSite: Value(blocked)));
  }
}
