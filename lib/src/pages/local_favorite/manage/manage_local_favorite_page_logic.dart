import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/database/dao/local_favorite_tag_dao.dart';
import 'package:jhentai/src/extension/get_logic_extension.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/setting/preference_setting.dart';
import 'package:jhentai/src/utils/local_favorite_tag_key.dart';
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
      if (name != null && name.toLowerCase().contains(kw)) {
        return true;
      }
      return tr?.translatedNamespace?.toLowerCase().contains(kw) == true;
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

  String? _translationLocaleKey;

  /// v2: resolve translations for the ListTile titles (tag_sets_page _Tag style).
  /// Failure of a single lookup must not break the list — fall back to null.
  Future<void> _resolveTranslations(List<LocalFavoriteTagData> tags) async {
    final locale = preferenceSetting.locale.value;
    String localeKey = '${locale.languageCode}_${locale.scriptCode ?? ''}_${locale.countryCode ?? ''}';
    if (_translationLocaleKey != localeKey) {
      /// 管理页 logic 可能常驻；切换语言后旧译文缓存必须整体失效。
      _translationLocaleKey = localeKey;
      state.translations = {};
    }
    Map<String, TagData?> translations = {};
    for (LocalFavoriteTagData t in tags) {
      /// 翻译结果按原始 tag 文本缓存：改色/删除/重复导入时已解析过的条目不重查。
      if (state.translations.containsKey(t.tag)) {
        translations[t.tag] = state.translations[t.tag];
        continue;
      }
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
      bool removed = await localFavoriteService.removeFavoriteTag(tag);
      if (!removed) {
        toast('failed'.tr);
      }
    } catch (e) {
      log.error('Delete local favorite tag failed', e);
      toast('failed'.tr);
    }
    await getTags();
  }

  /// §4.5.5: insert first (blocked = false), then detect, then mark detected.
  /// If detection is cancelled or fails midway, inserted data stays
  /// blocked = false, equivalent to "not detected" — user data is never lost.
  Future<void> handleSaveTags(List<String> newTags) async {
    if (state.isBusy) {
      return;
    }
    if (newTags.isEmpty) {
      return;
    }

    /// Picker 只归一 namespace；统一 lowercase、去重并丢弃非法/含查询元字符的 key。
    List<String> canonicalTags = [];
    for (String raw in newTags) {
      String? canonical = LocalFavoriteTagKey.tryParse(raw)?.canonical;
      if (canonical != null && !canonicalTags.contains(canonical)) {
        canonicalTags.add(canonical);
      }
    }
    if (canonicalTags.isEmpty) {
      return;
    }

    state.detecting = true;
    state.detectCancelRequested = false;
    state.detectDone = 0;
    state.detectTotal = 0;
    updateSafely([bodyId]);

    try {
      /// step1: insert first, dedup by unique index. 插入错误必须在这里收口：
      /// 调用方不 await 本方法，漏出去会变成未处理异步异常。
      try {
        for (String tag in canonicalTags) {
          await LocalFavoriteTagDao.insertIfAbsent(tag);
        }
        await localFavoriteService.refreshFavoriteCache();
      } catch (e, s) {
        log.error('Save local favorite tags failed', e, s);
        await localFavoriteService.refreshFavoriteCache();
        toast('failed'.tr);
        return;
      }

      await _runDetection(canonicalTags);
    } finally {
      state.detecting = false;
      state.detectCancelRequested = false;
      updateSafely([bodyId]);
      await getTags();
    }
  }

  /// Shared save/redetect pipeline: progress, cooperative cancel, blocked flags and feedback.
  Future<void> _runDetection(List<String> tags) async {
    try {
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
      log.error('Detect banned tags failed', e);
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
    if (state.isBusy) {
      toast('localFavoriteDetecting'.tr);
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
      await _runDetection(tags);
    } finally {
      state.detecting = false;
      state.detectCancelRequested = false;
      updateSafely([bodyId]);
      await getTags();
    }
  }

  /// 导出本地关注标签为 JSON：移动端直接带 bytes 走系统保存对话框，
  /// 桌面端先选路径再写盘。用户取消（savedPath == null）不算失败。
  Future<void> handleExportTags() async {
    if (state.tags.isEmpty) {
      toast('localFavoriteEmpty'.tr);
      return;
    }

    String jsonStr = jsonEncode(
      state.tags
          .map(
            (t) => {
              'tag': t.tag,
              'blockedOnEhSite': t.blockedOnEhSite,
              'color': t.color,
            },
          )
          .toList(),
    );
    String fileName =
        'jhentai-local-favorite-tags-${DateFormat('yyyyMMddHHmmss').format(DateTime.now())}.json';

    try {
      if (GetPlatform.isMobile) {
        String? savedPath = await FilePicker.platform.saveFile(
          fileName: fileName,
          type: FileType.custom,
          allowedExtensions: ['json'],
          bytes: utf8.encode(jsonStr),
          lockParentWindow: true,
        );
        if (savedPath != null) {
          log.info('Export local favorite tags to $savedPath success');
          toast('success'.tr);
        }
      } else {
        String? savedPath = await FilePicker.platform.saveFile(
          fileName: fileName,
          type: FileType.custom,
          allowedExtensions: ['json'],
          lockParentWindow: true,
        );
        if (savedPath == null) {
          return;
        }
        await File(savedPath).writeAsString(jsonStr);
        log.info('Export local favorite tags to $savedPath success');
        toast('success'.tr);
      }
    } catch (e, s) {
      log.error('Export local favorite tags failed', e, s);
      toast('internalError'.tr);
    }
  }

  /// 导入本地关注标签：支持两种 JSON 结构 —— List<String>（每项
  /// 'namespace:key'）或 List<Map>（每项取 'tag'，可带 blockedOnEhSite /
  /// color）。非法条目跳过并计数；入库后刷新缓存与列表。
  Future<void> handleImportTags() async {
    if (state.isBusy) {
      toast('localFavoriteDetecting'.tr);
      return;
    }

    state.importing = true;
    updateSafely([bodyId]);
    int imported = 0;
    int duplicates = 0;
    int skipped = 0;

    try {
      FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
        allowCompression: false,
      );
      String? path = (result == null || result.files.isEmpty) ? null : result.files.first.path;
      if (path == null) {
        return;
      }

      String content = await File(path).readAsString();
      Object? decoded = jsonDecode(content);
      if (decoded is! List) {
        throw const FormatException('local favorite import expects a JSON list');
      }

      await appDb.transaction(() async {
        List<LocalFavoriteTagData> existingRows = await LocalFavoriteTagDao.selectAll();
        Map<String, List<String>> existingByKey = {};
        for (LocalFavoriteTagData row in existingRows) {
          String key = LocalFavoriteTagKey.tryParse(row.tag)?.canonical ?? row.tag.toLowerCase();
          existingByKey.putIfAbsent(key, () => []).add(row.tag);
        }
        for (Object? item in decoded) {
          String? rawTag;
          bool blocked = false;
          int? color;
          if (item is String) {
            rawTag = item;
          } else if (item is Map) {
            Object? tagValue = item['tag'];
            Object? blockedValue = item['blockedOnEhSite'];
            Object? colorValue = item['color'];
            if (tagValue is String && (blockedValue == null || blockedValue is bool) && (colorValue == null || (colorValue is int && colorValue >= 0 && colorValue <= 0xFFFFFFFF))) {
              rawTag = tagValue;
              blocked = blockedValue == true;
              color = colorValue as int?;
            }
          }

          String? tag = LocalFavoriteTagKey.tryParse(rawTag)?.canonical;
          if (tag == null) {
            skipped++;
            continue;
          }
          List<String> rows = existingByKey[tag] ?? [];
          if (rows.isNotEmpty) {
            duplicates++;
          } else {
            await LocalFavoriteTagDao.insertIfAbsent(tag);
            rows = [tag];
            existingByKey[tag] = rows;
            imported++;
          }
          /// 历史别名行（如 f:key）与规范行同一逻辑 tag：更新要落到所有命中的原始行，
          /// 否则 duplicates 会吞掉 blocked/color 更新。
          for (String rawRow in rows) {
            if (blocked || localFavoriteService.isBuiltinBanned(tag)) {
              await LocalFavoriteTagDao.updateBlockedFlag(rawRow, true);
            }
            if (color != null) {
              await LocalFavoriteTagDao.updateColor(rawRow, color);
            }
          }
        }
      });

      String summary = 'localFavoriteImportSummary'.trParams({
        'imported': '$imported',
        'duplicates': '$duplicates',
        'skipped': '$skipped',
      });
      toast(summary);
      log.info('Import local favorite tags finished: imported=$imported duplicates=$duplicates skipped=$skipped');
    } on FormatException catch (e, s) {
      log.error('Import local favorite tags invalid file', e, s);
      toast('failed'.tr);
    } catch (e, s) {
      log.error('Import local favorite tags failed', e, s);
      toast('internalError'.tr);
    } finally {
      /// 事务失败已整体回滚；仍刷新缓存和列表，确保内存不保留旧快照。
      await localFavoriteService.refreshFavoriteCache();
      await getTags();
      state.importing = false;
      updateSafely([bodyId]);
    }
  }
}
