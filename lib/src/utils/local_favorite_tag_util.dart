import 'package:flutter/material.dart';

import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';

/// 给一批画廊的所有 tag 染色（本地关注命中者）。
///
/// 视觉与原生服务端关注标签一致：背景色统一用
/// [UIConfig.ehWatchedTagDefaultBackGroundColor]，前景色沿用
/// `_addColor2WatchedTags`（details_page_logic.dart:1281）同一套亮度判断逻辑。
///
/// 幂等：已有颜色的 tag 不动 —— 与 `_addColor2WatchedTags` 的
/// `if (tag.color != null || tag.backgroundColor != null) continue;` 语义一致，
/// 服务端已有颜色（先染的原生关注 / 隐藏 tag）不会被覆盖。
void addColor2LocalFavoriteTags(List<Gallery> galleries) {
  for (Gallery gallery in galleries) {
    gallery.tags.forEach((_, List<GalleryTag> tags) {
      for (GalleryTag tag in tags) {
        addColor2LocalFavoriteTag(tag);
      }
    });
  }
}

/// 单个 tag 染色（详情页 / 看图页用）。
void addColor2LocalFavoriteTag(GalleryTag tag) {
  if (tag.color != null || tag.backgroundColor != null) {
    return;
  }

  if (!localFavoriteService.isFavorite(tag.tagData)) {
    return;
  }

  /// 逐 tag 自定义色优先（管理页可配），否则用与原生关注一致的默认色。
  String storedTag =
      '${tag.tagData.namespace}:${tag.tagData.key}';
  int? custom = localFavoriteService.colorOf(storedTag);
  Color backGroundColor =
      custom != null ? Color(custom) : UIConfig.ehWatchedTagDefaultBackGroundColor;
  tag.backgroundColor = backGroundColor;
  tag.color = ThemeData.estimateBrightnessForColor(backGroundColor) == Brightness.light
      ? const Color.fromRGBO(9, 9, 9, 1)
      : const Color(0xFFF1F1F1);
}
