import 'dart:convert';

import 'package:get/get.dart';
import 'package:intl/intl.dart';

import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/eh_namespace.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/pages/watched/watched_page_state.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/user_setting.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import '../../enum/config_enum.dart';
import '../../service/local_config_service.dart';
import '../base/base_page_logic.dart';

/// 每屏目标条目数（EH 列表页一页 25 条）。
const int _kPageSize = 25;

/// 单次 getGalleryPage 共享的总请求预算：watched 首屏、本地分批探测、箭头推进，
/// 登录与未登录路径都从同一额度扣除，避免一次 UI 操作突发几十个请求。
const int _kMaxRequestsPerCall = 8;

class WatchedPageLogic extends BasePageLogic {
  @override
  bool get useSearchConfig => true;

  @override
  bool get autoLoadNeedLogin => true;

  @override
  final WatchedPageState state = WatchedPageState();

  /// 上一次已提示过的 searchWarn 文本，避免每页重复 toast
  String? _lastWarned;

  bool _emptyContinuationScheduled = false;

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
  /// 本地关注一路**不再用「一个大 OR」**：EH 的 OR 检索在单次 tag 组合过重时会
  /// bail，返回整站列表（详见 LocalFavoriteService.defaultOrBatchSize 注释），
  /// 从而把大量无关条目混进关注列表且无视语言/评分/页数筛选。因此改为把 tag
  /// 切成每批 <= 6 个，分批请求、逐批翻页。
  ///
  /// 入口三种 `nextGid` 语义必须分开处理：null（刷新/首屏）、哨兵（上一轮归并
  /// 续页）、真实游标（jumpPage 之后 / 纯服务端续页）。哨兵绝不能进网络请求。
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

    /// ① loadBefore / jumpPage：本次取数仍是纯服务端；但两者不能再悄悄绕过归并：
    /// - jump 后若本地有 tag：把当前跳页结果记入去重种子，返回哨兵，下一次
    ///   loadMore 自动从第 0 批重新归并（不会困在服务端末页 noMore）；
    /// - loadBefore 的旧页 gid 记入 emitted，后续归并扫到同画廊时不会再追加到底部。
    if (prevGid != null || seek != null) {
      GalleryPageInfo info = await super.getGalleryPage(
        prevGid: prevGid,
        nextGid: realNextGid,
        seek: seek,
      );
      if (seek != null) {
        state.resetMergeState();
        state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
        state.watchedNextGid = info.nextGid;
        state.watchedExhausted = info.nextGid == null;
        bool hasLocal = (await localFavoriteService.getSearchableTags()).isNotEmpty;
        state.mergeIncomplete = hasLocal;
        if (!hasLocal) {
          return info;
        }
        return GalleryPageInfo(
          galleries: info.galleries,
          prevGid: info.prevGid,
          nextGid: WatchedPageState.mergeSentinel,
          favoriteSortOrder: info.favoriteSortOrder,
          totalCount: info.totalCount,
          searchWarn: info.searchWarn,
        );
      }
      state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
      return info;
    }

    bool firstPage = nextGid == null;

    /// 每次现读：切站 EX->EH、管理页增删 tag 后不使用过期 keyword（v1 §4.3.4）
    List<LocalFavoriteTagData> searchableTags = await localFavoriteService
        .getSearchableTags();
    List<List<String>> chunks = localFavoriteService.chunkTags(
      searchableTags.map((t) => t.tag).toList(),
    );
    String signature = chunks.map((c) => c.join(',')).join('|');
    bool keywordChanged = signature != state.localChunkSignature;

    /// ② 本地关注为空 → 纯服务端。**续页必须用真实游标**，不能回第 0 页。
    if (chunks.isEmpty) {
      if (firstPage) {
        state.resetMergeState();
      }
      GalleryPageInfo info = await super.getGalleryPage(
        nextGid: firstPage ? null : watchedCursor,
      );
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.localChunkSignature = '';
      state.mergeIncomplete = false;
      if (!firstPage) {
        state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
      }
      return info;
    }

