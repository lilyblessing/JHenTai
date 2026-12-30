import 'dart:convert';

import 'package:get/get.dart';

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
import 'package:jhentai/src/utils/local_favorite_merge_policy.dart';
import 'package:jhentai/src/utils/local_favorite_query.dart';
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

typedef WatchedPageFetcher = Future<GalleryPageInfo> Function({
  String? prevGid,
  String? nextGid,
  DateTime? seek,
});

typedef LocalFavoritePageFetcher = Future<GalleryPageInfo> Function({
  required SearchConfig searchConfig,
  String? nextGid,
});

typedef SearchableLocalFavoriteTagsLoader = Future<List<LocalFavoriteTagData>> Function();

class WatchedPageLogic extends BasePageLogic {
  /// Optional test seams. Production uses the defaults below (super.getGalleryPage,
  /// ehRequest.requestGalleryPage, localFavoriteService, userSetting).
  final WatchedPageFetcher? watchedPageFetcher;
  final LocalFavoritePageFetcher? localFavoritePageFetcher;
  final SearchableLocalFavoriteTagsLoader? searchableTagsLoader;
  final bool Function()? hasLoggedInProvider;
  final LocalFavoriteService? injectedFavoriteService;

  WatchedPageLogic({
    this.watchedPageFetcher,
    this.localFavoritePageFetcher,
    this.searchableTagsLoader,
    this.hasLoggedInProvider,
    this.injectedFavoriteService,
  });

  @override
  LocalFavoriteService get favoriteService => injectedFavoriteService ?? localFavoriteService;

  @override
  bool get useSearchConfig => true;

  @override
  bool get autoLoadNeedLogin => true;

  @override
  final WatchedPageState state = WatchedPageState();

  /// 上一次已提示过的 searchWarn 文本，避免每页重复 toast
  String? _lastWarned;

  bool _emptyContinuationScheduled = false;

  late final PublishTimeMergePolicy<Gallery> _mergePolicy = PublishTimeMergePolicy<Gallery>(
    gidOf: (Gallery gallery) => gallery.galleryUrl.gid,
    publishTimeOf: (Gallery gallery) => gallery.publishTime,
    onInvalidPublishTime: (Gallery gallery, String sourceLabel) => log.warning(
      'Drop gallery with invalid publishTime from $sourceLabel, gid:${gallery.galleryUrl.gid}, raw:${gallery.publishTime}',
    ),
  );

  Future<GalleryPageInfo> _fetchWatchedPage({String? prevGid, String? nextGid, DateTime? seek}) {
    final WatchedPageFetcher? fetcher = watchedPageFetcher;
    if (fetcher != null) {
      return fetcher(prevGid: prevGid, nextGid: nextGid, seek: seek);
    }
    return super.getGalleryPage(prevGid: prevGid, nextGid: nextGid, seek: seek);
  }

  Future<List<LocalFavoriteTagData>> _loadSearchableTags() {
    final SearchableLocalFavoriteTagsLoader? loader = searchableTagsLoader;
    if (loader != null) {
      return loader();
    }
    return localFavoriteService.getSearchableTags();
  }

  bool _hasLoggedIn() => hasLoggedInProvider?.call() ?? userSetting.hasLoggedIn();

