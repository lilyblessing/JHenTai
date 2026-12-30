import 'package:drift/drift.dart' show Value;
import 'package:jhentai/src/database/dao/local_favorite_tag_store.dart';
import 'package:jhentai/src/database/database.dart';

/// In-memory [LocalFavoriteTagStore] with snapshot/rollback transaction
/// semantics and write-failure injection, for stage-2 offline tests.
class FakeLocalFavoriteTagStore implements LocalFavoriteTagStore {
  final List<LocalFavoriteTagData> rows = <LocalFavoriteTagData>[];
  int _nextId = 1;

  /// When set, the Nth write operation (1-based) throws instead of applying.
  int? failOnWriteNumber;
  int writeCount = 0;

  void seed(String tag, {bool blocked = false, int? color}) {
    rows.add(
      LocalFavoriteTagData(
        id: _nextId++,
        tag: tag,
        blockedOnEhSite: blocked,
        color: color,
        insertTime: DateTime.utc(2026),
      ),
    );
  }

  void _countWrite() {
    writeCount++;
    if (failOnWriteNumber != null && writeCount == failOnWriteNumber) {
      throw StateError('injected write failure #$writeCount');
    }
  }

  @override
  Future<List<LocalFavoriteTagData>> selectAll() async =>
      List<LocalFavoriteTagData>.of(rows);

  @override
  Future<int> insertIfAbsent(String tag) async {
    _countWrite();
    if (rows.any((LocalFavoriteTagData r) => r.tag == tag)) {
      return 0;
    }
    seed(tag);
    return 1;
  }

  @override
  Future<int> deleteTag(String tag) async {
    _countWrite();
    final int before = rows.length;
    rows.removeWhere((LocalFavoriteTagData r) => r.tag == tag);
    return before - rows.length;
  }

  @override
  Future<bool> existsTag(String tag) async =>
      rows.any((LocalFavoriteTagData r) => r.tag == tag);

  @override
  Future<void> updateColor(String tag, int? color) async {
    _countWrite();
    for (int i = 0; i < rows.length; i++) {
      if (rows[i].tag == tag) {
        rows[i] = rows[i].copyWith(color: Value<int?>(color));
      }
    }
  }

  @override
  Future<void> updateBlockedFlag(String tag, bool blocked) async {
    _countWrite();
    for (int i = 0; i < rows.length; i++) {
      if (rows[i].tag == tag) {
        rows[i] = rows[i].copyWith(blockedOnEhSite: blocked);
      }
    }
  }

  @override
  Future<T> transaction<T>(Future<T> Function() action) async {
    final List<LocalFavoriteTagData> snapshot =
        List<LocalFavoriteTagData>.of(rows);
    final int idSnapshot = _nextId;
    try {
      return await action();
    } catch (_) {
      rows
        ..clear()
        ..addAll(snapshot);
      _nextId = idSnapshot;
      rethrow;
    }
  }
}
