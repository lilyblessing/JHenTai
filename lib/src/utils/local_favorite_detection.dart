/// Pure control flow for local-favorite banned-tag detection.
///
/// The network call is injected as [test]:
/// - true  = clean (non-empty search result)
/// - false = dirty (poisoned OR group, zero rows)
/// - null  = unknown (warning page / request failure) -> abort, keep confirmed
///
/// Kept free of Flutter, Dio, parser, logging and storage dependencies so the
/// recursion can be covered by plain Dart unit tests.
Future<List<String>> detectLocalFavoriteBannedTags({
  required List<String> tags,
  required bool Function(String tag) isBuiltinBanned,
  required bool hasExPermission,
  required Future<bool?> Function(List<String> tags) test,
  void Function(int done, int total)? onProgress,
  bool Function()? isCancelled,
}) async {
  Set<String> banned = {};
  List<String> remaining = [];
  for (String tag in tags) {
    if (isBuiltinBanned(tag)) {
      banned.add(tag);
    } else if (!remaining.contains(tag)) {
      remaining.add(tag);
    }
  }
  if (remaining.isEmpty || hasExPermission) {
    return banned.toList();
  }

  int done = 0;
  int total = tags.length * 2;

  Future<bool?> measuredTest(List<String> arr) async {
    bool? result = await test(arr);
    if (result != null) {
      done++;
      onProgress?.call(done, total);
    }
    return result;
  }

  bool cancelled() => isCancelled?.call() ?? false;

  Future<void> go(List<String> arr, {required bool knownDirty}) async {
    if (cancelled()) {
      throw const _DetectAborted();
    }

    if (!knownDirty) {
      bool? clean = await measuredTest(arr);
      if (clean == null) {
        throw const _DetectAborted();
      }
      if (clean) {
        return;
      }
    }

    if (arr.length <= 4) {
      for (String tag in arr) {
        if (cancelled()) {
          throw const _DetectAborted();
        }
        bool? clean = await measuredTest([tag]);
        if (clean == null) {
          throw const _DetectAborted();
        }
        if (!clean) {
          banned.add(tag);
        }
      }
      return;
    }

    int m = arr.length ~/ 2;
    List<String> left = arr.sublist(0, m);
    List<String> right = arr.sublist(m);

    bool? leftIsClean = await measuredTest(left);
    if (leftIsClean == null) {
      throw const _DetectAborted();
    }
    // Only a dirty left half needs to be subdivided; a clean one is skipped.
    if (!leftIsClean) {
      await go(left, knownDirty: true);
    }
    // Parent is dirty: if the left half is clean, the right half must be dirty.
    // If the left half is dirty, the right half is unknown and must be tested.
    await go(right, knownDirty: leftIsClean);
  }

  try {
    if (remaining.length <= 5) {
      for (String tag in remaining) {
        if (cancelled()) {
          return banned.toList();
        }
        bool? clean = await measuredTest([tag]);
        if (clean == null) {
          throw const _DetectAborted();
        }
        if (!clean) {
          banned.add(tag);
        }
      }
      return banned.toList();
    }

    bool? wholeIsClean = await measuredTest(remaining);
    if (wholeIsClean == null) {
      throw const _DetectAborted();
    }
    if (wholeIsClean) {
      return banned.toList();
    }
    await go(remaining, knownDirty: true);
    return banned.toList();
  } on _DetectAborted {
    // Fail-open: return only confirmed results, leave unknown tags unblocked.
    return banned.toList();
  }
}

class _DetectAborted {
  const _DetectAborted();
}