  Future<GalleryPageInfo> _fetchLocalGalleryPage({required SearchConfig searchConfig, String? nextGid}) {
    final LocalFavoritePageFetcher? fetcher = localFavoritePageFetcher;
    if (fetcher != null) {
      return fetcher(searchConfig: searchConfig, nextGid: nextGid);
    }
    return ehRequest.requestGalleryPage(
      nextGid: nextGid,
      searchConfig: searchConfig,
      parser: EHSpiderParser.galleryPage2GalleryPageInfo,
    );
  }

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
      GalleryPageInfo info = await _fetchWatchedPage(
        prevGid: prevGid,
        nextGid: realNextGid,
        seek: seek,
      );
      if (seek != null) {
        state.resetMergeState();
        state.emittedGids.addAll(info.galleries.map((g) => g.galleryUrl.gid));
        state.watchedNextGid = info.nextGid;
        state.watchedExhausted = info.nextGid == null;
        bool hasLocal = (await _loadSearchableTags()).isNotEmpty;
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
    List<LocalFavoriteTagData> searchableTags = await _loadSearchableTags();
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
      GalleryPageInfo info = await _fetchWatchedPage(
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
    if (!_hasLoggedIn()) {
      if (firstPage || keywordChanged || state.mergeIncomplete) {
        Set<int> alreadyShown = firstPage
            ? <int>{}
            : state.galleries.map((g) => g.galleryUrl.gid).toSet();
        state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
        state.emittedGids.addAll(alreadyShown);
        state.initLocalStreams(chunks);
        state.mergeIncomplete = false;
      } else if (state.localStreams.isEmpty) {
        state.initLocalStreams(chunks);
      }
      state.localChunkSignature = signature;
      return _mergeLocalOnly();
    }

    /// ④ 带**真实**游标的非首屏续页：当前列表是纯服务端攒的，继续服务端；但对
    /// 外**返回哨兵**，让下一次 loadMore 转回归并（否则新加的本地标签要等下拉
    /// 刷新才出现）。真实游标留在 `state.watchedNextGid`。
    if (!firstPage && realNextGid != null) {
      GalleryPageInfo info = await _fetchWatchedPage(nextGid: realNextGid);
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
    bool rearm = firstPage || keywordChanged || state.mergeIncomplete;
    if (rearm) {
      Set<int> alreadyShown = firstPage
          ? <int>{}
          : state.galleries.map((g) => g.galleryUrl.gid).toSet();
      state.resetMergeState(keepEmitted: alreadyShown.isNotEmpty);
      state.emittedGids.addAll(alreadyShown);
      state.initLocalStreams(chunks);
    } else if (state.localStreams.isEmpty) {
      state.initLocalStreams(chunks);
    }

    /// 归并进行中标记：任一网络请求抛错时 Base 保留旧列表与哨兵，下一次 loadMore
    /// 必须重置并从已展示 gid 重新去重。
    state.mergeIncomplete = true;
    state.localChunkSignature = signature;

    List<Gallery> merged = [];
    Set<int> pageGids = {};
    GalleryPageInfo? watchedFirstPageInfo;
    int requestsUsed = 0;

    /// 严格全时间序：watched + 每个本地 tag 批都是一条独立有序流。
    /// 选择最大头之前，所有未耗尽流都必须有已知头部；预算不足就延后，
    /// 绝不拿不完整信息提前发出条目。并列先 watched，再批索引小者。
    while (merged.length < _kPageSize) {
      bool budgetBlocked = false;
      if (state.watchedBuffer.isEmpty && !state.watchedExhausted) {
        if (requestsUsed >= _kMaxRequestsPerCall) {
          budgetBlocked = true;
        } else {
          requestsUsed++;
          GalleryPageInfo info = await _fetchWatchedPage(nextGid: state.watchedNextGid);
          watchedFirstPageInfo ??= info;
          state.watchedNextGid = info.nextGid;
          state.watchedExhausted = info.nextGid == null;
          _appendValidTimeGalleries(state.watchedBuffer, info.galleries, 'watched');
          if (info.galleries.isNotEmpty) {
            state.watchedFrontierTime = _mergePolicy.tryParsePublishTime(info.galleries.last.publishTime) ?? state.watchedFrontierTime;
          }
        }
      }

      if (!budgetBlocked) {
        for (LocalMergeStreamState<Gallery> stream in state.localStreams) {
          if (stream.buffer.isNotEmpty || stream.exhausted) {
            continue;
          }
          if (requestsUsed >= _kMaxRequestsPerCall) {
            budgetBlocked = true;
            break;
          }
          requestsUsed += await _fillLocalStream(stream, maxRequests: _kMaxRequestsPerCall - requestsUsed);
          if (stream.buffer.isEmpty && !stream.exhausted) {
            budgetBlocked = true;
            break;
          }
        }
      }
      if (budgetBlocked) {
        break;
      }
      /// watched 也可能返回非末页空结果；没有已知头就不能比较，继续在预算内
      /// 拉它的下一页，绝不能先发出可能比它旧的本地条目。
      if (state.watchedBuffer.isEmpty && !state.watchedExhausted) {
        if (requestsUsed >= _kMaxRequestsPerCall) {
          break;
        }
        continue;
      }

      MergeStep<Gallery> step = _mergePolicy.takeNext(
        watchedBuffer: state.watchedBuffer,
        localStreams: state.localStreams,
        emittedGids: state.emittedGids,
        pageGids: pageGids,
      );
      if (step.kind == MergeStepKind.empty) {
        break;
      }
      if (step.kind == MergeStepKind.skipped) {
        continue;
      }
      merged.add(step.item!);
    }

    bool allExhausted = _mergePolicy.allExhausted(
      watchedExhausted: state.watchedExhausted,
      watchedBuffer: state.watchedBuffer,
      localStreams: state.localStreams,
    );

    state.emittedGids.addAll(pageGids);
    state.mergeIncomplete = false;
    if (!allExhausted && requestsUsed >= _kMaxRequestsPerCall && merged.length < _kPageSize) {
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

  /// 只接受 publishTime 可解析的画廊；解析失败显式记录并丢弃，绝不按 epoch
  /// 塞进时间序，否则脏数据会被静默压到列表最旧位置污染全流。
  void _appendValidTimeGalleries(List<Gallery> target, List<Gallery> source, String sourceLabel) {
    _mergePolicy.appendValidPublishTime(target, source, sourceLabel);
  }

  /// 给某一条本地批流补到至少一个已知头部，或标为耗尽；返回消耗的请求数。
  /// 各批各自保留 nextGid，互不串行阻塞，这是严格全局时间序的基础。
  Future<int> _fillLocalStream(LocalMergeStreamState<Gallery> stream, {required int maxRequests}) async {
    int requests = 0;
    while (stream.buffer.isEmpty && !stream.exhausted && requests < maxRequests) {
      List<String> chunk = state.localTagChunks[stream.index];
      if (chunk.isEmpty) {
        stream.exhausted = true;
        break;
      }
      requests++;
      GalleryPageInfo info = await _requestLocalGalleryPage(
        keyword: localFavoriteService.buildSearchKeyword(chunk),
        nextGid: stream.nextGid,
      );
      stream.nextGid = info.nextGid;
      stream.exhausted = info.nextGid == null;
      if (info.galleries.isNotEmpty) {
        if (_looksLikeBail(info.galleries, chunk)) {
          log.warning('local favorite chunk ${stream.index} bailed, skipped ${chunk.length} tags');
          if (_lastWarned != 'bail') {
            _lastWarned = 'bail';
            toast('localFavoriteNoResultHint'.tr);
          }
          stream.buffer.clear();
          stream.exhausted = true;
          break;
        }
        _appendValidTimeGalleries(stream.buffer, info.galleries, 'local batch ${stream.index}');
      }
    }
    return requests;
  }

  /// 未登录只有本地流（但可能多批）：同样做严格 k 路归并，不只是逐批拼接。
  Future<GalleryPageInfo> _mergeLocalOnly() async {
    state.mergeIncomplete = true;
    List<Gallery> out = [];
    Set<int> pageGids = {};
    int requestsUsed = 0;
    while (out.length < _kPageSize) {
      bool budgetBlocked = false;
      for (LocalMergeStreamState<Gallery> stream in state.localStreams) {
        if (stream.buffer.isNotEmpty || stream.exhausted) {
          continue;
        }
        if (requestsUsed >= _kMaxRequestsPerCall) {
          budgetBlocked = true;
          break;
        }
        requestsUsed += await _fillLocalStream(stream, maxRequests: _kMaxRequestsPerCall - requestsUsed);
        if (stream.buffer.isEmpty && !stream.exhausted) {
          budgetBlocked = true;
          break;
        }
      }
      if (budgetBlocked) {
        break;
      }
      MergeStep<Gallery> step = _mergePolicy.takeNext(
        watchedBuffer: const <Gallery>[],
        localStreams: state.localStreams,
        emittedGids: state.emittedGids,
        pageGids: pageGids,
      );
      if (step.kind == MergeStepKind.empty) {
        break;
      }
      if (step.kind == MergeStepKind.skipped) {
        continue;
      }
      out.add(step.item!);
    }
    bool allDone = _mergePolicy.allExhausted(
      watchedExhausted: true,
      watchedBuffer: const <Gallery>[],
      localStreams: state.localStreams,
    );
    state.emittedGids.addAll(pageGids);
    state.mergeIncomplete = false;
    if (!allDone && requestsUsed >= _kMaxRequestsPerCall && out.length < _kPageSize) {
      _scheduleEmptyContinuation();
    }
    return GalleryPageInfo(
      galleries: out,
      nextGid: allDone ? null : WatchedPageState.mergeSentinel,
    );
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
      /// 本地一路必须沿用用户在关注页设的**全部筛选条件**（分类 / 语言 / 评分 /
      /// 页数 / 搜索关键词 / 搜索标签都在 `state.searchConfig` 上），只把本地
      /// 关注标签的 OR 组作为额外检索条件：
      /// - `keyword` = 本批 OR 串 + 用户原搜索关键词（空格 AND）；不能覆盖原
      ///   keyword，否则 `language:"japanese$"` / `-"COMIC BAVEL"` 静默失效；
      /// - `tags` 保留，`computeTagKeywords` 会把它作为 AND 条件拼到 OR 组后；
      /// - `searchType` 必须改回 gallery —— 关注页的 config 是 SearchType.watched，
      ///   `toPath()` 会返回 `/watched`，本地 OR 查询打错端点。
      SearchConfig localSearchConfig = state.searchConfig.copyWith(
        searchType: SearchType.gallery,
        keyword: combineLocalFavoriteSearchKeyword(keyword, state.searchConfig.keyword),
      );

      info = await _fetchLocalGalleryPage(
        searchConfig: localSearchConfig,
        nextGid: nextGid,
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


}
