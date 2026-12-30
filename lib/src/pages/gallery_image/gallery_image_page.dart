import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/pages/gallery_image/gallery_image_page_logic.dart';
import 'package:jhentai/src/pages/gallery_image/gallery_image_page_state.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

class GalleryImagePage extends StatelessWidget {
  late final GalleryImagePageLogic logic;
  late final GalleryImagePageState state;

  GalleryImagePage({super.key, GalleryImagePageLogic? injectedLogic}) {
    logic = Get.put(injectedLogic ?? GalleryImagePageLogic());
    state = logic.state;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(),
      body: () {
        return GetBuilder<GalleryImagePageLogic>(builder: (_) {
          return LoadingStateIndicator(
            loadingState: state.loadingState,
            errorTapCallback: logic.getPageInfoAndRedirect,
          );
        });
      }(),
    );
  }
}
