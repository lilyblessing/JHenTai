import 'package:get/get.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/database/dao/local_favorite_tag_dao.dart';
import 'package:jhentai/src/extension/get_logic_extension.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/widget/eh_alert_dialog.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import 'manage_local_favorite_page_state.dart';

class ManageLocalFavoritePageLogic extends GetxController {
  final ManageLocalFavoritePageState state = ManageLocalFavoritePageState();

  final String bodyId = ManageLocalFavoritePageState.bodyId;

  /// 按搜索词过滤（tag 串与翻译后的名字都参与匹配，对齐 tag_sets filteredTags）
  List<LocalFavoriteTagData> get filteredTags {
    String kw = state.searchKeyword.trim().toLowerCase();
    if (kw.isEmpty) {
      return state.tags;
    }
    return state.tags.where((t) {
      if (t.tag.toLowerCase().contains(kw)) {
        return true;
      }
      TagData? tr = state.translations[t.tag];
      String? name = tr?.tagName;
      return name != null && name.toLowerCase().contains(kw);
    }).toList();
  }

  void enterSearchMode() {
    state.searchMode = true;
    updateSafely([bodyId, ManageLocalFavoritePageState.searchId, ManageLocalFavoritePageState.titleId]);
  }

  void exitSearchMode() {
    state.searchMode = false;
    state.searchKeyword = '';
    state.searchController.clear();
    updateSafely([bodyId, ManageLocalFavoritePageState.searchId, ManageLocalFavoritePageState.titleId]);
  }

  void updateSearchKeyword(String keyword) {
    state.searchKeyword = keyword;
    updateSafely([bodyId]);
  }

  /// 设置/清除某个 tag 的自定义高亮色（null = 回到默认色）
  Future<void> handleUpdateColor(String tag, int? color) async {
    try {
      await LocalFavoriteTagDao.updateColor(tag, color);
      await localFavoriteService.refreshFavoriteCache();
      await getTags();
    } catch (e) {
      log.error('Update local favorite tag color failed, tag:$tag', e);
      toast('failed'.tr);
    }
  }

  @override
  Future<void> onInit() async {
    super.onInit();
    await getTags();
  }

  @override
  void onClose() {
    state.searchController.dispose();
    super.onClose();
  }

  Future<void> getTags() async {
    try {
      List<LocalFavoriteTagData> tags = await LocalFavoriteTagDao.selectAll();
      tags.sort((a, b) => a.insertTime.compareTo(b.insertTime));
      state.tags = tags;
      state.loadingState = tags.isEmpty
          ? LoadingState.noData
          : LoadingState.success;
    } catch (e) {
      log.error('Get local favorite tags failed', e);
      state.loadingState = LoadingState.error;
      updateSafely([bodyId]);
      return;
    }

    /// 先渲染，再补翻译：`_resolveTranslations` 是逐条串行 DB 查询（N+1），
    /// 放在首次 update 之前会让列表一直卡在 loading。
    updateSafely([bodyId]);

    if (state.tags.isNotEmpty) {
      await _resolveTranslations(state.tags);
      updateSafely([bodyId]);
    }
  }

  /// v2: resolve translations for the ListTile titles (tag_sets_page _Tag style).
  /// Failure of a single lookup must not break the list — fall back to null.
  Future<void> _resolveTranslations(List<LocalFavoriteTagData> tags) async {
    Map<String, TagData?> translations = {};
    for (LocalFavoriteTagData t in tags) {
      int i = t.tag.indexOf(':');
      if (i <= 0 || i == t.tag.length - 1) {
        translations[t.tag] = null;
        continue;
      }
      try {
        translations[t.tag] = await tagTranslationService.getTagTranslation(
          t.tag.substring(0, i),
          t.tag.substring(i + 1),
        );
      } catch (e) {
        log.error('Translate local favorite tag failed, tag:${t.tag}', e);
        translations[t.tag] = null;
      }
    }
    state.translations = translations;
  }

