import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/utils/local_favorite_tag_util.dart';

import '../support/fake_local_favorite_tag_store.dart';
import '../support/path_service_harness.dart';

/// Stage-2 D1/D2 color regression: isolated service + fake store,
/// recompute-before-UI-listener ordering, server watched colors untouched.

GalleryTag _tag(String namespace, String key, {Color? serverColor}) {
  return GalleryTag(
    tagData: TagData(namespace: namespace, key: key),
    color: serverColor,
    backgroundColor: serverColor,
  );
}

void main() {
  setUpAll(initPathServiceForTests);
  test('D1 color edit and delete recompute tracked tag; server color untouched',
      () async {
    final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore()
      ..seed('artist:painted', color: 0xFF204060);
    final LocalFavoriteService service = LocalFavoriteService(store: store);
    await service.refreshFavoriteCache();

    final GalleryTag local = _tag('artist', 'painted');
    final GalleryTag server =
        _tag('artist', 'painted', serverColor: const Color(0xFFAA0000));
    addColor2LocalFavoriteTag(local, service: service);
    addColor2LocalFavoriteTag(server, service: service);
    expect(local.localFavoriteColor, isTrue);
    expect(local.backgroundColor, const Color(0xFF204060));
    expect(server.localFavoriteColor, isFalse);
    expect(server.backgroundColor, const Color(0xFFAA0000));

    await store.updateColor('artist:painted', 0xFF60A040);
    await service.refreshFavoriteCache();
    expect(local.backgroundColor, const Color(0xFF60A040),
        reason: 'edit must recompute live tag');
    expect(server.backgroundColor, const Color(0xFFAA0000));

    await store.deleteTag('artist:painted');
    await service.refreshFavoriteCache();
    expect(local.localFavoriteColor, isFalse,
        reason: 'delete must clear local color');
    expect(local.backgroundColor, isNull);
    expect(server.backgroundColor, const Color(0xFFAA0000));
  });

  test('D2 priority recompute runs before plain UI change listeners', () async {
    final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore()
      ..seed('artist:ordered', color: 0xFF101010);
    final LocalFavoriteService service = LocalFavoriteService(store: store);
    await service.refreshFavoriteCache();

    final GalleryTag tag = _tag('artist', 'ordered');
    addColor2LocalFavoriteTag(tag, service: service);

    Color? seenByUiListener;
    service.addFavoriteChangeListener(() {
      seenByUiListener = tag.backgroundColor;
    });

    await store.updateColor('artist:ordered', 0xFFF0F0F0);
    await service.refreshFavoriteCache();
    expect(seenByUiListener, const Color(0xFFF0F0F0),
        reason: 'UI listener must observe already-recomputed color');
  });

  test('quick-follow: tag colored after it becomes a favorite', () async {
    final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
    final LocalFavoriteService service = LocalFavoriteService(store: store);
    await service.refreshFavoriteCache();

    final GalleryTag tag = _tag('group', 'later');
    addColor2LocalFavoriteTag(tag, service: service);
    expect(tag.localFavoriteColor, isFalse);

    store.seed('group:later', color: 0xFF334455);
    await service.refreshFavoriteCache();
    expect(tag.localFavoriteColor, isTrue);
    expect(tag.backgroundColor, const Color(0xFF334455));
  });
}
