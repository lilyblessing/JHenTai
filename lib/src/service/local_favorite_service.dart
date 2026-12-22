import 'package:collection/collection.dart';

import 'package:jhentai/src/consts/eh_consts.dart';
import 'package:jhentai/src/database/dao/local_favorite_tag_dao.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/eh_namespace.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/eh_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';

/// Local favorite (本地关注) service.
///
/// Responsibilities (see design doc §4.2 / §4.5):
/// - build pure-OR search keyword from local favorite tags
/// - builtin banned-word interception (first pass, 0 requests)
/// - batch banned-word detection against E-Hentai index (second pass, binary search)
/// - provide searchable tags (excluding blocked ones when no EX permission)
///
/// Not a JHLifeCircleBean: no init needed, all dependencies are global beans.
class LocalFavoriteService {
  /// Builtin banned words confirmed by real-world testing (§4.5.2).
  /// These are exactly 29 words, manually maintained by the site.
  /// NEVER extend this list by semantic/word-root guessing.
  static const List<String> builtinBannedWords = [
    // group 1
    'loli',
    'lolis',
    'lolicon',
    'lolicons',
    'lolita',
    'lolitas',
    'lolipop',
    'lolibaba',
    'loliguro',
    'lolikon',
    'lolitta',
    // group 2
    'shota',
    'shotas',
    'shotacon',
    'shotacons',
    'shoutacon',
    'shotaru',
    'shotakko',
    // group 3
    'rori',
    'toddler',
    'child',
    'baby',
    // group 4
    'rape',
    'raper',
    // group 5
    'incest',
    'bestiality',
    'guro',
    // group 6
    'rape-fantasy',
    'loli-focus',
  ];

  static final Set<String> _builtinBannedWordSet = builtinBannedWords
      .map((w) => w.toLowerCase())
      .toSet();

  /// §4.5.1 Whether current account has valid EX (exhentai) permission.
  ///
  /// If site is not 'EX', return false directly.
  /// Cookie manager access MUST be wrapped in try/catch: [ehRequest]'s
  /// `_cookieManager` is `late final`, and [JHLifeCircleBeanErrorCatch.initBean]
  /// swallows init exceptions — if cookie init failed, accessing it throws
  /// LateInitializationError (not null).
  bool get hasExPermission {
    if (ehSetting.site.value != 'EX') {
      return false;
    }
    try {
      final igneous = ehRequest.cookies.firstWhereOrNull(
        (c) => c.name == EHConsts.igneousCookieName,
      );
      return igneous != null &&
          igneous.value.isNotEmpty &&
          igneous.value != 'mystery' &&
          igneous.value != 'deleted';
    } catch (e) {
      // LateInitializationError etc. — silently treat as no permission,
      // so banned words simply participate in search and server returns empty naturally.
      log.warning('LocalFavoriteService hasExPermission check failed', e);
      return false;
    }
  }

  /// 每次纯 OR 请求最多携带的 tag 数。
  ///
  /// 实测（2026-12-22 服务端探针）：EH 的 OR 检索在单次查询 tag 组合过重时会
  /// bail，返回整站列表（约 20 万条、按发布时间最新的图，且 language / f_cats
  /// 等约束被一并丢弃）。21 个 artist/group tag 一次性 OR → 209,332 条（垃圾）；
  /// 按 6 个一组切成 4 组则分别 1003 / 626 / 1041 / 1344 条，正常返回。故本地
  /// 关注一路必须分批请求。
  static const int defaultOrBatchSize = 6;

  /// §4.2 Build pure-OR search keyword.
  ///
  /// Input tags are stored as 'namespace:key'. Output is like
  /// `~artist:"xxx$" ~male:"yaoi$"` joined by spaces.
  ///
  /// - Pure OR only: every term prefixed with `~`, no `-` exclusion, no random terms.
  /// - Tags without ':' or with empty namespace are skipped (prevents RangeError).
  /// - Empty list returns empty string (page must short-circuit, no request).
  /// - `$` suffix means exact-match in EH search syntax.
  String buildSearchKeyword(List<String> tags) {
    List<String> parts = [];
    for (String tag in tags) {
      int i = tag.indexOf(':');
      if (i == -1 || i == 0) {
        continue;
      }
      String namespace = tag.substring(0, i);
      String key = tag.substring(i + 1);
      /// 规范化成 desc，与库内存储、isFavorite 保持一致
      namespace = EHNamespace.findNameSpaceFromDescOrAbbr(namespace)?.desc ?? namespace;
      parts.add('~$namespace:"$key\$"');
    }
    return parts.join(' ');
  }

