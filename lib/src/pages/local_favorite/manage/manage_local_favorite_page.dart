import 'package:flutter/cupertino.dart';
// ScrollCacheExtent lives in flutter/rendering (see tag_sets_page.dart:1).
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/enum/eh_namespace.dart';
import 'package:jhentai/src/model/eh_raw_tag.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/service/tag_translation_service.dart';
import 'package:jhentai/src/utils/eh_spider_parser.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/utils/uuid_util.dart';
import 'package:jhentai/src/widget/eh_alert_dialog.dart';
import 'package:jhentai/src/widget/eh_tag_edit_dialog.dart';
import 'package:jhentai/src/widget/eh_search_config_dialog.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';
import 'package:throttling/throttling.dart';

import 'manage_local_favorite_page_logic.dart';
import 'manage_local_favorite_page_state.dart';

class ManageLocalFavoritePage extends StatelessWidget {
  final String tag = newUUID();

  ManageLocalFavoritePage({super.key, ManageLocalFavoritePageLogic? injectedLogic}) {
    /// unique tag + non-permanent: each route entry gets a fresh logic and
    /// onInit reruns, stale instances are cleaned by route removal
    logic = Get.put<ManageLocalFavoritePageLogic>(
      injectedLogic ?? ManageLocalFavoritePageLogic(),
      tag: tag,
    );
    state = Get.find<ManageLocalFavoritePageLogic>(tag: tag).state;
  }

  @override
  late final ManageLocalFavoritePageLogic logic;

