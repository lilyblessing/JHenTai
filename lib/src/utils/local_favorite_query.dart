/// Combine a local favorite OR batch with the user's watched-page search keyword.
///
/// EH search syntax is space-AND by default; local OR terms are prefixed with
/// '~'. The user keyword (e.g. language:"japanese$" or -"COMIC BAVEL") must be
/// appended as an AND constraint instead of replacing the local OR group.
String combineLocalFavoriteSearchKeyword(String localOrKeyword, String? userKeyword) {
  final String trimmed = (userKeyword ?? '').trim();
  if (trimmed.isEmpty) {
    return localOrKeyword;
  }
  return '$localOrKeyword $trimmed';
}
