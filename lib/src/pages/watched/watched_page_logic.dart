import 'dart:convert';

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

import '../../enum/config_enum.dart';
import '../../service/local_config_service.dart';
import '../base/base_page_logic.dart';

class WatchedPageLogic extends BasePageLogic {
  @override
  bool get useSearchConfig => true;

  @override
  bool get autoLoadNeedLogin => true;

  @override
  final WatchedPageState state = WatchedPageState();

  @override
  Future<void> saveSearchConfig(SearchConfig searchConfig) async {
    await localConfigService.write(
      configKey: ConfigEnum.searchConfig,
      subConfigKey: searchConfigKey,
      value: jsonEncode(searchConfig.copyWith(keyword: '', tags: [])),
    );
  }

  /// v2 双路归并（设计书 §7.5.3）：
  ///
  /// 1. 服务端 watched 与 本地关注 各自用独立游标翻页（state.watchedNextGid /
  ///    state.localNextGid），互不互换；基类只拿到一个非 null 哨兵值
  ///    （[WatchedPageState.mergeSentinel]），并在两侧都到底时拿到 null。
  /// 2. 两边结果统一解析成 DateTime 后按发布时间倒序归并。
  /// 3. 某一侧「自己的 frontier（已交付的最旧时间）不早于另一侧」且缓冲区
  ///    为空时，才拉那一侧的下一页 —— 此时该侧下一页仍可能包含必须先于对方
  ///    剩余条目发出的数据。
  /// 4. 两侧都到底 → nextGid = null（基类据此置 noMore）。
  /// 5. 还有更多 → 返回哨兵值；基类只会把它原样传回 getGalleryPage（loadMore
  ///    的 nextGid 参数），这里忽略它、用自己的游标。
  ///
  /// 仅 refresh（nextGid == null）/ loadMore（哨兵值）走归并；loadBefore
  /// （prevGid != null）与 jumpPage（seek != null）保持纯服务端行为（报告⑥
  /// 说明影响与最小改动）。本地关注一路为空时退化为纯服务端行为，不加请求。
  @override
  Future<GalleryPageInfo> getGalleryPage({
    String? prevGid,
    String? nextGid,
    DateTime? seek,
  }) async {
    if (prevGid != null || seek != null) {
      return super.getGalleryPage(prevGid: prevGid, nextGid: nextGid, seek: seek);
    }

    bool firstPage = nextGid == null;
    if (firstPage) {
      state.resetMergeState();
    }

    /// 每次首屏重算 OR 串：切站 EX->EH、管理页增删 tag 后不使用过期 keyword
    /// （v1 §4.3.4 纪律）
    List<LocalFavoriteTagData> searchableTags = await localFavoriteService.getSearchableTags();
    String localKeyword = localFavoriteService.buildSearchKeyword(searchableTags.map((t) => t.tag).toList());

    /// 本地一路为空（没配 tag / 全被 blockedOnEhSite 隔离）→ 纯服务端行为，
    /// 不报错、不加请求
    if (localKeyword.isEmpty) {
      return super.getGalleryPage(nextGid: nextGid);
    }

    /// 服务端 watched 一路需要登录：未登录只显示本地关注结果
    if (!userSetting.hasLoggedIn()) {
      GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid);
      state.localNextGid = info.nextGid;
      state.localExhausted = info.nextGid == null;
      return info;
    }

    // ---- 双路归并 ----
    List<Gallery> merged = [];

    /// 透传服务端 watched 首页的元信息（totalCount / prevGid /
    /// favoriteSortOrder / searchWarn），保持基类既有行为
    GalleryPageInfo? watchedFirstPageInfo;

    while (merged.length < 25 && !(state.watchedExhausted && state.localExhausted)) {
      /// 拉取判定（§7.5.3 第 3 步）：某侧缓冲区为空、未到底，且其 frontier
      /// 不早于另一侧 frontier（或另一侧还没有数据）时，才拉那一侧的下一页
      if (state.watchedBuffer.isEmpty &&
          !state.watchedExhausted &&
          _mayPullSide(frontier: state.watchedFrontierTime, otherFrontier: state.localFrontierTime, otherExhausted: state.localExhausted)) {
        GalleryPageInfo info = await super.getGalleryPage(nextGid: state.watchedNextGid);
        watchedFirstPageInfo ??= info;
        state.watchedNextGid = info.nextGid;
        state.watchedExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.watchedBuffer.addAll(info.galleries);
          state.watchedFrontierTime = _parsePublishTime(info.galleries.last.publishTime);
        }
      }

