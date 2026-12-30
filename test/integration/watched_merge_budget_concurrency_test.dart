import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_image.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/model/gallery_url.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/watched/watched_page_logic.dart';
import 'package:jhentai/src/pages/watched/watched_page_state.dart';
import 'package:jhentai/src/service/path_service.dart';

/// Stage-1 black-box tests over the four seams added in 4a1b010:
/// watchedPageFetcher / localFavoritePageFetcher / searchableTagsLoader /
/// hasLoggedInProvider. Covers the shared 8-request budget, budget-exhausted
/// continuation, unlogged-in budget, and N-06 entry mutual exclusion
/// (refresh / filter / jump vs loadMore) with Completer-controlled fetches.

String _ts(int minutesAgo) {
  final DateTime t =
      DateTime.utc(2026, 12, 30, 12).subtract(Duration(minutes: minutesAgo));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

Gallery _gallery(int gid, int minutesAgo, {String? tag}) {
  final LinkedHashMap<String, List<GalleryTag>> tags =
      LinkedHashMap<String, List<GalleryTag>>();
  if (tag != null) {
    final int i = tag.indexOf(':');
    tags[tag.substring(0, i)] = <GalleryTag>[
      GalleryTag(
          tagData: TagData(
              namespace: tag.substring(0, i), key: tag.substring(i + 1))),
    ];
  }
  return Gallery(
    galleryUrl: GalleryUrl(isEH: true, gid: gid, token: '0123456789'),
    title: 'g$gid',
    category: 'misc',
    cover: GalleryImage(url: 'https://example.invalid/$gid.jpg'),
    rating: 0,
    hasRated: false,
    publishTime: _ts(minutesAgo),
    isExpunged: false,
    tags: tags,
  );
}

LocalFavoriteTagData _tagData(int i) {
  return LocalFavoriteTagData(
    id: i,
    tag: 'artist:t$i',
    blockedOnEhSite: false,
    insertTime: DateTime.utc(2026),
  );
}

/// Extracts the first artist tag mentioned in a local OR keyword, so fake
/// local pages always carry a matching target tag (never look like bail).
String _firstArtistTag(String keyword) {
  final RegExpMatch? m = RegExp(r'artist:"(t\d+)\$"').firstMatch(keyword);
  return 'artist:${m!.group(1)}';
}

class _Harness {
  int watchedFetches = 0;
  int localFetches = 0;
  int get totalFetches => watchedFetches + localFetches;

  late final WatchedPageLogic logic;

  _Harness({
    required int tagCount,
    required bool loggedIn,
    required Future<GalleryPageInfo> Function(_Harness h, String? nextGid)
        watched,
    required Future<GalleryPageInfo> Function(
            _Harness h, SearchConfig config, String? nextGid)
        local,
  }) {
    logic = WatchedPageLogic(
      hasLoggedInProvider: () => loggedIn,
      searchableTagsLoader: () async => <LocalFavoriteTagData>[
        for (int i = 0; i < tagCount; i++) _tagData(i)
      ],
      watchedPageFetcher: ({String? prevGid, String? nextGid, DateTime? seek}) {
        watchedFetches++;
        return watched(this, nextGid);
      },
      localFavoritePageFetcher: (
          {required SearchConfig searchConfig, String? nextGid}) {
        localFetches++;
        return local(this, searchConfig, nextGid);
      },
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    // BasePageLogic.postHandleNewGalleries touches block-rule filtering,
    // whose error path logs to a file under pathService dirs. Point them at
    // a temp dir so the offline harness never hits uninitialized state.
    final Directory tmp =
        Directory.systemTemp.createTempSync('jhentai_stage1_');
    Directory('${tmp.path}/logs').createSync(recursive: true);
    pathService.tempDir = tmp;
    pathService.appDocDir = tmp;
    pathService.appSupportDir = tmp;
    pathService.systemDownloadDir = tmp;
  });

  tearDownAll(() async {
    // postHandleNewGalleries opens the real Drift DB (block rules); close it
    // so its background isolate does not keep the test process alive.
    await appDb.close();
  });

  group('N-08 shared request budget', () {
    test(
        'logged-in first call never exceeds 8 requests across watched + local batches',
        () async {
      // 60 tags -> 10 local batches; strict order needs every head known,
      // so the first call must stop at the budget instead of bursting.
      final _Harness h = _Harness(
        tagCount: 60,
        loggedIn: true,
        watched: (_Harness h, String? nextGid) async => GalleryPageInfo(
            galleries: <Gallery>[_gallery(1, 0)], nextGid: 'w2'),
        local: (_Harness h, SearchConfig config, String? nextGid) async =>
            GalleryPageInfo(
          galleries: <Gallery>[
            _gallery(1000 + h.localFetches, h.localFetches,
                tag: _firstArtistTag(config.keyword!))
          ],
          nextGid: 'l2',
        ),
      );

      final GalleryPageInfo info = await h.logic.getGalleryPage();
      expect(h.totalFetches, 8, reason: '1 watched + 7 local = budget cap');
      expect(info.galleries, isEmpty,
          reason: 'unknown heads remain: nothing may be emitted early');
      expect(info.nextGid, WatchedPageState.mergeSentinel);
    });

    test(
        'budget-exhausted empty page auto-continues and eventually emits in order, no duplicates',
        () async {
      final _Harness h = _Harness(
        tagCount: 60,
        loggedIn: true,
        watched: (_Harness h, String? nextGid) async => nextGid == null
            ? GalleryPageInfo(
                galleries: <Gallery>[_gallery(1, 500)], nextGid: 'w2')
            : GalleryPageInfo(galleries: const <Gallery>[], nextGid: null),
        local: (_Harness h, SearchConfig config, String? nextGid) async {
          if (nextGid != null) {
            return GalleryPageInfo(galleries: const <Gallery>[], nextGid: null);
          }
          final String tag = _firstArtistTag(config.keyword!);
          final int batch = int.parse(tag.substring('artist:t'.length)) ~/ 6;
          return GalleryPageInfo(
            galleries: <Gallery>[_gallery(100 + batch, batch * 10, tag: tag)],
            nextGid: 'l2',
          );
        },
      );

      await h.logic.loadMore();
      // Continuation is scheduled with Duration.zero; flush the event queue
      // until the list settles (bounded, deterministic: fakes resolve at once).
      for (int i = 0; i < 200 && h.logic.state.nextGid != null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      final List<int> gids =
          h.logic.state.galleries.map((Gallery g) => g.gid).toList();
      expect(gids, <int>[100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 1]);
      expect(gids.toSet().length, gids.length,
          reason: 'continuation must not duplicate');
    });

    test('unlogged-in local-only merge obeys the same 8-request budget',
        () async {
      final _Harness h = _Harness(
        tagCount: 60,
        loggedIn: false,
        watched: (_Harness h, String? nextGid) async =>
            GalleryPageInfo(galleries: const <Gallery>[], nextGid: null),
        local: (_Harness h, SearchConfig config, String? nextGid) async =>
            GalleryPageInfo(
          galleries: <Gallery>[
            _gallery(2000 + h.localFetches, h.localFetches,
                tag: _firstArtistTag(config.keyword!))
          ],
          nextGid: 'l2',
        ),
      );

      final GalleryPageInfo info = await h.logic.getGalleryPage();
      expect(h.watchedFetches, 0,
          reason: 'unlogged-in never touches watched route');
      expect(h.localFetches, 8, reason: 'same budget cap as logged-in');
      expect(info.galleries, isEmpty);
      expect(info.nextGid, WatchedPageState.mergeSentinel);
    });
  });

  group('N-06 entry mutual exclusion (stale results never commit)', () {
    _Harness blockingHarness(Completer<GalleryPageInfo> gate) {
      return _Harness(
        tagCount: 1,
        loggedIn: true,
        watched: (_Harness h, String? nextGid) => gate.future,
        local: (_Harness h, SearchConfig config, String? nextGid) async =>
            GalleryPageInfo(
          galleries: <Gallery>[
            _gallery(50, 10, tag: _firstArtistTag(config.keyword!))
          ],
          nextGid: null,
        ),
      );
    }

    Future<void> settle() async {
      for (int i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test(
        'refresh during loadMore is rejected; in-flight page commits exactly once',
        () async {
      final Completer<GalleryPageInfo> gate = Completer<GalleryPageInfo>();
      final _Harness h = blockingHarness(gate);

      final Future<void> loading = h.logic.loadMore();
      await settle();
      expect(h.watchedFetches, 1);

      await h.logic.handleRefresh();
      expect(h.watchedFetches, 1,
          reason: 'refresh must not start a second fetch');

      gate.complete(
          GalleryPageInfo(galleries: <Gallery>[_gallery(1, 0)], nextGid: null));
      await loading;
      final List<int> gids =
          h.logic.state.galleries.map((Gallery g) => g.gid).toList();
      expect(gids, <int>[1, 50]);
      expect(gids.toSet().length, gids.length);
    });

    test(
        'loadMore during refresh is rejected; refresh result is the only commit',
        () async {
      final Completer<GalleryPageInfo> gate = Completer<GalleryPageInfo>();
      final _Harness h = blockingHarness(gate);

      final Future<void> refreshing = h.logic.handleRefresh();
      await settle();
      expect(h.watchedFetches, 1);

      await h.logic.loadMore();
      expect(h.watchedFetches, 1,
          reason: 'loadMore must not start during refresh');

      gate.complete(
          GalleryPageInfo(galleries: <Gallery>[_gallery(2, 0)], nextGid: null));
      await refreshing;
      expect(h.logic.state.galleries.map((Gallery g) => g.gid).toList(),
          <int>[2, 50]);
    });

    test(
        'filter (clear-and-refresh) during loadMore is rejected and does not clear the list',
        () async {
      final Completer<GalleryPageInfo> gate = Completer<GalleryPageInfo>();
      final _Harness h = blockingHarness(gate);
      h.logic.state.galleries.add(_gallery(999, 999));

      final Future<void> loading = h.logic.loadMore();
      await settle();
      await h.logic.handleClearAndRefresh();
      expect(h.watchedFetches, 1,
          reason: 'filter refresh must not start during loadMore');
      expect(h.logic.state.galleries.map((Gallery g) => g.gid), contains(999),
          reason: 'rejected filter must not clear current data');

      gate.complete(
          GalleryPageInfo(galleries: <Gallery>[_gallery(3, 0)], nextGid: null));
      await loading;
      final List<int> gids =
          h.logic.state.galleries.map((Gallery g) => g.gid).toList();
      expect(gids.toSet().length, gids.length,
          reason: 'no duplicates after rejected filter');
    });

    test('jump during loadMore is rejected; order preserved after commit',
        () async {
      final Completer<GalleryPageInfo> gate = Completer<GalleryPageInfo>();
      final _Harness h = blockingHarness(gate);

      final Future<void> loading = h.logic.loadMore();
      await settle();
      expect(h.watchedFetches, 1);

      await h.logic.jumpPage(DateTime.utc(2026, 1, 1));
      expect(h.watchedFetches, 1,
          reason: 'jump must not start during loadMore');

      gate.complete(
          GalleryPageInfo(galleries: <Gallery>[_gallery(4, 0)], nextGid: null));
      await loading;
      expect(h.logic.state.galleries.map((Gallery g) => g.gid).toList(),
          <int>[4, 50]);
    });
  });
}