  Future<void> handleDeleteTag(String tag) async {
    bool? result = await Get.dialog(
      EHDialog(title: 'localFavoriteDeleteConfirm'.tr),
    );
    if (result != true) {
      return;
    }

    try {
      await localFavoriteService.removeFavoriteTag(tag);
    } catch (e) {
      log.error('Delete local favorite tag failed', e);
    }
    await getTags();
  }

  /// §4.5.5: insert first (blocked = false), then detect, then mark detected.
  /// If detection is cancelled or fails midway, inserted data stays
  /// blocked = false, equivalent to "not detected" — user data is never lost.
  Future<void> handleSaveTags(List<String> newTags) async {
    if (state.detecting) {
      return;
    }
    if (newTags.isEmpty) {
      return;
    }

    state.detecting = true;
    state.detectCancelRequested = false;
    state.detectDone = 0;
    state.detectTotal = 0;
    updateSafely([bodyId]);

    try {
      /// step1: insert first, dedup by unique index
      for (String tag in newTags) {
        await LocalFavoriteTagDao.insertIfAbsent(tag);
      }
      await localFavoriteService.refreshFavoriteCache();

      /// step2: detect ban words serially, cooperative cancel per request round
      List<String> bannedTags = await localFavoriteService.detectBannedTags(
        newTags,
        onProgress: (int done, int total) {
          state.detectDone = done;
          state.detectTotal = total;
          updateSafely([bodyId]);
        },
        isCancelled: () => state.detectCancelRequested || isClosed,
      );

      /// step3: mark detected tags as blocked, but still keep them in DB (isolate, don't delete)
      for (String tag in bannedTags) {
        await LocalFavoriteTagDao.updateBlockedFlag(tag, true);
      }

      if (state.detectCancelRequested) {
        toast('localFavoriteDetectAborted'.tr);
      } else if (bannedTags.isNotEmpty) {
        toast('localFavoriteBlockedHint'.tr);
      }
    } catch (e) {
      log.error('Detect banned tags failed', e);
    } finally {
      state.detecting = false;
      state.detectCancelRequested = false;
      updateSafely([bodyId]);
      await getTags();
    }
  }

  /// cancel button only sets the flag; the detection loop checks it
  /// cooperatively per request round (§4.5.5)
  void cancelDetect() {
    state.detectCancelRequested = true;
    updateSafely([bodyId]);
  }

  /// §4.5.6 mitigation: manual re-detect entry for all tags, handles the
  /// "ex permission lost, tags saved while ex was available" gap.
  /// Only sets flags for detected tags, never clears existing flags, so a
  /// skipped detection can't wrongly unblock real banned tags.
  Future<void> handleRedetectAll() async {
    if (state.detecting) {
      return;
    }
    if (state.tags.isEmpty) {
      return;
    }

    state.detecting = true;
    state.detectCancelRequested = false;
    state.detectDone = 0;
    state.detectTotal = 0;
    updateSafely([bodyId]);

    try {
      List<String> tags = state.tags.map((t) => t.tag).toList();
      List<String> bannedTags = await localFavoriteService.detectBannedTags(
        tags,
        onProgress: (int done, int total) {
          state.detectDone = done;
          state.detectTotal = total;
          updateSafely([bodyId]);
        },
        isCancelled: () => state.detectCancelRequested || isClosed,
      );

      for (String tag in bannedTags) {
        await LocalFavoriteTagDao.updateBlockedFlag(tag, true);
      }

      if (state.detectCancelRequested) {
        toast('localFavoriteDetectAborted'.tr);
      } else if (bannedTags.isNotEmpty) {
        toast('localFavoriteBlockedHint'.tr);
      }
    } catch (e) {
      log.error('Re-detect banned tags failed', e);
    } finally {
      state.detecting = false;
      state.detectCancelRequested = false;
      updateSafely([bodyId]);
      await getTags();
    }
  }
}