  @override
  late final ManageLocalFavoritePageState state;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: UIConfig.backGroundColor(context),
      appBar: AppBar(
        centerTitle: true,
        /// 搜索态与标题切换，照 tag_sets_page.dart:31-49 的同款写法
        title: GetBuilder<ManageLocalFavoritePageLogic>(
          id: ManageLocalFavoritePageState.titleId,
          global: false,
          init: logic,
          builder: (_) => state.searchMode
              ? TextField(
                  controller: state.searchController,
                  autofocus: true,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'search'.tr,
                    prefixIcon: const Icon(Icons.search, size: 20),
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onChanged: logic.updateSearchKeyword,
                )
              : Text('localFavoriteManage'.tr),
        ),
        actions: [
          GetBuilder<ManageLocalFavoritePageLogic>(
            id: ManageLocalFavoritePageState.searchId,
            global: false,
            init: logic,
            builder: (_) => IconButton(
              tooltip: state.searchMode ? 'cancel'.tr : 'search'.tr,
              icon: Icon(state.searchMode ? Icons.close : Icons.search),
              onPressed: state.searchMode ? logic.exitSearchMode : logic.enterSearchMode,
            ),
          ),
          GetBuilder<ManageLocalFavoritePageLogic>(
            id: ManageLocalFavoritePageState.bodyId,
            global: false,
            init: logic,
            builder: (_) => IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'localFavoriteRedetect'.tr,
              onPressed: state.isBusy ? null : logic.handleRedetectAll,
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            itemBuilder: (_) => [
              PopupMenuItem<String>(
                value: 'export',
                enabled: !state.isBusy,
                child: Text('localFavoriteExportTags'.tr),
              ),
              PopupMenuItem<String>(
                value: 'import',
                enabled: !state.isBusy,
                child: Text('localFavoriteImportTags'.tr),
              ),
            ],
            onSelected: (String value) {
              if (value == 'export') {
                logic.handleExportTags();
              } else if (value == 'import') {
                logic.handleImportTags();
              }
            },
          ),
        ],
      ),
      body: _buildBody(context),
      floatingActionButton: GetBuilder<ManageLocalFavoritePageLogic>(
        id: ManageLocalFavoritePageState.bodyId,
        global: false,
        init: logic,
        builder: (_) => FloatingActionButton(
          tooltip: 'localFavoriteAddTag'.tr,
          child: const Icon(Icons.add),
          onPressed: state.isBusy ? null : () => _showAddTagBottomSheet(context),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    /// 🔴 必须传 `init: logic`：本 logic 是用 **tag** 注册的（见构造函数里的
    /// `Get.put(..., tag: tag)`），GetBuilder 不带 init 时会 `Get.find<T>()`（无 tag）
    /// 找不到实例 → builder 直接不执行，页面主体一片空白且后续 updateSafely 不刷新。
    /// 先例：search_page_mobile_v2.dart:34-36、v1 的 local_favorite_page.dart:51-54。
    return GetBuilder<ManageLocalFavoritePageLogic>(
      id: logic.bodyId,
      global: false,
      init: logic,
      builder: (_) {
        Widget list = state.loadingState == LoadingState.noData
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'localFavoriteEmpty'.tr,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'localFavoriteAddTag'.tr,
                      style: TextStyle(
                        fontSize: 12,
                        color: UIConfig.galleryCardTextColor(context),
                      ),
                    ),
                  ],
                ),
              )
            : state.loadingState == LoadingState.error
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('failed'.tr),
                    IconButton(
                      tooltip: 'refresh'.tr,
                      icon: const Icon(Icons.refresh),
                      onPressed: logic.getTags,
                    ),
                  ],
                ),
              )
            : state.loadingState == LoadingState.success && logic.filteredTags.isEmpty
            ? Center(child: Text('noData'.tr))
            : state.loadingState == LoadingState.success
            ? ListView.builder(
                scrollCacheExtent: ScrollCacheExtent.pixels(3000),
                padding: const EdgeInsets.only(bottom: 80),
                itemCount: logic.filteredTags.length,
                itemBuilder: (_, int index) =>
                    _buildTagItem(context, logic.filteredTags[index]),
              )
            : Center(child: UIConfig.loadingAnimation(context));

        if (state.detecting || state.importing) {
          return Column(
            children: [
              _buildDetectBanner(context),
              Expanded(child: list),
            ],
          );
        }

        return SafeArea(child: list);
      },
    );
  }

  Widget _buildDetectBanner(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const SizedBox(
            width: 16,
            height: 16,
            child: CupertinoActivityIndicator(radius: 8),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  state.importing ? 'localFavoriteImportTags'.tr : 'localFavoriteDetecting'.tr,
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 4),
                if (!state.importing)
                  /// 检测会按内置词/EX 权限/分批策略跳过或扩缩探测，服务端真实
                  /// 请求数事先不可知；用不定进度，避免分母失真造成卡在 90% 等。
                  const LinearProgressIndicator(),
              ],
            ),
          ),
          if (state.detecting) ...[
            const SizedBox(width: 12),
            IconButton(
              icon: Icon(
                Icons.cancel,
                size: 20,
                color: UIConfig.primaryColor(context),
              ),
              tooltip: 'cancel'.tr,
              onPressed: () => logic.cancelDetect(),
            ),
          ],
        ],
      ),
    );
  }

  /// v2: ListTile list styled after tag_sets_page.dart `_Tag` (:271-309):
  /// leading colored icon, translated `namespace:key` title with the original
  /// key as subtitle, trailing delete action.
  Widget _buildTagItem(BuildContext context, LocalFavoriteTagData tagData) {
    TagData? translation = state.translations[tagData.tag];
    bool translated = translation?.translatedNamespace != null;

    return ListTile(
      dense: true,
      leading: Icon(
        tagData.blockedOnEhSite ? Icons.visibility_off : Icons.favorite,
        color: tagData.blockedOnEhSite
            ? UIConfig.ehHiddenTagDefaultBackGroundColor
            : UIConfig.ehWatchedTagDefaultBackGroundColor,
      ),
      title: Text(
        translated
            ? '${translation!.translatedNamespace}:${translation.tagName ?? translation.key}'
            : tagData.tag,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: translated || tagData.blockedOnEhSite
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (translated) Text(tagData.tag, maxLines: 1, overflow: TextOverflow.ellipsis),
                if (tagData.blockedOnEhSite)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        border: Border.all(color: Colors.redAccent),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        'localFavoriteBlockedTag'.tr,
                        style: const TextStyle(fontSize: 11, color: Colors.redAccent),
                      ),
                    ),
                  ),
              ],
            )
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: Icon(
              Icons.palette_outlined,
              size: 20,
              color: tagData.color == null ? null : Color(tagData.color!),
            ),
            tooltip: 'localFavoriteTagColor'.tr,
            onPressed: () => _pickTagColor(context, tagData),
          ),
          IconButton(
            tooltip: 'delete'.tr,
            icon: const Icon(Icons.delete, size: 20),
            onPressed: () => logic.handleDeleteTag(tagData.tag),
          ),
        ],
      ),
    );
  }

  /// 逐 tag 改高亮色，照 tag_sets_page.dart:93-110 的取色写法：
  /// 返回 null = 用户取消；返回 'default' = 恢复默认色；返回 Color = 自定义色。
  Future<void> _pickTagColor(BuildContext context, LocalFavoriteTagData tagData) async {
    Color current = tagData.color == null
        ? UIConfig.ehWatchedTagDefaultBackGroundColor
        : Color(tagData.color!);

    dynamic result = await showDialog(
      context: context,
      builder: (context) => EHTagColorSettingDialog(initialColor: current),
    );

    if (result == null) {
      return;
    }
    if (result == 'default') {
      await logic.handleUpdateColor(tagData.tag, null);
      return;
    }
    if (result is Color) {
      await logic.handleUpdateColor(tagData.tag, result.toARGB32());
    }
  }

  Future<void> _showAddTagBottomSheet(BuildContext context) async {
    List<String>? newTags = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const _AddTagBottomSheet(),
    );

    if (newTags != null && newTags.isNotEmpty) {
      logic.handleSaveTags(newTags);
    }
  }
}