    /// ③ 未登录：服务端 watched 不可用，只显示本地关注（分批补齐一屏）。
    /// 必须排在 ④ 之前 —— 否则未登录时基类把本地游标传回来会命中 ④。
    if (!userSetting.hasLoggedIn()) {
      if (firstPage || keywordChanged || state.mergeIncomplete) {
        Set<int> alreadyShown = firstPage
            ? <int>{}
            : state.galleries.map((g) => g.galleryUrl.gid).toSet();
        state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
        state.emittedGids.addAll(alreadyShown);
        state.mergeIncomplete = false;
      }
      state.localChunkSignature = signature;
      state.localTagChunks = chunks;

      /// 未登录也走「成功返回前才提交 emitted」：中途请求抛错时基类不会提交
      /// 本次 out，若这里已写入 emittedGids，这些条目重试时会被永久跳过。
      state.mergeIncomplete = true;
      List<Gallery> out = [];
      Set<int> pageGids = {};
      int requestsUsed = 0;
      while (out.length < _kPageSize &&
          (state.localBuffer.isNotEmpty || !state.localExhausted)) {
        if (state.localBuffer.isEmpty) {
          if (requestsUsed >= _kMaxRequestsPerCall) {
            break;
          }
          requestsUsed += await _ensureLocalBuffer(
            maxRequests: _kMaxRequestsPerCall - requestsUsed,
          );
          if (state.localBuffer.isEmpty) {
            if (state.localExhausted || requestsUsed >= _kMaxRequestsPerCall) {
              break;
            }
            continue;
          }
        }
        while (state.localBuffer.isNotEmpty && out.length < _kPageSize) {
          Gallery gallery = state.localBuffer.removeAt(0);
          int gid = gallery.galleryUrl.gid;
          if (state.emittedGids.contains(gid) || pageGids.contains(gid)) {
            continue;
          }
          pageGids.add(gid);
          out.add(gallery);
        }
      }
      bool allDone = state.localExhausted && state.localBuffer.isEmpty;
      state.emittedGids.addAll(pageGids);
      state.mergeIncomplete = false;
      if (out.isEmpty && !allDone && requestsUsed >= _kMaxRequestsPerCall) {
        _scheduleEmptyContinuation();
      }
      return GalleryPageInfo(
        galleries: out,
        nextGid: allDone ? null : WatchedPageState.mergeSentinel,
      );
    }

