import 'package:flutter/material.dart';

import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';

final Set<WeakReference<GalleryTag>> _trackedGalleryTags = {};
bool _listenerInstalled = false;

/// Weakly track tags that passed through local coloring. A favorite may be
/// added later through quick-follow, so unfiltered tags must also be tracked.
void _track(GalleryTag tag) {
  _trackedGalleryTags.removeWhere((ref) => ref.target == null);
  _trackedGalleryTags.add(WeakReference(tag));
  if (!_listenerInstalled) {
    _listenerInstalled = true;
    localFavoriteService.addFavoriteChangeListener(refreshLocalFavoriteColorState);
  }
}

/// Recompute only colors owned by local favorites; server watched colors stay put.
void _applyColor(GalleryTag tag) {
  if (!tag.localFavoriteColor && (tag.color != null || tag.backgroundColor != null)) {
    return;
  }

  if (!localFavoriteService.isFavorite(tag.tagData)) {
    if (tag.localFavoriteColor) {
      tag.color = null;
      tag.backgroundColor = null;
      tag.localFavoriteColor = false;
    }
    return;
  }

  String storedTag = '${tag.tagData.namespace}:${tag.tagData.key}';
  int? custom = localFavoriteService.colorOf(storedTag);
  Color backGroundColor =
      custom != null ? Color(custom) : UIConfig.ehWatchedTagDefaultBackGroundColor;
  tag.backgroundColor = backGroundColor;
  tag.color = ThemeData.estimateBrightnessForColor(backGroundColor) == Brightness.light
      ? const Color.fromRGBO(9, 9, 9, 1)
      : const Color(0xFFF1F1F1);
  tag.localFavoriteColor = true;
}

/// Local favorite add / color edit / delete triggers this through the service.
void refreshLocalFavoriteColorState() {
  for (WeakReference<GalleryTag> ref in _trackedGalleryTags.toList()) {
    GalleryTag? tag = ref.target;
    if (tag == null) {
      _trackedGalleryTags.remove(ref);
    } else {
      _applyColor(tag);
    }
  }
}

/// 给一批画廊的所有 tag 染色（本地关注命中者）。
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
  _track(tag);
  _applyColor(tag);
}
