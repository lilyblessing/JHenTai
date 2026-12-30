import 'package:collection/collection.dart';
import 'package:dio/dio.dart';

import 'package:jhentai/src/consts/eh_consts.dart';
import 'package:jhentai/src/database/dao/local_favorite_tag_store.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/eh_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/ex_permission_probe.dart';
import 'package:jhentai/src/utils/local_favorite_detection.dart';
import 'package:jhentai/src/utils/local_favorite_tag_key.dart';

/// Cookie shape needed by the EX permission probe; keeps service testable
/// without reading global [ehRequest] state.
typedef LocalFavoriteCookie = ({String name, String value});

/// Result returned by the injected EX account-page probe transport.
class ExAccountProbeResult {
  final int statusCode;
  final String? body;

  const ExAccountProbeResult({required this.statusCode, this.body});
}

Future<ExAccountProbeResult> _defaultExAccountProbe() async {
  Response response = await ehRequest.get<Response>(
    url: EHConsts.EXUconfig,
    options: Options(followRedirects: false, validateStatus: (int? status) => status != null),
  );
  Object? data = response.data;
  return ExAccountProbeResult(statusCode: response.statusCode ?? 0, body: data is String ? data : null);
}

List<LocalFavoriteCookie> _defaultCookieReader() => ehRequest.cookies.map((c) => (name: c.name, value: c.value)).toList();

/// Local favorite (本地关注) service.
///
/// Responsibilities (see design doc §4.2 / §4.5):
/// - build pure-OR search keyword from local favorite tags
/// - builtin banned-word interception (first pass, 0 requests)
/// - batch banned-word detection against E-Hentai index (second pass, binary search)
/// - provide searchable tags (excluding blocked ones when no EX permission)
///
/// Production uses the global dependencies by default. All external effects
/// (clock, site/cookie environment, account-page probe, storage, banned-word
/// network test) can be injected so tests stay offline and deterministic.
class LocalFavoriteService {
  LocalFavoriteService({
    DateTime Function()? clock,
    String Function()? siteProvider,
    List<LocalFavoriteCookie> Function()? cookiesProvider,
    Future<ExAccountProbeResult> Function()? exAccountProbe,
    LocalFavoriteTagStore? store,
    Future<bool?> Function(List<String> tags)? bannedWordTester,
  }) : _clock = clock ?? DateTime.now,
       _siteProvider = siteProvider ?? (() => ehSetting.site.value),
       _cookiesProvider = cookiesProvider ?? _defaultCookieReader,
       _exAccountProbe = exAccountProbe ?? _defaultExAccountProbe,
       _store = store ?? DriftLocalFavoriteTagStore(),
       _bannedWordTester = bannedWordTester;

  final DateTime Function() _clock;
  final String Function() _siteProvider;
  final List<LocalFavoriteCookie> Function() _cookiesProvider;
  final Future<ExAccountProbeResult> Function() _exAccountProbe;
  final LocalFavoriteTagStore _store;
  final Future<bool?> Function(List<String> tags)? _bannedWordTester;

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

  /// §4.5.1 EX permission must be actively verified: a non-empty igneous can be
  /// stale. Cookie shape is only a cheap pre-check; the real decision comes from
  /// [resolveExPermission] probing the EX homepage.
  bool _hasExCookieShape() {
    if (_siteProvider() != 'EX') {
      return false;
    }
    try {
      final igneous = _cookiesProvider().firstWhereOrNull((c) => c.name == EHConsts.igneousCookieName);
      return igneous != null &&
          igneous.value.isNotEmpty &&
          igneous.value != 'mystery' &&
          igneous.value != 'deleted';
    } catch (e) {
      log.warning('LocalFavoriteService EX cookie pre-check failed', e);
      return false;
    }
  }

  ExPermissionStatus? _exPermissionCache;
  DateTime? _exPermissionCheckedAt;
  String? _exPermissionFingerprint;
  Future<ExPermissionStatus>? _exPermissionProbeInFlight;
  String? _exPermissionProbeFingerprint;

  String? _exCookieFingerprint() {
    try {
      return _cookiesProvider().map((c) => '${c.name}=${c.value}').join('; ');
    } catch (e) {
      return null;
    }
  }