  /// 把 tag 列表切成多批（每批至多 [batchSize] 个合法 'namespace:key' tag）。
  ///
  /// 本地关注一路用它把「一次大 OR」拆成「多次小 OR」，避免触发服务端 bail。
  /// 非法 tag（无冒号 / 冒号在开头 / 冒号在结尾）会被丢弃。无有效 tag 返回空列表。
  List<List<String>> chunkTags(List<String> tags, {int batchSize = defaultOrBatchSize}) {
    List<String> valid = [];
    for (String tag in tags) {
      int i = tag.indexOf(':');
      if (i <= 0 || i == tag.length - 1) {
        continue;
      }
      valid.add(tag);
    }
    if (valid.isEmpty) {
      return [];
    }
    int size = batchSize < 1 ? 1 : batchSize;
    List<List<String>> chunks = [];
    for (int i = 0; i < valid.length; i += size) {
      int end = i + size > valid.length ? valid.length : i + size;
      chunks.add(valid.sublist(i, end));
    }
    return chunks;
  }

  /// [chunkTags] 的便捷封装：每批生成一个纯 OR 检索串。
  List<String> buildSearchKeywordBatches(List<String> tags, {int batchSize = defaultOrBatchSize}) {
    return chunkTags(tags, batchSize: batchSize).map((chunk) => buildSearchKeyword(chunk)).toList();
  }

  /// §4.5.2b Whether the tag's key (exact, case-insensitive) is in the builtin
  /// banned word list.
  ///
  /// Tags are stored as 'namespace:key'; only the key part is compared.
  /// e.g. `artist:baby` hits, `parody:loli` hits, `female:lolicon` hits.
  /// Better to over-report than miss: result is isolation, not deletion.
  bool isBuiltinBanned(String tag) {
    String key = tag;
    int i = tag.indexOf(':');
    if (i != -1) {
      key = tag.substring(i + 1);
    }
    return _builtinBannedWordSet.contains(key.toLowerCase());
  }

  /// All local favorite tag entries; entries with `blockedOnEhSite == true`
  /// are excluded when there is no EX permission (§4.5.4).
  Future<List<LocalFavoriteTagData>> getSearchableTags() async {
    List<LocalFavoriteTagData> all = await LocalFavoriteTagDao.selectAll();
    if (hasExPermission) {
      return all;
    }
    return all.where((t) => !t.blockedOnEhSite).toList();
  }

  /// v2: in-memory snapshot of all local favorite tags for synchronous lookups.
  ///
  /// Coloring happens on synchronous paths (`postHandleNewGalleries`, detail
  /// page parsing) where awaiting the DB per tag is not viable — the snapshot
  /// is loaded once by [refreshFavoriteCache]. Elements are lowercase
  /// 'namespace:key' strings.
  Set<String> _favoriteTagKeys = {};

  Set<String> get favoriteTagKeys => _favoriteTagKeys;

  /// Per-tag custom colors, lowercase 'namespace:key' → ARGB int.
  /// Missing entry = use the default watched color.
  Map<String, int> _favoriteTagColors = {};

  /// Custom color of a stored 'namespace:key' tag, or null (use default).
  /// Synchronous — coloring runs on build paths and must not await the DB.
  int? colorOf(String tag) => _favoriteTagColors[tag.toLowerCase()];

  /// Whether [tagData] is in the local favorite snapshot (case-insensitive
  /// 'namespace:key' comparison). Synchronous, never awaits the DB.
  bool isFavorite(TagData tagData) {
    /// 同样规范化 namespace，缩写与全称都指向同一行。
    EHNamespace? namespace = EHNamespace.findNameSpaceFromDescOrAbbr(tagData.namespace);
    String ns = namespace?.desc ?? tagData.namespace;
    return _favoriteTagKeys.contains('$ns:${tagData.key}'.toLowerCase());
  }