    /// ④ 带**真实**游标的非首屏续页：当前列表是纯服务端攒的，继续服务端；但对
    /// 外**返回哨兵**，让下一次 loadMore 转回归并（否则新加的本地标签要等下拉
    /// 刷新才出现）。真实游标留在 `state.watchedNextGid`。
    if (!firstPage && realNextGid != null) {
      GalleryPageInfo info = await super.getGalleryPage(nextGid: realNextGid);
      state.watchedNextGid = info.nextGid;
      state.watchedExhausted = info.nextGid == null;
      state.localChunkSignature = signature;
      state.localTagChunks = chunks;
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
    /// 非首屏必须拿当前已展示列表的 gid 做去重种子，否则第 0 页会再追加一遍。
    if (firstPage || keywordChanged || state.mergeIncomplete) {
      Set<int> alreadyShown = firstPage
          ? <int>{}
          : state.galleries.map((g) => g.galleryUrl.gid).toSet();
      state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
      state.emittedGids.addAll(alreadyShown);
    }

    /// 归并进行中标记：若下面任一网络请求抛错（基类会保留旧列表与旧哨兵），
    /// 它必须仍为 true，使下一次 loadMore 重新走「重置 + 用旧列表做去重种子」，
    /// 否则失败后再刷新会从第 0 页重拉且 emittedGids 为空 → 整页重复追加。
    state.mergeIncomplete = true;
    state.localChunkSignature = signature;
    state.localTagChunks = chunks;

    List<Gallery> merged = [];

    /// 本次调用尚未交给列表的 gid。只有整个 getGalleryPage 成功返回前才并入
    /// state.emittedGids；中途抛错时基类保留旧列表，重试不能把这些未展示条目
    /// 当作已发出而跳过。
    Set<int> pageGids = {};

    /// 透传服务端 watched 首页的元信息（totalCount / prevGid / sortOrder / searchWarn）
    GalleryPageInfo? watchedFirstPageInfo;
    int requestsUsed = 0;

    /// Lazy two-way cursor：
    /// - 每次选择头部之前，先保证「未耗尽的一侧」buffer 可用；
    /// - 已发出的重复项在头部先被剔除，不再占住 buffer 阻止补页；
    /// - 两边都耗尽时仍继续排空已有 buffer，直到发满一屏或缓冲清空。
    while (merged.length < _kPageSize) {
      bool budgetLeft = requestsUsed < _kMaxRequestsPerCall;

      if (state.watchedBuffer.isEmpty &&
          !state.watchedExhausted &&
          budgetLeft) {
        requestsUsed++;
        GalleryPageInfo info = await super.getGalleryPage(
          nextGid: state.watchedNextGid,
        );
        watchedFirstPageInfo ??= info;
        state.watchedNextGid = info.nextGid;
        state.watchedExhausted = info.nextGid == null;
        if (info.galleries.isNotEmpty) {
          state.watchedBuffer.addAll(info.galleries);
          state.watchedFrontierTime = _parsePublishTime(
            info.galleries.last.publishTime,
            fallback: state.watchedFrontierTime,
          );
        }
      }

      if (state.localBuffer.isEmpty &&
          !state.localExhausted &&
          requestsUsed < _kMaxRequestsPerCall) {
        requestsUsed += await _ensureLocalBuffer(
          maxRequests: _kMaxRequestsPerCall - requestsUsed,
        );
      }

      if (state.watchedBuffer.isEmpty && state.localBuffer.isEmpty) {
        break;
      }

      /// 一侧缓冲为空但尚未耗尽，说明本轮预算不够、无法知道它下一页的头是否
      /// 更新；此时不能先发另一侧的旧条目，留到下一次调用继续。
      if (state.watchedBuffer.isEmpty && !state.watchedExhausted) {
        break;
      }
      if (state.localBuffer.isEmpty && !state.localExhausted) {
        break;
      }

      Gallery gallery = _takeNewerHead();
      int gid = gallery.galleryUrl.gid;
      if (state.emittedGids.contains(gid) || pageGids.contains(gid)) {
        continue;
      }
      pageGids.add(gid);
      merged.add(gallery);
    }

    bool allExhausted =
        state.watchedExhausted &&
        state.localExhausted &&
        state.watchedBuffer.isEmpty &&
        state.localBuffer.isEmpty;

    state.emittedGids.addAll(pageGids);
    state.mergeIncomplete = false;
    if (merged.isEmpty && !allExhausted && requestsUsed >= _kMaxRequestsPerCall) {
      /// 预算耗尽但还有来源：不能把空页 + 哨兵当成功结束（Base 会停在 idle，
      /// 没有卡片也没有自动加载触发）。下一次事件循环自动继续消耗下一份预算。
      _scheduleEmptyContinuation();
    }

    return GalleryPageInfo(
      galleries: merged,
      prevGid: firstPage ? watchedFirstPageInfo?.prevGid : null,
      nextGid: allExhausted ? null : WatchedPageState.mergeSentinel,
      favoriteSortOrder: watchedFirstPageInfo?.favoriteSortOrder,
      totalCount: watchedFirstPageInfo?.totalCount,
      searchWarn: watchedFirstPageInfo?.searchWarn,
    );
  }

