import 'package:flutter/material.dart';

import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_tag.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';

class _ColorTracker {
  final LocalFavoriteService service;
  final Set<WeakReference<GalleryTag>> tracked = {};
  final Expando<bool> mark = Expando<bool>('localFavoriteColorTracked');
  bool listenerInstalled = false;
  int addsSincePrune = 0;

  _ColorTracker(this.service);

  void pruneDeadRefs() {
    tracked.removeWhere((ref) => ref.target == null);
    addsSincePrune = 0;
  }
}

final Map<LocalFavoriteService, _ColorTracker> _trackers = {};

_ColorTracker _trackerFor(LocalFavoriteService service) {
  return _trackers.putIfAbsent(service, () => _ColorTracker(service));
}

/// Weakly track tags that may become locally colored later (quick-follow).
/// Tags already colored by server watched are owned by native styling and skipped.
/// Expando de-duplicates the same live object without keeping it alive; pruning is
/// amortised instead of scanning the whole set for every tag.
void _track(GalleryTag tag, _ColorTracker tracker) {
  if (!tag.localFavoriteColor && (tag.color != null || tag.backgroundColor != null)) {
    return;
  }
  if (tracker.mark[tag] == true) {
    return;
  }
  tracker.mark[tag] = true;
  tracker.tracked.add(WeakReference(tag));
  tracker.addsSincePrune++;
  if (tracker.addsSincePrune >= 64) {
    tracker.pruneDeadRefs();
  }
  if (!tracker.listenerInstalled) {
    tracker.listenerInstalled = true;
    tracker.service.addFavoriteChangeListener(
      () => refreshLocalFavoriteColorState(service: tracker.service),
      priority: true,
    );
  }
}

/// Recompute only colors owned by local favorites; server watched colors stay put.
void _applyColor(GalleryTag tag, LocalFavoriteService service) {
  if (!tag.localFavoriteColor && (tag.color != null || tag.backgroundColor != null)) {
    return;
  }

  if (!service.isFavorite(tag.tagData)) {
    if (tag.localFavoriteColor) {
      tag.color = null;
      tag.backgroundColor = null;
      tag.localFavoriteColor = false;
    }
    return;
  }

  String storedTag = '${tag.tagData.namespace}:${tag.tagData.key}';
  int? custom = service.colorOf(storedTag);
  Color backGroundColor = custom != null ? Color(custom) : UIConfig.ehWatchedTagDefaultBackGroundColor;
  tag.backgroundColor = backGroundColor;
  tag.color = ThemeData.estimateBrightnessForColor(backGroundColor) == Brightness.light
      ? const Color.fromRGBO(9, 9, 9, 1)
      : const Color(0xFFF1F1F1);
  tag.localFavoriteColor = true;
}

/// Local favorite add / color edit / delete triggers this through the service.
/// [service] defaults to the production global singleton; tests can pass an
/// isolated service whose storage/cache changes they control.
void refreshLocalFavoriteColorState({LocalFavoriteService? service}) {
  final _ColorTracker tracker = _trackerFor(service ?? localFavoriteService);
  tracker.pruneDeadRefs();
  for (WeakReference<GalleryTag> ref in tracker.tracked.toList()) {
    GalleryTag? tag = ref.target;
    if (tag == null) {
      tracker.tracked.remove(ref);
    } else {
      _applyColor(tag, tracker.service);
    }
  }
}

/// 给一批画廊的所有 tag 染色（本地关注命中者）。
void addColor2LocalFavoriteTags(List<Gallery> galleries, {LocalFavoriteService? service}) {
  final LocalFavoriteService resolved = service ?? localFavoriteService;
  final _ColorTracker tracker = _trackerFor(resolved);
  for (Gallery gallery in galleries) {
    gallery.tags.forEach((_, List<GalleryTag> tags) {
      for (GalleryTag tag in tags) {
        _track(tag, tracker);
        _applyColor(tag, resolved);
      }
    });
  }
}

/// 单个 tag 染色（详情页 / 看图页用）。
void addColor2LocalFavoriteTag(GalleryTag tag, {LocalFavoriteService? service}) {
  final LocalFavoriteService resolved = service ?? localFavoriteService;
  final _ColorTracker tracker = _trackerFor(resolved);
  _track(tag, tracker);
  _applyColor(tag, resolved);
}
