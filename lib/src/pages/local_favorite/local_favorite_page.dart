import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/routes/routes.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:jhentai/src/utils/uuid_util.dart';

import '../../widget/loading_state_indicator.dart';
import '../base/base_page.dart';
import 'local_favorite_page_logic.dart';
import 'local_favorite_page_state.dart';

class LocalFavoritePage extends BasePage {
  final String tag = newUUID();

  LocalFavoritePage({
    Key? key,
    bool showMenuButton = false,
    bool showTitle = true,
    String? name,
  }) : super(
         key: key,
         showMenuButton: showMenuButton,
         showTitle: showTitle,

         /// otherwise a standalone route page has no appBar and no back button (base_page.dart:55)
         showScroll2TopButton: true,
         name: name ?? 'localFavorite'.tr,
       ) {
    /// Get.put with tag, NOT permanent:true (search_page_mobile_v2.dart:22 pattern,
    /// permanent keeps a stale instance and onInit won't rerun).
    /// Assigned once in constructor body, do NOT Get.put inside a getter —
    /// every access would construct a new logic object.
    logic = Get.put<LocalFavoritePageLogic>(LocalFavoritePageLogic(), tag: tag);
    state = logic.state;
  }

  @override
  late final LocalFavoritePageLogic logic;

  @override
  late final LocalFavoritePageState state;

  /// §4.3.3b: distinguish "no tag configured" from "tags exist but all
  /// unsearchable on EH site"; both jump to manage page.
  /// Empty/error tap callbacks fall back to loadMore, which is short-circuited
  /// by getGalleryPage when keyword is empty.
  @override
  Widget buildCenterStatusIndicator() {
    return Center(
      child: GetBuilder<LocalFavoritePageLogic>(
        id: logic.loadingStateId,
        global: false,
        init: logic,
        builder: (_) => LoadingStateIndicator(
          loadingState: state.loadingState,
          errorTapCallback: () {
            log.info('CenterStatusIndicator errorTapCallback => loadMore');
            logic.loadMore();
          },
          noDataTapCallback: () {
            log.info('CenterStatusIndicator noDataTapCallback => loadMore');
            logic.loadMore();
          },
          noDataWidget: Builder(
            builder: (context) => _buildNoDataWidget(context),
          ),
        ),
      ),
    );
  }

  Widget _buildNoDataWidget(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          (state.noConfiguredTag
                  ? 'localFavoriteEmpty'
                  : 'localFavoriteAllBlocked')
              .tr,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: UIConfig.loadingStateIndicatorButtonColor(context),
          ),
        ),
        TextButton(
          onPressed: () => toRoute(Routes.localFavoriteManage),
          child: Text('localFavoriteGoManage'.tr),
        ),
      ],
    );
  }
}
