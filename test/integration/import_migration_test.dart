import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/service/local_favorite_import_service.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../support/fake_local_favorite_tag_store.dart';
import '../support/path_service_harness.dart';

/// Stage-2 import transaction (B1-B8 service part) and Drift migration
/// (C1-C4) tests. Offline; migration fixtures are bare-SQL temp files.

LocalFavoriteImportService _importer(FakeLocalFavoriteTagStore store) {
  return LocalFavoriteImportService(
    store: store,
    isBuiltinBanned: (String tag) => tag.endsWith(':loli'),
  );
}

void main() {
  setUpAll(initPathServiceForTests);
  group('B import service', () {
    test('B1/B4/B8 counts: new, invalid skipped, empty input', () async {
      final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
      final LocalFavoriteImportResult r =
          await _importer(store).importTags(<Object?>[
        'artist:alpha',
        <String, Object?>{'tag': 'group:beta', 'color': 0xFF112233},
        'not-a-tag',
        <String, Object?>{'tag': 'artist:gamma', 'color': -1},
        <String, Object?>{'tag': 'artist:delta', 'blockedOnEhSite': 'yes'},
        42,
      ]);
      expect(r.imported, 2);
      expect(r.duplicates, 0);
      expect(r.skipped, 4);
      expect(store.rows.map((e) => e.tag),
          containsAll(<String>['artist:alpha', 'group:beta']));
      expect(store.rows.firstWhere((e) => e.tag == 'group:beta').color,
          0xFF112233);

      final LocalFavoriteImportResult empty =
          await _importer(store).importTags(<Object?>[]);
      expect((empty.imported, empty.duplicates, empty.skipped), (0, 0, 0));
    });

    test(
        'B3/B5 duplicates, alias rows, in-file repeats update blocked/color on all rows',
        () async {
      final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore()
        ..seed('f:alias-key') // legacy alias of female:alias-key
        ..seed('artist:existing');
      final LocalFavoriteImportResult r =
          await _importer(store).importTags(<Object?>[
        <String, Object?>{
          'tag': 'female:alias-key',
          'color': 0xFF445566,
          'blockedOnEhSite': true
        },
        'artist:existing',
        'artist:fresh',
        <String, Object?>{'tag': 'artist:fresh', 'color': 0xFF778899},
      ]);
      expect(r.imported, 1);
      expect(r.duplicates, 3);
      expect(r.skipped, 0);
      final alias = store.rows.firstWhere((e) => e.tag == 'f:alias-key');
      expect(alias.color, 0xFF445566,
          reason: 'duplicate update must land on alias row');
      expect(alias.blockedOnEhSite, isTrue);
      expect(store.rows.where((e) => e.tag == 'female:alias-key'), isEmpty,
          reason: 'alias duplicate must not create a second row');
      expect(store.rows.firstWhere((e) => e.tag == 'artist:fresh').color,
          0xFF778899);
    });

    test('B2 write failure on Nth write rolls back the whole batch', () async {
      final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore()
        ..seed('artist:before');
      store.failOnWriteNumber = 3;
      await expectLater(
        _importer(store)
            .importTags(<Object?>['artist:one', 'artist:two', 'artist:three']),
        throwsStateError,
      );
      expect(store.rows.map((e) => e.tag).toList(), <String>['artist:before'],
          reason: 'earlier rows of the batch must be rolled back');
    });

    test('non-list payload throws FormatException and writes nothing',
        () async {
      final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
      await expectLater(
          _importer(store).importTags(<String, Object?>{'tag': 'artist:x'}),
          throwsFormatException);
      expect(store.rows, isEmpty);
    });

    test('builtin banned tag imports as blocked', () async {
      final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
      await _importer(store).importTags(<Object?>['parody:loli']);
      expect(store.rows.single.blockedOnEhSite, isTrue);
    });
  });

  group('C Drift migration fixtures', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('jhentai_stage2_migration_');
    });

    tearDown(() {
      tmp.deleteSync(recursive: true);
    });

    File fixtureDb(String name, void Function(sqlite.Database db) build) {
      final File file = File('${tmp.path}/$name.sqlite');
      final sqlite.Database db = sqlite.sqlite3.open(file.path);
      build(db);
      db.dispose();
      return file;
    }

    test('C1 v26 without color column upgrades, rows and alias preserved',
        () async {
      final File file = fixtureDb('v26', (sqlite.Database db) {
        db.execute('''
          CREATE TABLE local_favorite_tag (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            tag TEXT NOT NULL,
            blocked_on_eh_site INTEGER NOT NULL DEFAULT 0,
            insert_time INTEGER NOT NULL
          );
          CREATE UNIQUE INDEX idx_local_favorite_tag_tag ON local_favorite_tag(tag);
          INSERT INTO local_favorite_tag(tag, blocked_on_eh_site, insert_time)
            VALUES ('artist:kept', 0, 1700000000), ('f:alias-key', 1, 1700000000);
          PRAGMA user_version = 26;
        ''');
      });
      final AppDb db = AppDb.withExecutor(NativeDatabase(file));
      final List<LocalFavoriteTagData> rows =
          await db.select(db.localFavoriteTag).get();
      expect(rows.map((r) => r.tag),
          containsAll(<String>['artist:kept', 'f:alias-key']));
      expect(rows.every((r) => r.color == null), isTrue);
      expect(rows.firstWhere((r) => r.tag == 'f:alias-key').blockedOnEhSite,
          isTrue);
      await db.close();
    });

    test(
        'C2 v25 without local_favorite_tag creates table with color, no duplicate-column error',
        () async {
      final File file = fixtureDb('v25', (sqlite.Database db) {
        db.execute('PRAGMA user_version = 25;');
      });
      final AppDb db = AppDb.withExecutor(NativeDatabase(file));
      await db.into(db.localFavoriteTag).insert(
            LocalFavoriteTagCompanion.insert(
              tag: 'artist:new',
              insertTime: DateTime.utc(2026),
            ),
          );
      final List<LocalFavoriteTagData> rows =
          await db.select(db.localFavoriteTag).get();
      expect(rows.single.tag, 'artist:new');
      expect(rows.single.color, isNull);
      await db.close();
    });

    test('C3 v27 reopen is a no-op and data survives', () async {
      final File file = File('${tmp.path}/v27.sqlite');
      AppDb db = AppDb.withExecutor(NativeDatabase(file));
      await db.into(db.localFavoriteTag).insert(
            LocalFavoriteTagCompanion.insert(
              tag: 'artist:stable',
              insertTime: DateTime.utc(2026),
            ),
          );
      await db.close();

      db = AppDb.withExecutor(NativeDatabase(file));
      final List<LocalFavoriteTagData> rows =
          await db.select(db.localFavoriteTag).get();
      expect(rows.single.tag, 'artist:stable');
      await db.close();
    });
  });
}
