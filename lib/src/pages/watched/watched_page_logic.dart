import 'dart:convert';

import 'package:get/get.dart';
import 'package:intl/intl.dart';

import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/pages/watched/watched_page_state.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/toast_util.dart';

import '../../enum/config_enum.dart';
import '../../service/local_config_service.dart';
import '../base/base_page_logic.dart';

/// 每屏目标条目数（EH 列表页一页 25 条）。
const int _kPageSize = 25;

class WatchedPageLogic extends BasePageLogic {
  @override
  bool get useSearchConfig => true;

  @override
  bool get autoLoadNeedLogin => true;

  @override
  final WatchedPageState state = WatchedPageState();

  /// 上一次已提示过的 searchWarn（本地关注一路），避免每页重复 toast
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
  /// 三条路径：
  /// - **纯服务端**：`loadBefore` / `jumpPage`、本地关注为空、以及「带着真实游标
  ///   的非首屏续页」（jumpPage 之后、或模式切换之后）。真实游标继续喂给基类。
  /// - **仅本地**：未登录（服务端 watched 不可用），只用本地 OR 查询。
  /// - **双路归并**：首屏（`nextGid == null`）或上一轮返回的哨兵。
  ///
  /// ⚠️ 三个必须守住的点：
  /// 1. [WatchedPageState.mergeSentinel] **绝不能**进网络请求 —— 基类 jumpPage
  ///    (:301) 会把 `state.nextGid`（可能就是哨兵）原样传进来；
  /// 2. 「非首屏」不等于「归并续页」：带着真实游标进来说明当前列表是纯服务端
  ///    攒的，直接续服务端，**不要**重置去拉第 0 页（否则首页数据接到尾页后）；
  /// 3. 本地关注标签变化（增删 / 切站导致隔离集合变化）同样按模式切换处理。
  @override
  Future<GalleryPageInfo> getGalleryPage({
    String? prevGid,
    String? nextGid,
    DateTime? seek,
  }) async {
    /// 1) 剥掉泄漏的哨兵：真实游标才允许下发给服务端
    String? serverNextGid = nextGid == WatchedPageState.mergeSentinel ? null : nextGid;

    /// 2) loadBefore / jumpPage：纯服务端。跳页后归并状态已与列表无关，标记失效
    if (prevGid != null || seek != null) {
      if (seek != null && state.lastLocalKeyword?.isNotEmpty == true) {
        state.mergeIncomplete = true;
      }
      return super.getGalleryPage(prevGid: prevGid, nextGid: serverNextGid, seek: seek);
    }

    bool firstPage = nextGid == null;

    /// 每次现读：切站 EX->EH、管理页增删 tag 后不使用过期 keyword（v1 §4.3.4）
    List<LocalFavoriteTagData> searchableTags = await localFavoriteService.getSearchableTags();
    String localKeyword = localFavoriteService.buildSearchKeyword(searchableTags.map((t) => t.tag).toList());
    bool keywordChanged = localKeyword != state.lastLocalKeyword;

    /// 3) 本地关注为空 → 纯服务端（不报错、不加请求）
    if (localKeyword.isEmpty) {
      GalleryPageInfo info = await super.getGalleryPage(nextGid: serverNextGid);
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.lastLocalKeyword = '';
      state.mergeIncomplete = false;
      state.resetMergeState();
      return info;
    }

    /// 4) 未登录：服务端 watched 不可用，只显示本地关注
    if (!userSetting.hasLoggedIn()) {
      GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid, firstPage: firstPage);
      state.localNextGid = info.nextGid;
      state.localExhausted = info.nextGid == null;
      state.lastLocalKeyword = localKeyword;
      return info;
    }

    /// 5) 带着**真实**游标的非首屏续页（jumpPage 之后 / 模式切换之后）：
    ///    当前列表是纯服务端攒的，继续服务端，绝不重置去拉第 0 页。
    if (!firstPage && serverNextGid != null) {
      GalleryPageInfo info = await super.getGalleryPage(nextGid: serverNextGid);
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.lastLocalKeyword = localKeyword;
      state.mergeIncomplete = true;
      state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
      return info;
    }

    // ---- 6) 双路归并（首屏，或上一轮哨兵续页）----

