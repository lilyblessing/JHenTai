import 'dart:convert';

import 'package:get/get.dart';
import 'package:intl/intl.dart';

import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/pages/watched/watched_page_state.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/toast_util.dart';

import '../../enum/config_enum.dart';
import '../../service/local_config_service.dart';
import '../base/base_page_logic.dart';

/// 每屏目标条目数（EH 列表页一页 25 条）。
const int _kPageSize = 25;

/// 单次 getGalleryPage 内最多的拉页轮数。两路高度重叠时（同一画廊同时命中
/// 服务端 watched 与本地关注），内层会因去重命中而持续消费缓冲、`merged` 却不
/// 增长；没有上限会一次 loadMore 连发很多请求而界面零进展。
const int _kMaxPullsPerCall = 4;

class WatchedPageLogic extends BasePageLogic {
  @override
  bool get useSearchConfig => true;

  @override
  bool get autoLoadNeedLogin => true;

  @override
  final WatchedPageState state = WatchedPageState();

  /// 上一次已提示过的 searchWarn 文本，避免每页重复 toast
  String? _lastWarned;

  @override
  Future<void> saveSearchConfig(SearchConfig searchConfig) async {
    await localConfigService.write(
      configKey: ConfigEnum.searchConfig,
      subConfigKey: searchConfigKey,
      value: jsonEncode(searchConfig.copyWith(keyword: '', tags: [])),
    );
  }

  /// v2 双路归并（设计书 §7.5.3）。
  ///
  /// 入口有三种 `nextGid` 语义，**必须分开处理**：
  /// - `null`  ← 刷新 / 首屏；
  /// - 哨兵 [WatchedPageState.mergeSentinel] ← 上一轮归并续页；
  /// - 真实游标 ← jumpPage 之后、或「纯服务端」模式攒下的续页。
  ///
  /// 哨兵**绝不能**进网络请求（基类 jumpPage 会原样把它传进来）；剥掉哨兵时也不
  /// 能退化成 null（那等于从第 0 页重拉，而基类 loadMore 是追加语义 → 首页数据
  /// 会接到列表尾部），必须回落到自己跟踪的 `state.watchedNextGid`。
  @override
  Future<GalleryPageInfo> getGalleryPage({
    String? prevGid,
    String? nextGid,
    DateTime? seek,
  }) async {
    bool fromSentinel = nextGid == WatchedPageState.mergeSentinel;
    String? realNextGid = fromSentinel ? null : nextGid;

    /// 服务端请求可用的真实游标：哨兵 → 回落到自己跟踪的 watched 游标
    String? watchedCursor = realNextGid ?? state.watchedNextGid;

    /// ① loadBefore / jumpPage：纯服务端。跳页后归并状态与列表已无关，标记失效
    if (prevGid != null || seek != null) {
      if (seek != null) {
        state.mergeIncomplete = true;
      }
      return super.getGalleryPage(prevGid: prevGid, nextGid: watchedCursor, seek: seek);
    }

    bool firstPage = nextGid == null;

    /// 每次现读：切站 EX->EH、管理页增删 tag 后不使用过期 keyword（v1 §4.3.4）
    List<LocalFavoriteTagData> searchableTags = await localFavoriteService.getSearchableTags();
    String localKeyword = localFavoriteService.buildSearchKeyword(searchableTags.map((t) => t.tag).toList());
    bool keywordChanged = localKeyword != state.lastLocalKeyword;

    /// ② 本地关注为空 → 纯服务端。**续页必须用真实游标**，不能回第 0 页。
    if (localKeyword.isEmpty) {
      if (firstPage) {
        state.resetMergeState();
      }
      GalleryPageInfo info = await super.getGalleryPage(nextGid: watchedCursor);
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.lastLocalKeyword = '';
      state.mergeIncomplete = false;
      if (!firstPage) {
        state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
      }
      return info;
    }

    /// ③ 未登录：服务端 watched 不可用，只显示本地关注（真实游标直接透传）。
    /// 必须排在 ④ 之前 —— 否则未登录时基类把本地游标传回来会命中 ④，
    /// 把本地游标发给 watched 接口。
    if (!userSetting.hasLoggedIn()) {
      GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid);
      state.localNextGid = info.nextGid;
      state.localExhausted = info.nextGid == null;
      state.lastLocalKeyword = localKeyword;
      return info;
    }

