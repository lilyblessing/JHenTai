import 'package:flutter/material.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

class ManageLocalFavoritePageState {
  static const String bodyId = 'bodyId';

  List<LocalFavoriteTagData> tags = [];

  /// AppBar 搜索态（对齐 tag_sets_page 的 enterSearchMode / exitSearchMode）
  bool searchMode = false;
  final TextEditingController searchController = TextEditingController();
  String searchKeyword = '';

  /// 搜索/标题区各自的刷新 id
  static const String searchId = 'localFavoriteSearchId';
  static const String titleId = 'localFavoriteTitleId';

  /// v2: resolved translations keyed by the stored 'namespace:key' string,
  /// null when the tag has no translation record.
  Map<String, TagData?> translations = {};

  LoadingState loadingState = LoadingState.idle;

  /// ban-word detection in flight (§4.5.5 in-flight guard)
  bool detecting = false;

  /// JSON import in flight — separate banner/cancellation semantics.
  bool importing = false;

  bool get isBusy => detecting || importing;

  /// cooperative cancel flag, checked per request round via isCancelled
  bool detectCancelRequested = false;

  int detectDone = 0;
  int detectTotal = 0;
}
