import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/pages/local_favorite/manage/manage_local_favorite_page_logic.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';

import '../support/fake_local_favorite_tag_store.dart';
import '../support/path_service_harness.dart';

/// Stage-2 B6/B7 manage-logic import behavior over injected seams.

void main() {
  setUpAll(initPathServiceForTests);

  ManageLocalFavoritePageLogic logic(
    FakeLocalFavoriteTagStore store,
    List<String> toasts,
    Future<String?> Function() content,
  ) {
    return ManageLocalFavoritePageLogic(
      store: store,
      favoriteService: LocalFavoriteService(store: store),
      onToast: toasts.add,
      importContentProvider: content,
      translationLoader: (String ns, String key) async => null,
      translationLocaleProvider: () => 'en_US',
    );
  }

  test('B6 importing blocks re-entry; state resets and list refreshes after',
      () async {
    final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
    final List<String> toasts = <String>[];
    final Completer<String?> gate = Completer<String?>();
    final ManageLocalFavoritePageLogic l =
        logic(store, toasts, () => gate.future);

    final Future<void> importing = l.handleImportTags();
    expect(l.state.importing, isTrue);
    expect(l.state.isBusy, isTrue);

    await l.handleImportTags(); // rejected while busy, no queueing
    gate.complete(jsonEncode(<String>['artist:imported']));
    await importing;

    expect(l.state.importing, isFalse);
    expect(l.state.isBusy, isFalse);
    expect(store.rows.map((r) => r.tag), <String>['artist:imported']);
    expect(l.state.tags.map((t) => t.tag), <String>['artist:imported'],
        reason: 'finally refresh must reload the list');
  });

  test('B7 invalid JSON and user cancel reset importing, write nothing',
      () async {
    final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
    final List<String> toasts = <String>[];

    final ManageLocalFavoritePageLogic bad =
        logic(store, toasts, () async => 'not json');
    await bad.handleImportTags();
    expect(bad.state.importing, isFalse);
    expect(store.rows, isEmpty);
    expect(toasts, isNotEmpty, reason: 'failure must surface a toast');

    final ManageLocalFavoritePageLogic cancelled =
        logic(store, toasts, () async => null);
    await cancelled.handleImportTags();
    expect(cancelled.state.importing, isFalse);
    expect(store.rows, isEmpty);
  });
}