  /// Active cached probe: EX cookies shape + raw https://exhentai.org/uconfig.php account page.
  ///
  /// granted/denied cached longer; unknown is cached briefly so a transient
  /// Cloudflare/network failure is retried soon. Any cookie value change or site
  /// switch invalidates immediately via fingerprint.
  Future<ExPermissionStatus> resolveExPermission({bool force = false}) async {
    if (!_hasExCookieShape()) {
      _exPermissionCache = ExPermissionStatus.denied;
      _exPermissionCheckedAt = _clock();
      _exPermissionFingerprint = null;
      return ExPermissionStatus.denied;
    }
    String? fingerprint = _exCookieFingerprint();
    if (fingerprint == null) {
      return ExPermissionStatus.unknown;
    }
    DateTime now = _clock();
    if (!force &&
        _exPermissionCache != null &&
        _exPermissionFingerprint == fingerprint &&
        _exPermissionCheckedAt != null) {
      Duration ttl = switch (_exPermissionCache!) {
        ExPermissionStatus.granted => const Duration(minutes: 10),
        ExPermissionStatus.denied => const Duration(minutes: 5),
        ExPermissionStatus.unknown => const Duration(seconds: 30),
      };
      if (now.difference(_exPermissionCheckedAt!) < ttl) {
        return _exPermissionCache!;
      }
    }
    if (_exPermissionProbeInFlight != null && _exPermissionProbeFingerprint == fingerprint) {
      return _exPermissionProbeInFlight!;
    }
    final Future<ExPermissionStatus> probe = _probeExAccountPage();
    _exPermissionProbeInFlight = probe;
    _exPermissionProbeFingerprint = fingerprint;
    try {
      ExPermissionStatus status = await probe;
      if (_exCookieFingerprint() == fingerprint && _siteProvider() == 'EX') {
        _exPermissionCache = status;
        _exPermissionCheckedAt = _clock();
        _exPermissionFingerprint = fingerprint;
      }
      return status;
    } finally {
      if (_exPermissionProbeInFlight == probe) {
        _exPermissionProbeInFlight = null;
        _exPermissionProbeFingerprint = null;
      }
    }
  }

  Future<ExPermissionStatus> _probeExAccountPage() async {
    try {
      final ExAccountProbeResult response = await _exAccountProbe();
      return classifyExAccountResponse(statusCode: response.statusCode, body: response.body);
    } on EHSiteException catch (e) {
      /// EX with an invalid/expired igneous normally returns HTTP 200 + empty body,
      /// which EHRequest surfaces as blankBody (sad panda). Other site errors are
      /// transient/unknown, never proof that the account is unauthorized.
      if (e.type == EHSiteExceptionType.blankBody) {
        return ExPermissionStatus.denied;
      }
      log.warning('EX permission probe unknown site error: ${e.type}', e);
      return ExPermissionStatus.unknown;
    } catch (e) {
      log.warning('EX permission probe failed', e);
      return ExPermissionStatus.unknown;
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
      LocalFavoriteTagKey? key = LocalFavoriteTagKey.tryParse(tag);
      if (key != null) {
        parts.add(key.searchTerm);
      }
    }
    return parts.join(' ');
  }

