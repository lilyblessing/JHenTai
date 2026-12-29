import '../../model/gallery.dart';
import '../../model/search_config.dart';
import '../../routes/routes.dart';
import '../base/base_page_state.dart';

class WatchedPageState extends BasePageState {
  @override
  String get route => Routes.watched;

  @override
  SearchConfig searchConfig = SearchConfig(searchType: SearchType.watched);

  /// ---------------------------------------------------------------------------
  /// v2 双路归并状态（设计书 §7.5）：
  /// 服务端 watched 与 本地关注 各自独立游标翻页，nextGid 不可互换。
  /// 基类只把 getGalleryPage 返回的 nextGid 原样存进 state.nextGid 并传回，
  /// 真实游标由这里保管；返回给基类的是 [mergeSentinel]。
  /// ---------------------------------------------------------------------------

  /// 哨兵值：两侧还有未拉完的数据时返回给基类的非 null nextGid。
  ///
  /// ⚠️ 它**绝不能**被当作真实游标发给服务端：基类在 jumpPage 里会把
  /// `state.nextGid`（可能就是本哨兵）原样传给 getGalleryPage，覆写必须先剥掉。
  static const String mergeSentinel = 'watchedLocalMergeMore';

  /// 服务端 watched 一路的真实游标（state.nextGid 存的是哨兵值）
  String? watchedNextGid;

  /// watched 是否已到底；本地每个批各自维护 exhausted
  bool watchedExhausted = false;

  /// watched 已取到但尚未发出的剩余条目
  List<Gallery> watchedBuffer = [];

  /// watched 已入缓冲的最旧条目时间（仅诊断/预取参考，不参与正确性判断）
  DateTime? watchedFrontierTime;

  /// 已经发出给列表的 gid（跨批次去重）。
  ///
  /// 基类的 `_cleanDuplicateGallery` 实际是引用比较（GalleryUrl 无 operator ==），
  /// 从不生效，所以「同一画廊在 watched 与本地两路分属不同页」只能靠这里兜住。
  Set<int> emittedGids = {};

  /// 本地关注 tag 的分批（每批至多 6 个 tag）。
  ///
  /// EH 的 OR 检索在单次组合过重时会 bail（返回整站列表），所以本地一路必须
  /// 分多批请求；这里保存当前这批分法，供逐批翻页使用。
  List<List<String>> localTagChunks = [];

  /// 每个本地 tag 批一条独立流：自己的游标、页缓冲、耗尽状态。
  /// 严格全时间序必须对这些流做 K 路归并，不能消费完一批才拉下一批。
  List<LocalMergeStreamState> localStreams = [];

  void initLocalStreams(List<List<String>> chunks) {
    localTagChunks = chunks;
    localStreams = List.generate(chunks.length, (int i) => LocalMergeStreamState(i));
  }

  /// 上一次分批评用的签名（tag 变化 → 重新 arm 归并）。
  String? localChunkSignature;

  /// 归并开始但未完整走完一轮（刷新中途失败 / 走过 jumpPage）。
  /// 下次进入归并时必须重置，且要拿当前已展示列表做去重种子，避免把第 0 页
  /// 追加到旧列表尾部。
  bool mergeIncomplete = false;

  /// [keepEmitted] 为 true 时保留已发出 gid 集合（残页续推用）。
  void resetMergeState({bool keepEmitted = false}) {
    watchedNextGid = null;
    watchedExhausted = false;
    watchedBuffer.clear();
    watchedFrontierTime = null;
    localStreams = [];
    if (!keepEmitted) {
      emittedGids.clear();
    }
  }
}

class LocalMergeStreamState {
  final int index;
  String? nextGid;
  bool exhausted = false;
  List<Gallery> buffer = [];

  LocalMergeStreamState(this.index);
}