      if (state.localBuffer.isEmpty &&
          !state.localExhausted &&
          _mayPullSide(frontier: state.localFrontierTime, otherFrontier: state.watchedFrontierTime, otherExhausted: state.watchedExhausted)) {
        GalleryPageInfo info = await _requestLocalGalleryPage(localKeyword: localKeyword, nextGid: state.localNextGid);
        state.localNextGid = info.nextGid;
        state.localExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.localBuffer.addAll(info.galleries);
          state.localFrontierTime = _parsePublishTime(info.galleries.last.publishTime);
        }
      }

      /// 两侧都没有可发出的数据 → 到底
      if (state.watchedBuffer.isEmpty && state.localBuffer.isEmpty) {
        break;
      }

      /// 归并发出：取两侧缓冲区头部（各自最新）中发布时间较新者，直到凑满
      /// 一屏或缓冲区为空
      while (merged.length < 25 && (state.watchedBuffer.isNotEmpty || state.localBuffer.isNotEmpty)) {
        Gallery gallery = _takeNewerHead();

        /// 同一画廊可能同时命中服务端 watched 与 本地关注，去重。
        ///
        /// ⚠️ 必须按 `gid` 比较：`GalleryUrl` 没有 `operator ==`（gallery_url.dart
        /// 只有字段 + copyWith），写 `g.galleryUrl == gallery.galleryUrl` 是引用比较、
        /// 恒为 false，去重会完全失效。
        if (merged.any((g) => g.galleryUrl.gid == gallery.galleryUrl.gid)) {
          continue;
        }
        merged.add(gallery);
      }
    }

    /// 两侧都到底且缓冲区已清空 → nextGid = null（基类据此置 noMore）；
    /// 否则返回非 null 哨兵值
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

  /// 拉取判定。frontier 为 null 表示该侧还没有任何数据 → 必拉（另一侧到底时也必拉）。
  bool _mayPullSide({DateTime? frontier, DateTime? otherFrontier, required bool otherExhausted}) {
    if (otherExhausted || frontier == null || otherFrontier == null) {
      return true;
    }
    return !frontier.isBefore(otherFrontier);
  }

  /// 取两侧缓冲区头部中发布时间较新者（并列时先服务端 watched），同时更新
  /// 该侧 frontier（发出条目的时间）
  Gallery _takeNewerHead() {
    List<Gallery> watchedBuffer = state.watchedBuffer;
    List<Gallery> localBuffer = state.localBuffer;

    bool takeWatched;
    if (localBuffer.isEmpty) {
      takeWatched = true;
    } else if (watchedBuffer.isEmpty) {
      takeWatched = false;
    } else {
      DateTime watchedTime = _parsePublishTime(watchedBuffer.first.publishTime);
      DateTime localTime = _parsePublishTime(localBuffer.first.publishTime);
      takeWatched = !watchedTime.isBefore(localTime);
    }

    Gallery gallery = takeWatched ? watchedBuffer.removeAt(0) : localBuffer.removeAt(0);
    DateTime time = _parsePublishTime(gallery.publishTime);
    if (takeWatched) {
      state.watchedFrontierTime = time;
    } else {
      state.localFrontierTime = time;
    }
    return gallery;
  }

  /// 本地关注一路请求：纯 OR keyword 下推（独立于服务端 watched 的
  /// searchConfig），走默认画廊路径；游标与 watched 完全独立
  Future<GalleryPageInfo> _requestLocalGalleryPage({required String localKeyword, String? nextGid}) {
    return ehRequest.requestGalleryPage(
      nextGid: nextGid,
      searchConfig: SearchConfig(keyword: localKeyword),
      parser: EHSpiderParser.galleryPage2GalleryPageInfo,
    );
  }

  /// `Gallery.publishTime` 是 String，格式 `yyyy-MM-dd HH:mm`（UTC）（设计书
  /// §7.5.1，与 date_util.dart 的 parseUtc 用法一致）。必须 try/catch 兜底：
  /// 解析失败的条目不要丢，用 epoch 时间排在末尾。
  DateTime _parsePublishTime(String s) {
    try {
      return DateTime.tryParse(s) ?? DateFormat('yyyy-MM-dd HH:mm', 'en_US').parseUtc(s);
    } catch (e) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }
}
