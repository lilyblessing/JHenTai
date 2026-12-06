import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

class ManageLocalFavoritePageState {
  static const String bodyId = 'bodyId';

  List<LocalFavoriteTagData> tags = [];

  /// v2: resolved translations keyed by the stored 'namespace:key' string,
  /// null when the tag has no translation record.
  Map<String, TagData?> translations = {};

  LoadingState loadingState = LoadingState.idle;

  /// ban-word detection in flight (§4.5.5 in-flight guard)
  bool detecting = false;

  /// cooperative cancel flag, checked per request round via isCancelled
  bool detectCancelRequested = false;

  int detectDone = 0;
  int detectTotal = 0;
}