  /// 把 tag 列表切成多批（每批至多 [batchSize] 个合法 'namespace:key' tag）。
  ///
  /// 本地关注一路用它把「一次大 OR」拆成「多次小 OR」，避免触发服务端 bail。
  /// 非法 tag（无冒号 / 冒号在开头 / 冒号在结尾）会被丢弃。无有效 tag 返回空列表。
  List<List<String>> chunkTags(
    List<String> tags, {
    int batchSize = defaultOrBatchSize,
  }) {
    List<String> valid = [];
    for (String tag in tags) {
      String? canonical = LocalFavoriteTagKey.tryParse(tag)?.canonical;
      if (canonical != null && !valid.contains(canonical)) {
        valid.add(canonical);
      }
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
  List<String> buildSearchKeywordBatches(
    List<String> tags, {
    int batchSize = defaultOrBatchSize,
  }) {
    return chunkTags(
      tags,
      batchSize: batchSize,
    ).map((chunk) => buildSearchKeyword(chunk)).toList();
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
    List<LocalFavoriteTagData> all = await _store.selectAll();
    if (await resolveExPermission() == ExPermissionStatus.granted) {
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

  final List<void Function()> _favoriteChangeListeners = [];

  /// Local UI color caches subscribe here so add/edit/remove can re-resolve already loaded tags.
  /// [priority] inserts at the front (used by color recomputation, which must run
  /// before UI rebuild listeners so rebuilt widgets observe the new colors).
  void addFavoriteChangeListener(void Function() listener, {bool priority = false}) {
    if (_favoriteChangeListeners.contains(listener)) {
      return;
    }
    if (priority) {
      _favoriteChangeListeners.insert(0, listener);
    } else {
      _favoriteChangeListeners.add(listener);
    }
  }

  void removeFavoriteChangeListener(void Function() listener) {
    _favoriteChangeListeners.remove(listener);
  }

  void _notifyFavoriteChanged() {
    for (void Function() listener in List.of(_favoriteChangeListeners)) {
      listener();
    }
  }

  /// Custom color of a stored 'namespace:key' tag, or null (use default).
  /// Synchronous — coloring runs on build paths and must not await the DB.
  int? colorOf(String tag) {
    String key = LocalFavoriteTagKey.tryParse(tag)?.canonical ?? tag.toLowerCase();
    return _favoriteTagColors[key];
  }

  /// Whether [tagData] is in the local favorite snapshot (case-insensitive
  /// 'namespace:key' comparison). Synchronous, never awaits the DB.
  bool isFavorite(TagData tagData) {
    LocalFavoriteTagKey? key = LocalFavoriteTagKey.fromParts(tagData.namespace, tagData.key);
    return key != null && _favoriteTagKeys.contains(key.canonical);
  }

  /// Reload the snapshot from DB. MUST be called: at app startup (see
  /// main.dart), and after every insert / delete of a favorite tag.
  Future<void> refreshFavoriteCache() async {
    try {
      List<LocalFavoriteTagData> all = await _store.selectAll();
      String cacheKey(LocalFavoriteTagData t) => LocalFavoriteTagKey.tryParse(t.tag)?.canonical ?? t.tag.toLowerCase();
      _favoriteTagKeys = all.map(cacheKey).toSet();
      _favoriteTagColors = {};
      for (LocalFavoriteTagData t in all) {
        String canonical = cacheKey(t);
        if (t.color == null) {
          continue;
        }
        /// 历史别名与规范行并存时，规范行优先；仅别名时保留先读到的值，结果稳定可预期。
        if (!_favoriteTagColors.containsKey(canonical) || t.tag == canonical) {
          _favoriteTagColors[canonical] = t.color!;
        }
      }
      _notifyFavoriteChanged();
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
    LocalFavoriteTagKey? key = LocalFavoriteTagKey.fromParts(tagData.namespace, tagData.key);
    if (key == null) {
      log.warning(
        'LocalFavoriteService addFavoriteTag: invalid namespace/key, tag:${tagData.namespace}:${tagData.key}',
      );
      return false;
    }

    String tag = key.canonical;
    try {
      /// 缓存按规范 key 建索引，历史缩写/大写别名也会命中；不再插入同义重复行。
      /// 同时查库，覆盖缓存尚未刷新或旧行无法规范化的边界。
      bool exists = _favoriteTagKeys.contains(tag) || await _store.existsTag(tag);
      if (!exists) {
        /// 缓存可能尚未刷新；再按规范 key 检查历史缩写/大写别名行，避免重复插入。
        List<LocalFavoriteTagData> all = await _store.selectAll();
        exists = all.any((row) => LocalFavoriteTagKey.tryParse(row.tag)?.canonical == tag);
      }
      if (exists) {
        return false;
      }
      await _store.insertIfAbsent(tag);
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
    LocalFavoriteTagKey? key = LocalFavoriteTagKey.tryParse(tag);
    try {
      if (key == null) {
        /// 非法历史行无法规范化，仍允许管理页按原始字符串删除，避免永久残留。
        int rows = await _store.deleteTag(tag);
        if (rows > 0) {
          await refreshFavoriteCache();
        }
        return rows > 0;
      }
      int removed = 0;
      /// 先按规范 key 删除；同时清掉历史导入留下的同义别名行，避免删掉一条后缓存仍命中。
      List<LocalFavoriteTagData> all = await _store.selectAll();
      for (LocalFavoriteTagData row in all) {
        if ((LocalFavoriteTagKey.tryParse(row.tag)?.canonical ?? row.tag.toLowerCase()) == key.canonical) {
          removed += await _store.deleteTag(row.tag);
        }
      }
      await refreshFavoriteCache();
      return removed > 0;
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
    /// Three-state test: true = clean (non-empty result), false = dirty
    /// (poisoned OR group, 0 rows), null = unknown (exception / warn page).
    Future<bool?> test(List<String> arr) async {
      if (_bannedWordTester != null) {
        return _bannedWordTester!(arr);
      }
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
        return info.galleries.isNotEmpty;
      } catch (e) {
        log.warning('LocalFavoriteService detect test failed, arr:$arr', e);
        return null;
      }
    }

    ExPermissionStatus exPermission = await resolveExPermission();
    return detectLocalFavoriteBannedTags(
      tags: tags,
      isBuiltinBanned: isBuiltinBanned,
      hasExPermission: exPermission == ExPermissionStatus.granted,
      test: test,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }
}

final LocalFavoriteService localFavoriteService = LocalFavoriteService();
