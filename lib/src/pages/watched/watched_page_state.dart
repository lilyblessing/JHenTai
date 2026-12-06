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
  /// 基类只把 getGalleryPage 返回的 nextGid 原样存进 state.nextGid / 传回
  /// getGalleryPage，真实游标由这里保管；返回值里是一个哨兵值。
  /// ---------------------------------------------------------------------------

  /// 哨兵值：两侧还有未拉完的数据时返回给基类的非 null nextGid
  static const String mergeSentinel = 'watchedLocalMergeMore';

  /// 本地关注一路的翻页游标（独立于服务端 watched 的 nextGid）
  String? localNextGid;

  /// 服务端 watched 一路的真实游标（state.nextGid 存的是哨兵值）
  String? watchedNextGid;

  /// 两侧是否已到底
  bool watchedExhausted = false;
  bool localExhausted = false;

  /// 已取到但尚未发出的剩余条目（各侧页大小 25，归并每轮只发出 25 条，
  /// 剩余的留在缓冲区等下一次 loadMore 继续发）
  List<Gallery> watchedBuffer = [];
  List<Gallery> localBuffer = [];

  /// 各侧已交付（已发出或已入缓冲）的最旧条目时间，用于决定下一轮拉哪一侧
  DateTime? watchedFrontierTime;
  DateTime? localFrontierTime;

  void resetMergeState() {
    localNextGid = null;
    watchedNextGid = null;
    watchedExhausted = false;
    localExhausted = false;
    watchedBuffer.clear();
    localBuffer.clear();
    watchedFrontierTime = null;
    localFrontierTime = null;
  }
}