  /// Reload the snapshot from DB. MUST be called: at app startup (see
  /// main.dart), and after every insert / delete of a favorite tag.
  Future<void> refreshFavoriteCache() async {
    try {
      List<LocalFavoriteTagData> all = await LocalFavoriteTagDao.selectAll();
      _favoriteTagKeys = all.map((t) => t.tag.toLowerCase()).toSet();
      _favoriteTagColors = {
        for (LocalFavoriteTagData t in all)
          if (t.color != null) t.tag.toLowerCase(): t.color!,
      };
    } catch (e) {
      log.error('LocalFavoriteService refreshFavoriteCache failed', e);
    }
  }

  /// v2: insert a tag into local favorites ('namespace:key'), refresh the
  /// snapshot afterwards. Returns whether a new row was inserted (false when
  /// the tag already exists or input is invalid).
  Future<bool> addFavoriteTag(TagData tagData) async {
    /// 🔴 必须把 namespace 规范化成 `desc`：弹窗快捷关注拿到的可能是缩写
    /// （`f` / `cos`），管理页写的是全称（`female` / `cosplayer`）。两者字面
    /// 不同，唯一索引挡不住 → 会并存两行同义 tag，`isFavorite` 与染色随之失配。
    EHNamespace? namespace = EHNamespace.findNameSpaceFromDescOrAbbr(tagData.namespace);
    if (namespace == null || tagData.key.isEmpty) {
      log.warning('LocalFavoriteService addFavoriteTag: invalid namespace/key, tag:${tagData.namespace}:${tagData.key}');
      return false;
    }

    String tag = '${namespace.desc}:${tagData.key}';
    try {
      /// 不能用 `insertOrIgnore` 的返回值判「是否新增」：冲突被忽略时 drift 的
      /// 返回值语义依赖 `last_insert_rowid()`，可能非 0。改用插入前存在性判定。
      if (await LocalFavoriteTagDao.existsTag(tag)) {
        return false;
      }
      await LocalFavoriteTagDao.insertIfAbsent(tag);
      await refreshFavoriteCache();
      return true;
    } catch (e) {
      log.error('LocalFavoriteService addFavoriteTag failed, tag:$tag', e);
      return false;
    }
  }

  /// v2: remove a tag ('namespace:key') from local favorites, refresh the
  /// snapshot afterwards. Returns whether a row was deleted.
  Future<bool> removeFavoriteTag(String tag) async {
    try {
      int rows = await LocalFavoriteTagDao.deleteTag(tag);
      await refreshFavoriteCache();
      return rows > 0;
    } catch (e) {
      log.error('LocalFavoriteService removeFavoriteTag failed, tag:$tag', e);
      return false;
    }
  }