  /// 预算耗尽、本次没有产出但来源未耗尽时，不能在 idle 空列表上等一个不会
  /// 到来的滚动事件。事件队列中安排下一次 loadMore；由 Base 实际提交状态，
  /// 若期间用户已刷新/离开/开始其他请求则放弃。
  void _scheduleEmptyContinuation() {
    if (_emptyContinuationScheduled || isClosed) {
      return;
    }
    _emptyContinuationScheduled = true;
    Future<void>.delayed(Duration.zero, () async {
      _emptyContinuationScheduled = false;
      if (isClosed ||
          state.loadingState != LoadingState.idle ||
          state.nextGid != WatchedPageState.mergeSentinel) {
        return;
      }
      await loadMore();
    });
  }

  /// 保证本地关注一路缓冲区有数据（或标记该路到底）。
  ///
  /// 按批次依次翻页：当前批次 nextGid 为空即换下一批（本批游标清零），直到拉到
  /// 一个非空页或所有批到底。返回本轮实际发起的请求数，并受本次调用剩余额度约束。
  Future<int> _ensureLocalBuffer({required int maxRequests}) async {
    int requests = 0;
    while (state.localBuffer.isEmpty &&
        !state.localExhausted &&
        state.localChunkIndex < state.localTagChunks.length) {
      if (requests >= maxRequests) {
        break;
      }
      List<String> chunk = state.localTagChunks[state.localChunkIndex];
      if (chunk.isEmpty) {
        state.localChunkIndex++;
        state.localNextGid = null;
        continue;
      }
      String keyword = localFavoriteService.buildSearchKeyword(chunk);
      requests++;
      GalleryPageInfo info = await _requestLocalGalleryPage(
        keyword: keyword,
        nextGid: state.localNextGid,
      );

      if (info.nextGid == null) {
        /// 当前批次翻完
        state.localChunkIndex++;
        state.localNextGid = null;
      } else {
        state.localNextGid = info.nextGid;
      }

      if (info.galleries.isNotEmpty) {
        /// bail 护栏：分批后仍可能命中过重组合。整页结果不含本批任何 tag →
        /// 判定为服务端 bail（整站列表），丢弃本批，避免把无关条目混进列表。
        if (_looksLikeBail(info.galleries, chunk)) {
          log.warning(
            'local favorite chunk bailed, skipped ${chunk.length} tags',
          );
          if (_lastWarned != 'bail') {
            _lastWarned = 'bail';
            toast('localFavoriteNoResultHint'.tr);
          }
          state.localChunkIndex++;
          state.localNextGid = null;
          continue;
        }
        state.localBuffer.addAll(info.galleries);
        state.localFrontierTime = _parsePublishTime(
          info.galleries.last.publishTime,
          fallback: state.localFrontierTime,
        );
      }
    }
    if (state.localChunkIndex >= state.localTagChunks.length) {
      state.localExhausted = true;
    }
    return requests;
  }

  /// 判断一页结果是否其实是服务端 bail 后返回的整站列表。
  ///
  /// 合法纯 OR 结果的**每一条**画廊都至少带一个本批目标 tag；只要有一条画廊
  /// 没解析出 tag（Minimal/Thumbnail）或未命中目标，就不能信任这页列表及其
  /// nextGid。无法验证时保守按 bail 降级，宁可跳过该批也不把整站内容混入关注流。
  bool _looksLikeBail(List<Gallery> galleries, List<String> chunkTags) {
    Set<String> targets = chunkTags.map(_normalizeTagKey).toSet();
    for (Gallery gallery in galleries) {
      bool matched = false;
      for (List<GalleryTag> tagList in gallery.tags.values) {
        for (GalleryTag tag in tagList) {
          if (targets.contains(
            _normalizeTagKey('${tag.tagData.namespace}:${tag.tagData.key}'),
          )) {
            matched = true;
            break;
          }
        }
        if (matched) {
          break;
        }
      }
      if (!matched) {
        return true;
      }
    }
    return false;
  }