    /// ④ 带**真实**游标的非首屏续页（jumpPage 之后 / 模式切换之后）：当前列表是
    /// 纯服务端攒的，继续服务端；但对外**返回哨兵**，让下一次 loadMore 转回归并
    /// （否则新加的本地关注标签要等手动下拉刷新才会出现）。真实游标留在
    /// `state.watchedNextGid`，下一轮由 ①/② 的回落逻辑取用。
    if (!firstPage && realNextGid != null) {
      GalleryPageInfo info = await super.getGalleryPage(nextGid: realNextGid);
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.lastLocalKeyword = localKeyword;
      state.mergeIncomplete = true;
      state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
      return GalleryPageInfo(
        galleries: info.galleries,
        prevGid: info.prevGid,
        nextGid: info.nextGid == null ? null : WatchedPageState.mergeSentinel,
        favoriteSortOrder: info.favoriteSortOrder,
        totalCount: info.totalCount,
        searchWarn: info.searchWarn,
      );
    }

    // ---- ⑤ 双路归并（首屏，或哨兵续页）----

    /// 需要重置的情形：首屏 / 关注标签变了 / 上次归没走完（跳页、纯服务端续页后）。
    /// 非首屏的情形必须拿**当前已展示列表**的 gid 做去重种子，否则第 0 页会再
    /// 追加一遍。条件只看 `!firstPage` —— 早先写成 `!firstPage && mergeIncomplete`
    /// 漏掉了 `keywordChanged`，标签一变就会重复。
    if (firstPage || keywordChanged || state.mergeIncomplete) {
      Set<int> alreadyShown = firstPage
          ? <int>{}
          : state.galleries.map((g) => g.galleryUrl.gid).toSet();
      state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
      state.emittedGids.addAll(alreadyShown);
      state.lastLocalKeyword = localKeyword;
      state.mergeIncomplete = false;
    }

    List<Gallery> merged = [];

    /// 透传服务端 watched 首页的元信息（totalCount / prevGid / sortOrder / searchWarn）
    GalleryPageInfo? watchedFirstPageInfo;
    int pulls = 0;

    while (merged.length < _kPageSize &&
        pulls < _kMaxPullsPerCall &&
        !(state.watchedExhausted && state.localExhausted)) {
      if (state.watchedBuffer.isEmpty &&
          !state.watchedExhausted &&
          _mayPullSide(
            frontier: state.watchedFrontierTime,
            otherFrontier: _sideBound(state.localBuffer, state.localFrontierTime),
            otherExhausted: state.localExhausted,
          )) {
        pulls++;
        GalleryPageInfo info = await super.getGalleryPage(nextGid: state.watchedNextGid);
        watchedFirstPageInfo ??= info;
        state.watchedNextGid = info.nextGid;
        state.watchedExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.watchedBuffer.addAll(info.galleries);
          state.watchedFrontierTime = _parsePublishTime(info.galleries.last.publishTime, fallback: state.watchedFrontierTime);
        }
      }