  /// §4.5.3 Batch banned-word detection.
  ///
  /// Returns the list of detected banned tags (confirmed only). Detected tags
  /// are REPORTED ONLY — writing `blockedOnEhSite` is the UI layer's duty
  /// (§4.5.4: isolation, not deletion; save-first-detect-later order).
  ///
  /// Two passes:
  /// 1. builtin word list: 0 requests, first interception.
  /// 2. network detection against EH index (fixed table-site host), skipped
  ///    entirely if [hasExPermission].
  ///
  /// Discriminator discipline (§4.5.3 / §7.3): every test sends exactly what
  /// the real search would send — `buildSearchKeyword(arr) + ' ~yaoi'` — never
  /// a bare `~word` single query (a bare query cannot distinguish "banned"
  /// from "nonexistent tag").
  ///
  /// Three-state test (§4.5.3b): any network exception / abnormal page →
  /// `null` (unknown) → abort the whole detection immediately and return the
  /// confirmed list (fail-open: nothing is written, unverified stays unblocked).
  ///
  /// [onProgress]: called after each test completes; [total] is an upper bound
  /// of ~2N requests. [isCancelled]: cooperative cancellation, checked at the
  /// start of each round. Detection is strictly serial, never concurrent.
  Future<List<String>> detectBannedTags(
    List<String> tags, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    // Pass 1: builtin word list, 0 requests.
    Set<String> banned = {};
    List<String> remaining = [];
    for (String tag in tags) {
      if (isBuiltinBanned(tag)) {
        banned.add(tag);
      } else if (!remaining.contains(tag)) {
        remaining.add(tag);
      }
    }
    if (remaining.isEmpty) {
      return banned.toList();
    }

    // Whole detection is skipped when EX permission exists (§4.5.1).
    if (hasExPermission) {
      return banned.toList();
    }

    int done = 0;
    int total = tags.length * 2;

    void bumpProgress() {
      done++;
      onProgress?.call(done, total);
    }

    bool cancelled() => isCancelled?.call() ?? false;

    /// Three-state test: true = clean (non-empty result), false = dirty
    /// (poisoned OR group, 0 rows), null = unknown (exception / warn page).
    Future<bool?> test(List<String> arr) async {
      try {
        GalleryPageInfo info = await ehRequest.requestGalleryPage(
          // MUST pin the table-site host (§4.5.3c): if the user manually
          // switched site to 'EX' with an invalid igneous, a request to
          // exhentai would misreport the whole batch as dirty.
          url: EHConsts.EHIndex,
          searchConfig: SearchConfig(
            keyword: buildSearchKeyword(arr) + ' ~yaoi',
          ),
          parser: EHSpiderParser.galleryPage2GalleryPageInfo,
        );
        // Warn page = unknown (§4.5.3d): fatal searchwarn / captcha / sadpanda
        // pages return HTTP 200 with 0 parsed rows — must NOT be read as "dirty".
        if (info.searchWarn != null) {
          return null;
        }
        bool clean = info.galleries.isNotEmpty;
        bumpProgress();
        return clean;
      } catch (e) {
        log.warning('LocalFavoriteService detect test failed, arr:$arr', e);
        return null;
      }
    }

    // Sentinel: unwinds the whole recursion, keeping only confirmed results.
    // All branches of the algorithm abort via this.
    try {
      // Pass 2: network detection, strictly serial.
      if (remaining.length <= 5) {
        // Too small for binary search to pay off — test one by one.
        for (String tag in remaining) {
          if (cancelled()) {
            return banned.toList();
          }
          bool? r = await test([tag]);
          if (r == null) {
            throw _DetectAborted();
          }
          if (!r) {
            banned.add(tag);
          }
        }
        return banned.toList();
      }

      // Whole batch first: 1 request for the most common case (all clean).
      bool? whole = await test(remaining);
      if (whole == null) {
        throw _DetectAborted();
      }
      if (whole) {
        // Whole batch clean, done.
        return banned.toList();
      }
      await _go(
        remaining,
        knownDirty: true,
        test: test,
        cancelled: cancelled,
        banned: banned,
      );
      return banned.toList();
    } on _DetectAborted {
      // fail-open: return confirmed results, write nothing.
      return banned.toList();
    }
  }

  /// Binary-search recursion (§4.5.3 pseudo code).
  ///
  /// [knownDirty]: caller already knows [arr] contains at least one banned tag.
  /// When the left half tests clean, the right half must be dirty (parent dirty
  /// + left clean) — saves one request via `go(R, !dl)`.
  Future<void> _go(
    List<String> arr, {
    required bool knownDirty,
    required Future<bool?> Function(List<String> arr) test,
    required bool Function() cancelled,
    required Set<String> banned,
  }) async {
    if (cancelled()) {
      throw _DetectAborted();
    }

    bool dirty;
    if (knownDirty) {
      dirty = true;
    } else {
      bool? r = await test(arr);
      if (r == null) {
        throw _DetectAborted();
      }
      dirty = r;
    }
    if (!dirty) {
      return;
    }

    // Small group: switch to per-tag tests (still via test, never bare queries).
    if (arr.length <= 4) {
      for (String tag in arr) {
        if (cancelled()) {
          throw _DetectAborted();
        }
        bool? r = await test([tag]);
        if (r == null) {
          throw _DetectAborted();
        }
        if (!r) {
          banned.add(tag);
        }
      }
      return;
    }

    int m = arr.length ~/ 2;
    List<String> left = arr.sublist(0, m);
    List<String> right = arr.sublist(m);

    bool? dl = await test(left);
    if (dl == null) {
      throw _DetectAborted();
    }
    await _go(
      left,
      knownDirty: dl,
      test: test,
      cancelled: cancelled,
      banned: banned,
    );
    await _go(
      right,
      knownDirty: !dl,
      test: test,
      cancelled: cancelled,
      banned: banned,
    );
  }
}

class _DetectAborted {
  const _DetectAborted();
}

final LocalFavoriteService localFavoriteService = LocalFavoriteService();
