import '../../model/search_config.dart';
import '../../routes/routes.dart';
import '../base/base_page_state.dart';

class LocalFavoritePageState extends BasePageState {
  @override
  String get route => Routes.localFavorite;

  /// true: DB has no record at all (user hasn't configured favorite tags)
  /// false: records exist, but none of them is searchable on current site
  /// (all excluded by blockedOnEhSite, see design doc §4.3.3b)
  bool noConfiguredTag = true;
}
