import 'package:get/get.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/database/dao/local_favorite_tag_dao.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/utils/toast_util.dart';

import '../../service/log.dart';
import '../base/base_page_logic.dart';
import 'local_favorite_page_state.dart';

class LocalFavoritePageLogic extends BasePageLogic {
  @override
  final LocalFavoritePageState state = LocalFavoritePageState();

  /// 【必须】:48 abstract getter, must implement.
  /// true would let base onInit read localConfig async and overwrite
  /// the searchConfig we rebuild from DB.
  @override
  bool get useSearchConfig => false;

  /// 【必须】default true, base onInit would call loadMore() directly and
  /// fire an unfiltered site-wide request before we rebuild the keyword.
  @override
  bool get autoLoadForFirstTime => false;

  /// default false, written explicitly for clarity
  @override
  bool get autoLoadNeedLogin => false;

  /// last searchWarn text that has been toasted, for dedup (§4.3.5)
  String? _lastWarned;

  @override
  Future<void> onInit() async {
    await super.onInit();

    await _rebuildKeyword();

    /// use handleClearAndRefresh, not handleRefresh: refreshState alone
    /// won't show the loading indicator nor a retry entry on failure (§4.3.2)
    return handleClearAndRefresh();
  }

  /// pull-down refresh etc.: rebuild the OR keyword from DB first, otherwise
  /// an EX->EH switch or tag edit in manage page would reuse a stale keyword (§4.3.4)
  @override
  Future<void> handleRefresh({String? updateId}) async {
    await _rebuildKeyword();
    return super.handleRefresh(updateId: updateId);
  }

  /// §4.3.3: empty keyword short-circuit, otherwise f_search='' returns the
  /// whole site and the empty state could be "tapped through".
  /// §4.3.5: toast searchWarn with dedup; first screen always toasts.
  @override
  Future<GalleryPageInfo> getGalleryPage({
    String? prevGid,
    String? nextGid,
    DateTime? seek,
  }) async {
    if (state.searchConfig.keyword?.isEmpty ?? true) {
      return Future.value(GalleryPageInfo(galleries: []));
    }

    GalleryPageInfo galleryPageInfo = await super.getGalleryPage(
      prevGid: prevGid,
      nextGid: nextGid,
      seek: seek,
    );

    String? searchWarn = galleryPageInfo.searchWarn;
    if (searchWarn != null) {
      bool isFirstScreen = prevGid == null && nextGid == null;
      if (isFirstScreen || searchWarn != _lastWarned) {
        _lastWarned = searchWarn;
        toast('localFavoriteNoResultHint'.tr);
      }
    }

    return galleryPageInfo;
  }

  /// rebuild searchConfig from DB + service. Use SearchConfig constructor,
  /// NOT copyWith (copyWith keeps old values on null, language would remain
  /// and break the pure-OR keyword).
  Future<void> _rebuildKeyword() async {
    List<LocalFavoriteTagData> searchableTags = await localFavoriteService
        .getSearchableTags();
    state.searchConfig = SearchConfig(
      keyword: localFavoriteService.buildSearchKeyword(
        searchableTags.map((t) => t.tag).toList(),
      ),
    );

    List<LocalFavoriteTagData> allTags = await LocalFavoriteTagDao.selectAll();
    state.noConfiguredTag = allTags.isEmpty;

    log.info(
      'LocalFavoritePage keyword rebuilt, ${searchableTags.length} searchable / ${allTags.length} total',
    );
  }
}