    /// 需要重置的情形：首屏 / 关注标签变了 / 上次归并没走完。
    /// 后两种要拿当前已展示列表的 gid 做去重种子，否则会把第 0 页接到尾部。
    if (firstPage || keywordChanged || state.mergeIncomplete) {
      Set<int> alreadyShown = (!firstPage && state.mergeIncomplete)
          ? state.galleries.map((g) => g.galleryUrl.gid).toSet()
          : <int>{};
      state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
      state.emittedGids.addAll(alreadyShown);
      state.lastLocalKeyword = localKeyword;
      state.mergeIncomplete = false;
    }

    List<Gallery> merged = [];

    /// 透传服务端 watched 首页的元信息（totalCount / prevGid / sortOrder / searchWarn）
    GalleryPageInfo? watchedFirstPageInfo;

    while (merged.length < _kPageSize && !(state.watchedExhausted && state.localExhausted)) {
      if (state.watchedBuffer.isEmpty &&
          !state.watchedExhausted &&
          _mayPullSide(
            frontier: state.watchedFrontierTime,
            otherFrontier: _watchedPeerFrontier(),
            otherExhausted: state.localExhausted,
          )) {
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
            otherFrontier: _localPeerFrontier(),
            otherExhausted: state.watchedExhausted,
          )) {
        GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid, firstPage: firstPage);
        state.localNextGid = info.nextGid;
        state.localExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.localBuffer.addAll(info.galleries);
          state.localFrontierTime = _parsePublishTime(info.galleries.last.publishTime, fallback: state.localFrontierTime);
        }
      }

      /// 两侧都没有可发出的数据 → 到底
      if (state.watchedBuffer.isEmpty && state.localBuffer.isEmpty) {
        break;
      }

      while (merged.length < _kPageSize && (state.watchedBuffer.isNotEmpty || state.localBuffer.isNotEmpty)) {
        Gallery gallery = _takeNewerHead();

        /// 跨批次去重：基类的去重实际不生效（GalleryUrl 无 operator ==），只能靠这里。
        /// 必须按 gid 比较，不能比较 GalleryUrl 对象。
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

  /// 对侧「还要拉取的上界」：缓冲区非空时其对侧真正可比的是缓冲区头部时间，
  /// 而不是已经发出的 frontier（后者总是更旧，会让对侧过早停止拉取 → 乱序窗口）。
  DateTime? _watchedPeerFrontier() => _peerFrontier(peerBuffer: state.watchedBuffer, peerFrontier: state.watchedFrontierTime);

  DateTime? _localPeerFrontier() => _peerFrontier(peerBuffer: state.localBuffer, peerFrontier: state.localFrontierTime);

  DateTime? _peerFrontier({required List<Gallery> peerBuffer, required DateTime? peerFrontier}) {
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
  /// 首屏若出现致命/非致命 searchWarn 给一次提示（v1 `localFavoriteNoResultHint`）。
  Future<GalleryPageInfo> _requestLocalGalleryPage({
    required String localKeyword,
    String? nextGid,
    bool firstPage = false,
  }) async {
    GalleryPageInfo info = await ehRequest.requestGalleryPage(
      nextGid: nextGid,
      searchConfig: SearchConfig(keyword: localKeyword),
      parser: EHSpiderParser.galleryPage2GalleryPageInfo,
    );

    String? warn = info.searchWarn;
    if (warn != null && (firstPage || warn != _lastWarned)) {
      _lastWarned = warn;
      toast('localFavoriteNoResultHint'.tr);
    }

    return info;
  }

  /// `Gallery.publishTime` 是 String，列表页 DOM 为 `yyyy-MM-dd HH:mm`（UTC）。
  /// 统一按 UTC 解析（与 date_util.dart:5 的 parseUtc 一致）；解析失败沿用上一个
  /// frontier —— 若退化成 epoch，该侧 frontier 会永久落后，对侧到底前它再也不拉。
  DateTime _parsePublishTime(String s, {DateTime? fallback}) {
    try {
      return DateFormat('yyyy-MM-dd HH:mm', 'en_US').parseUtc(s);
    } catch (e) {
      DateTime? iso = DateTime.tryParse(s);
      if (iso != null) {
        return iso;
      }
      return fallback ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
  }
}