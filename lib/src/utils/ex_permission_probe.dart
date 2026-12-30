/// Result of actively checking whether the current EX cookies still work.
enum ExPermissionStatus { granted, denied, unknown }

/// Classify a raw https://exhentai.org/ homepage response.
///
/// - Empty body / sad-panda / explicit login page => [denied].
/// - A normal EX gallery/front-page document containing EX gallery links =>
///   [granted].
/// - Cloudflare challenge, unrecognized HTML, non-200 or transport failure =>
///   [unknown]. Unknown must never be turned into blockedOnEhSite=true.
///
/// Keep this pure so captured fixtures can be added to unit tests without
/// touching network or real credentials.
ExPermissionStatus classifyExHomepageResponse(String? body) {
  if (body == null) {
    return ExPermissionStatus.unknown;
  }
  String html = body.trim();
  if (html.isEmpty) {
    return ExPermissionStatus.denied;
  }
  String lower = html.toLowerCase();
  if (lower.contains('just a moment') ||
      lower.contains('cf-browser-verification') ||
      lower.contains('cf-challenge') ||
      lower.contains('attention required')) {
    return ExPermissionStatus.unknown;
  }
  if (lower.contains('sad panda') ||
      lower.contains('you are not logged in') ||
      lower.contains('act=login')) {
    return ExPermissionStatus.denied;
  }
  /// Normal EX front page links to galleries like https://exhentai.org/g/<gid>/<token>/.
  final RegExp galleryLink = RegExp(r'(?:https?://exhentai\.org)?/g/[0-9]+/[0-9a-z]+');
  if (galleryLink.hasMatch(lower)) {
    return ExPermissionStatus.granted;
  }
  return ExPermissionStatus.unknown;
}
