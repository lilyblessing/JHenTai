import 'package:drift/drift.dart';

@TableIndex(name: 'idx_local_favorite_tag_tag', columns: {#tag}, unique: true)
class LocalFavoriteTag extends Table {
  @override
  String? get tableName => 'local_favorite_tag';

  IntColumn get id => integer().autoIncrement()();

  /// Normalized 'namespace:key' string.
  TextColumn get tag => text()();

  /// Tag is blocked (unsearchable) on E-Hentai site itself.
  BoolColumn get blockedOnEhSite =>
      boolean().withDefault(const Constant(false))();

  DateTimeColumn get insertTime => dateTime()();
}
