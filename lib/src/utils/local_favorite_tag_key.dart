import '../enum/eh_namespace.dart';

/// Canonical local-favorite tag identity: `namespace.desc:key`.
///
/// One parser/formatter is shared by storage, lookups, quick-follow updates,
/// import and the OR-search keyword builder. Rules:
/// - namespace is one of [EHNamespace], accepted by desc or abbreviation;
/// - key is trimmed and lower-cased (EH tag keys are case-insensitive);
/// - empty keys and characters that can break the quoted OR search syntax
///   (double quote, dollar, backslash, control chars) are rejected.
class LocalFavoriteTagKey {
  final String namespace;
  final String key;

  const LocalFavoriteTagKey(this.namespace, this.key);

  String get canonical => '$namespace:$key';

  String get searchTerm => '~$namespace:"$key\$"';

  static final RegExp _forbidden = RegExp(r'["$\\\x00-\x1F\x7F]');

  /// Returns null when [raw] is not a valid namespace:key tag.
  static LocalFavoriteTagKey? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    String value = raw.trim();
    int i = value.indexOf(':');
    if (i <= 0 || i >= value.length - 1) {
      return null;
    }
    String rawNamespace = value.substring(0, i).trim().toLowerCase();
    EHNamespace? namespace = EHNamespace.findNameSpaceFromDescOrAbbr(rawNamespace);
    if (namespace == null) {
      return null;
    }
    String key = value.substring(i + 1).trim().toLowerCase();
    if (key.isEmpty || _forbidden.hasMatch(key)) {
      return null;
    }
    return LocalFavoriteTagKey(namespace.desc, key);
  }

  /// Canonicalize a tag-data namespace/key pair.
  static LocalFavoriteTagKey? fromParts(String namespace, String key) {
    return tryParse('$namespace:$key');
  }

  @override
  bool operator ==(Object other) =>
      other is LocalFavoriteTagKey && other.namespace == namespace && other.key == key;

  @override
  int get hashCode => Object.hash(namespace, key);

  @override
  String toString() => canonical;
}