      if (state.localBuffer.isEmpty &&
          !state.localExhausted &&
          _mayPullSide(
            frontier: state.localFrontierTime,
            otherFrontier: _sideBound(state.watchedBuffer, state.watchedFrontierTime),
            otherExhausted: state.watchedExhausted,
          )) {
        pulls++;
        GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid);
        state.localNextGid = info.nextGid;
        state.localExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.localBuffer.addAll(info.galleries);
          state.localFrontierTime = _parsePublishTime(info.galleries.last.publishTime, fallback: state.localFrontierTime);
        }
      }

      /// 两侧都没有可发出的数据 → 到底（或本轮拉页数已用尽）
      if (state.watchedBuffer.isEmpty && state.localBuffer.isEmpty) {
        break;
      }

      while (merged.length < _kPageSize && (state.watchedBuffer.isNotEmpty || state.localBuffer.isNotEmpty)) {
        Gallery gallery = _takeNewerHead();

        /// 跨批次去重：基类 `_cleanDuplicateGallery` 实际是引用比较（`GalleryUrl`
        /// 无 `operator ==`），从不生效，只能靠这里。必须按 gid 比较。
        if (state.emittedGids.contains(gallery.galleryUrl.gid)) {
          continue;
        }
        state.emittedGids.add(gallery.galleryUrl.gid);
        merged.add(gallery);
      }
    }

    bool allExhausted = state.watchedExhausted &&
        state.localExhausted &&
        state.watchedBuffer.isEmpty &&
        state.localBuffer.isEmpty;

    return GalleryPageInfo(
      galleries: merged,
      prevGid: firstPage ? watchedFirstPageInfo?.prevGid : null,
      nextGid: allExhausted ? null : WatchedPageState.mergeSentinel,
      favoriteSortOrder: watchedFirstPageInfo?.favoriteSortOrder,
      totalCount: watchedFirstPageInfo?.totalCount,
      searchWarn: watchedFirstPageInfo?.searchWarn,
    );
  }

  /// 某一侧「还要拉取的上界」：对侧缓冲区非空时，对侧真正可比的是其缓冲区头部
  /// 时间（已发出的 frontier 总是更旧，会让本侧过早停止拉取 → 乱序窗口）。
  DateTime? _sideBound(List<Gallery> peerBuffer, DateTime? peerFrontier) {
    if (peerBuffer.isNotEmpty) {
      return _parsePublishTime(peerBuffer.first.publishTime, fallback: peerFrontier);
    }
    return peerFrontier;
  }

  /// 拉取判定。frontier 为 null 表示该侧还没有任何数据 → 必拉（另一侧到底时也必拉）。
  bool _mayPullSide({DateTime? frontier, DateTime? otherFrontier, required bool otherExhausted}) {
    if (otherExhausted || frontier == null || otherFrontier == null) {
      return true;
    }
    return !frontier.isBefore(otherFrontier);
  }

  /// 取两侧缓冲区头部中发布时间较新者（并列时先服务端 watched）
  Gallery _takeNewerHead() {
    List<Gallery> watchedBuffer = state.watchedBuffer;
    List<Gallery> localBuffer = state.localBuffer;

    bool takeWatched;
    if (localBuffer.isEmpty) {
      takeWatched = true;
    } else if (watchedBuffer.isEmpty) {
      takeWatched = false;
    } else {
      DateTime watchedTime = _parsePublishTime(watchedBuffer.first.publishTime, fallback: state.watchedFrontierTime);
      DateTime localTime = _parsePublishTime(localBuffer.first.publishTime, fallback: state.localFrontierTime);
      takeWatched = !watchedTime.isBefore(localTime);
    }

    return takeWatched ? watchedBuffer.removeAt(0) : localBuffer.removeAt(0);
  }

  /// 本地关注一路请求：纯 OR keyword 下推，游标与 watched 完全独立。
  ///
  /// 🔴 本地一路的任何失败都**不能**拖垮整页：一个表站封禁词会让整条 OR 查询
  /// 命中警告页，解析器随即抛 `EHSiteException(searchFailed)`；若不拦，服务端
  /// watched 的结果会跟着一起丢掉，关注页整页报错。这里降级为「本轮本地无数据」，
  /// 并只提示一次。
  Future<GalleryPageInfo> _requestLocalGalleryPage({required String localKeyword, String? nextGid}) async {
    GalleryPageInfo info;
    try {
      /// 本地一路必须沿用用户在关注页设的**筛选条件**（分类 / 语言 / 评分 /
      /// 页数等都在 `state.searchConfig` 上），只把检索串换成关注标签的 OR 组：
      /// - `keyword` = OR 串；
      /// - `tags` 清空，否则 `computeTagKeywords` 会再拼一层 AND；
      /// - `searchType` 必须改回 gallery —— 关注页的 config 是 SearchType.watched，
      ///   `toPath()` 会返回 `/watched`，本地 OR 查询打错端点。
      SearchConfig localSearchConfig = state.searchConfig.copyWith(
        searchType: SearchType.gallery,
        keyword: localKeyword,
        tags: [],
      );

      info = await ehRequest.requestGalleryPage(
        nextGid: nextGid,
        searchConfig: localSearchConfig,
        parser: EHSpiderParser.galleryPage2GalleryPageInfo,
      );
    } on EHSiteException catch (e) {
      return _degradeLocalRoute(e.message);
    } catch (e) {
      return _degradeLocalRoute(e.toString());
    }

    String? warn = info.searchWarn;
    if (warn != null && warn != _lastWarned) {
      _lastWarned = warn;
      toast('localFavoriteNoResultHint'.tr);
    }

    return info;
  }

  /// 本地一路失败时的降级：本轮无数据 + 标记该路到底，整页继续显示服务端结果。
  GalleryPageInfo _degradeLocalRoute(String reason) {
    log.warning('local favorite route degraded to empty: $reason');
    if (_lastWarned != reason) {
      _lastWarned = reason;
      toast('localFavoriteNoResultHint'.tr);
    }
    return GalleryPageInfo(galleries: [], nextGid: null);
  }

  /// `Gallery.publishTime` 是 String，列表页 DOM 为 `yyyy-MM-dd HH:mm`（UTC）。
  /// 主路径按 UTC 解析（与 date_util.dart:5 一致）；退化路径统一转 UTC，避免
  /// 本地时区偏移污染比较；都失败则沿用上一个 frontier（退化成 epoch 会让该侧
  /// 在对方到底之前再也不拉）。
  DateTime _parsePublishTime(String s, {DateTime? fallback}) {
    try {
      return DateFormat('yyyy-MM-dd HH:mm', 'en_US').parseUtc(s);
    } catch (e) {
      DateTime? iso = DateTime.tryParse(s);
      if (iso != null) {
        return iso.toUtc();
      }
      return fallback ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
  }
}