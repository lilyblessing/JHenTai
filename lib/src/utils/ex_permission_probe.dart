/// Result of actively checking whether the current EX cookies still work.
enum ExPermissionStatus { granted, denied, unknown }

/// Combine HTTP status with body classification. EX uses 302 redirects to the
/// forums remoteapi / `?poni=no` loop when igneous is absent or expired; that is
/// a definite denied signal. Other non-200 statuses stay unknown/transient.
ExPermissionStatus classifyExAccountResponse({required int statusCode, String? body}) {
  if (statusCode >= 300 && statusCode < 400) {
    return ExPermissionStatus.denied;
  }
  if (statusCode != 200) {
    return ExPermissionStatus.unknown;
  }
  return classifyExAccountPageResponse(body);
}

/// Classify a raw https://exhentai.org/uconfig.php account-settings response.
///
/// The account settings page is a logged-in-only resource: it is more stable
/// and semantically direct than the front page (which can change its gallery
/// markup or be empty for other reasons). Existing EHSpiderParser's settings
/// parser relies on both `.optouter` blocks and `#profile_form`.
///
/// - Empty body / sad-panda / explicit login page => [denied].
/// - Normal account settings page with profile form and option blocks => [granted].
/// - Cloudflare challenge, unrecognized HTML, non-200 or transport failure =>
///   [unknown]. Unknown must never be turned into blockedOnEhSite=true.
///
/// Keep this pure so captured fixtures can be added to unit tests without
/// touching network or real credentials.
ExPermissionStatus classifyExAccountPageResponse(String? body) {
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
  /// Require both structural anchors used by the existing settings parser.
  bool hasProfileForm = RegExp(r'''id\s*=\s*["']profile_form["']''').hasMatch(lower);
  bool hasOptionBlocks = RegExp(r'''class\s*=\s*["'][^"']*\boptouter\b''').hasMatch(lower);
  if (hasProfileForm && hasOptionBlocks) {
    return ExPermissionStatus.granted;
  }
  return ExPermissionStatus.unknown;
}