  String _normalizeTagKey(String tag) {
    int i = tag.indexOf(':');
    if (i <= 0) {
      return tag.toLowerCase();
    }
    String ns = tag.substring(0, i);
    ns = EHNamespace.findNameSpaceFromDescOrAbbr(ns)?.desc ?? ns;
    return '$ns:${tag.substring(i + 1)}'.toLowerCase();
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
      DateTime watchedTime = _parsePublishTime(
        watchedBuffer.first.publishTime,
        fallback: state.watchedFrontierTime,
      );
      DateTime localTime = _parsePublishTime(
        localBuffer.first.publishTime,
        fallback: state.localFrontierTime,
      );
      takeWatched = !watchedTime.isBefore(localTime);
    }

    return takeWatched ? watchedBuffer.removeAt(0) : localBuffer.removeAt(0);
  }

  /// 本地关注一路请求：单个批次的纯 OR keyword 下推，游标与 watched 完全独立。
  ///
  /// 🔴 本地一路的任何失败都**不能**拖垮整页：一个表站封禁词会让整条 OR 查询
  /// 命中警告页。共享解析器只返回 searchWarn；本路线在确认致命警告且结果为空时
  /// 转成本批降级，避免把错误当成「本批翻完」继续污染列表。
  Future<GalleryPageInfo> _requestLocalGalleryPage({
    required String keyword,
    String? nextGid,
  }) async {
    GalleryPageInfo info;
    try {
      /// 本地一路必须沿用用户在关注页设的**筛选条件**（分类 / 语言 / 评分 /
      /// 页数等都在 `state.searchConfig` 上），只把检索串换成关注标签的 OR 组：
      /// - `keyword` = 本批 OR 串；
      /// - `tags` 清空，否则 `computeTagKeywords` 会再拼一层 AND；
      /// - `searchType` 必须改回 gallery —— 关注页的 config 是 SearchType.watched，
      ///   `toPath()` 会返回 `/watched`，本地 OR 查询打错端点。
      SearchConfig localSearchConfig = state.searchConfig.copyWith(
        searchType: SearchType.gallery,
        keyword: keyword,
        tags: [],
      );

      info = await ehRequest.requestGalleryPage(
        nextGid: nextGid,
        searchConfig: localSearchConfig,
        parser: EHSpiderParser.galleryPage2GalleryPageInfo,
      );

      if (info.galleries.isEmpty && EHSpiderParser.isFatalGallerySearchWarn(info.searchWarn)) {
        throw EHSiteException(
          type: EHSiteExceptionType.searchFailed,
          /// isFatalGallerySearchWarn 已保证非空；分析器无法跨函数收窄 String?。
          message: info.searchWarn!,
          shouldPauseAllDownloadTasks: false,
        );
      }
    } on EHSiteException catch (e) {
      /// 只有站点明确的致命搜索警告才是本批永久不可用；Cloudflare、超限、
      /// 空响应、服务端错误等仍属瞬时错误，必须向上冒泡保留重试机会。
      if (e.type != EHSiteExceptionType.searchFailed) {
        rethrow;
      }
      return _degradeLocalRoute(e.message);
    }

    /// DioException 等瞬时网络错误与程序错误不在这里吞掉：基类保留旧列表；
    /// 下一次 loadMore 因 mergeIncomplete 重置并从第 0 批重新归并（已展示 gid
    /// 参与去重，所以不会丢条目或重复，代价是重试会重发前面批次）。

    String? warn = info.searchWarn;
    if (warn != null && warn != _lastWarned) {
      _lastWarned = warn;
      toast('localFavoriteNoResultHint'.tr);
    }

    return info;
  }

  /// 本地一路失败时的降级：本轮无数据 + 标记该批到底，整页继续显示服务端结果。
  GalleryPageInfo _degradeLocalRoute(String reason) {
    log.warning('local favorite route degraded to empty: $reason');
    if (_lastWarned != reason) {
      _lastWarned = reason;
      toast('localFavoriteNoResultHint'.tr);
    }
    return GalleryPageInfo(galleries: [], nextGid: null);
  }

  /// `Gallery.publishTime` 是 String，列表页 DOM 为 `yyyy-MM-dd HH:mm`（UTC）。
  /// 主路径按 UTC 解析；退化路径统一转 UTC；都失败则沿用上一个 frontier。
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