/// §4.6: lightweight tag picker bottom sheet.
/// Free text is used for searching suggestions ONLY — tags enter the DB
/// exclusively by tapping a suggestion in the dropdown list.
class _AddTagBottomSheet extends StatefulWidget {
  const _AddTagBottomSheet({Key? key}) : super(key: key);

  @override
  State<_AddTagBottomSheet> createState() => _AddTagBottomSheetState();
}

class _AddTagBottomSheetState extends State<_AddTagBottomSheet> {
  final TextEditingController textController = TextEditingController();
  final ScrollController scrollController = ScrollController();
  final FocusNode focusNode = FocusNode();
  final Debouncing debouncing = Debouncing(
    duration: const Duration(milliseconds: 300),
  );

  List<TagAutoCompletionMatch> suggestions = [];
  LoadingState searchLoadingState = LoadingState.idle;
  List<String> selectedTags = [];
  int _searchGeneration = 0;

  @override
  void dispose() {
    textController.dispose();
    scrollController.dispose();
    focusNode.dispose();
    debouncing.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SizedBox(
        height: 480,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Text(
                'localFavoriteAddTag'.tr,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: TextField(
                controller: textController,
                focusNode: focusNode,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => searchTags(),
                onChanged: (_) => waitAndSearchTags(),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'addTagHint'.tr,
                  contentPadding: EdgeInsets.zero,
                  prefixIcon: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      child: const Icon(Icons.search),
                      onTap: waitAndSearchTags,
                    ),
                  ),
                ),
              ),
            ),
            Expanded(child: _buildSuggestions(context)),
            if (selectedTags.isNotEmpty) _buildSelectedTags(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text('cancel'.tr),
                  ),
                  TextButton(
                    onPressed: selectedTags.isEmpty
                        ? null
                        : () => Navigator.of(context).pop(selectedTags),
                    child: Text('OK'.tr),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSuggestions(BuildContext context) {
    switch (searchLoadingState) {
      case LoadingState.loading:
        return const Center(child: CupertinoActivityIndicator());
      case LoadingState.error:
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('failed'.tr),
              IconButton(
                tooltip: 'refresh'.tr,
                icon: const Icon(Icons.refresh),
                onPressed: searchTags,
              ),
            ],
          ),
        );
      case LoadingState.noData:
        return Center(child: Text('noData'.tr));
      case LoadingState.idle:
      case LoadingState.noMore:
      case LoadingState.success:
        return SearchSuggestionList(
          currentKeyword: textController.text.trim(),
          suggestions: suggestions,
          onTapSuggestion: _handleTapSuggestion,
          scrollController: scrollController,
        );
    }
  }

  Widget _buildSelectedTags() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: selectedTags
            .map(
              (tag) => Chip(
                label: Text(tag, style: const TextStyle(fontSize: 12)),
                onDeleted: () => setState(() => selectedTags.remove(tag)),
              ),
            )
            .toList(),
      ),
    );
  }

  /// search only if there's no timer active (300ms)
  void waitAndSearchTags() {
    if (textController.text.trim().isEmpty) {
      _searchGeneration++;
      setState(() {
        suggestions = [];
        searchLoadingState = LoadingState.idle;
      });
      return;
    }
    debouncing.debounce(searchTags);
  }

  Future<void> searchTags() async {
    String keyword = textController.text.trim();
    if (keyword.isEmpty) {
      return;
    }
    final int generation = ++_searchGeneration;

    log.info('Search local favorite tag suggestions: $keyword');

    setState(() => searchLoadingState = LoadingState.loading);

    List<TagAutoCompletionMatch> next = [];
    try {
      /// §4.6.2 two-stage fallback: translation database first, EH api second
      if (tagTranslationService.isReady) {
        next = await tagTranslationService.searchTags(keyword, limit: 100);
      } else {
        List<EHRawTag> tags = await ehRequest.requestTagSuggestion(
          keyword,
          EHSpiderParser.tagSuggestion2TagList,
        );
        next = tags
            .map(
              (t) => (
                searchText: keyword,
                matchStart: 0,
                matchEnd: keyword.length,
                tagData: TagData(namespace: t.namespace, key: t.key),
                operator: null,
                score: 0.0,
                namespaceMatch: t.namespace.contains(keyword)
                    ? (
                        start: t.namespace.indexOf(keyword),
                        end: t.namespace.indexOf(keyword) + keyword.length,
                      )
                    : null,
                translatedNamespaceMatch: null,
                keyMatch: t.key.contains(keyword)
                    ? (
                        start: t.key.indexOf(keyword),
                        end: t.key.indexOf(keyword) + keyword.length,
                      )
                    : null,
                tagNameMatch: null,
              ),
            )
            .toList();
      }
    } catch (e) {
      log.error('Request tag suggestion failed', e);
      if (mounted && generation == _searchGeneration) {
        setState(() {
          suggestions = [];
          searchLoadingState = LoadingState.error;
        });
      }
      return;
    }

    /// 晚到的旧请求不能覆盖新关键字结果，也不能在清空输入后回填候选。
    if (!mounted || generation != _searchGeneration || keyword != textController.text.trim()) {
      return;
    }
    setState(() {
      suggestions = next;
      searchLoadingState = next.isEmpty ? LoadingState.noData : LoadingState.success;
    });
  }

  /// §4.6.3: only suggestions with a valid namespace may enter the DB,
  /// otherwise buildSearchKeyword would throw RangeError on 'namespace:key'.indexOf(':') == -1
  void _handleTapSuggestion(TagData tagData) {
    if (tagData.namespace.isEmpty) {
      toast('localFavoriteNamespaceInvalid'.tr);
      return;
    }

    EHNamespace? namespace = EHNamespace.findNameSpaceFromDescOrAbbr(
      tagData.namespace,
    );
    if (namespace == null) {
      toast('localFavoriteNamespaceInvalid'.tr);
      return;
    }

    String tag = '${namespace.desc}:${tagData.key}';
    if (selectedTags.contains(tag)) {
      return;
    }

    setState(() => selectedTags.add(tag));
  }
}
