import 'package:drift/drift.dart';
import 'package:jhentai/src/database/database.dart';

/// Storage seam for local-favorite tags.
///
/// Production uses [DriftLocalFavoriteTagStore] over the global [appDb].
/// Tests may inject an in-memory Drift database or a fake store with its own
/// transaction/rollback semantics; service code must not touch static DAOs.
abstract class LocalFavoriteTagStore {
  Future<List<LocalFavoriteTagData>> selectAll();
  Future<int> insertIfAbsent(String tag);
  Future<int> deleteTag(String tag);
  Future<bool> existsTag(String tag);
  Future<void> updateColor(String tag, int? color);
  Future<void> updateBlockedFlag(String tag, bool blocked);
  Future<T> transaction<T>(Future<T> Function() action);
}

class DriftLocalFavoriteTagStore implements LocalFavoriteTagStore {
  final AppDb Function()? _databaseProvider;

  DriftLocalFavoriteTagStore({AppDb Function()? databaseProvider}) : _databaseProvider = databaseProvider;

  AppDb get _db => _databaseProvider?.call() ?? appDb;

  @override
  Future<List<LocalFavoriteTagData>> selectAll() => _db.select(_db.localFavoriteTag).get();

  @override
  Future<int> insertIfAbsent(String tag) {
    return _db
        .into(_db.localFavoriteTag)
        .insert(
          LocalFavoriteTagCompanion.insert(tag: tag, insertTime: DateTime.now()),
          mode: InsertMode.insertOrIgnore,
        );
  }

  @override
  Future<int> deleteTag(String tag) {
    return (_db.delete(_db.localFavoriteTag)..where((t) => t.tag.equals(tag))).go();
  }

  @override
  Future<bool> existsTag(String tag) {
    return (_db.select(_db.localFavoriteTag)..where((t) => t.tag.equals(tag))).get().then((value) => value.isNotEmpty);
  }

  @override
  Future<void> updateColor(String tag, int? color) {
    return (_db.update(_db.localFavoriteTag)..where((t) => t.tag.equals(tag))).write(
      LocalFavoriteTagCompanion(color: Value(color)),
    );
  }

  @override
  Future<void> updateBlockedFlag(String tag, bool blocked) {
    return (_db.update(_db.localFavoriteTag)..where((t) => t.tag.equals(tag))).write(
      LocalFavoriteTagCompanion(blockedOnEhSite: Value(blocked)),
    );
  }

  @override
  Future<T> transaction<T>(Future<T> Function() action) => _db.transaction(action);
}
