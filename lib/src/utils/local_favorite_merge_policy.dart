/// Pure, Flutter-free state for one local tag batch in the watched merge.
///
/// [nextGid] is the per-batch server cursor; [buffer] holds fetched items not yet
/// emitted; [exhausted] means no further page will be fetched for this batch.
class LocalMergeStreamState<T> {
  final int index;
  String? nextGid;
  bool exhausted;
  final List<T> buffer;

  LocalMergeStreamState(this.index)
      : exhausted = false,
        buffer = [];
}

enum MergeStepKind { picked, skipped, empty }

/// Result of one [PublishTimeMergePolicy.takeNext] step.
/// - [MergeStepKind.picked]: a new item was removed from its stream and added to pageGids.
/// - [MergeStepKind.skipped]: one head was consumed (duplicate or invalid time);
///   the caller should refill/continue before selecting again.
/// - [MergeStepKind.empty]: no valid head remains.
class MergeStep<T> {
  final MergeStepKind kind;
  final T? item;
  final int? localStreamIndex;
  final String? reason;

  const MergeStep._(this.kind, {this.item, this.localStreamIndex, this.reason});

  const MergeStep.picked(T item, {int? localStreamIndex})
      : this._(MergeStepKind.picked, item: item, localStreamIndex: localStreamIndex);

  const MergeStep.skipped({int? localStreamIndex, String? reason})
      : this._(MergeStepKind.skipped, localStreamIndex: localStreamIndex, reason: reason);

  const MergeStep.empty() : this._(MergeStepKind.empty);
}

/// Pure strict publish-time K-way merge policy.
///
/// Contract:
/// - watched is the first candidate; local batches follow in ascending index;
/// - a candidate replaces the current pick only when strictly newer, so ties
///   prefer watched, then the lower local batch index;
/// - invalid publishTime entries are rejected explicitly (never epoch fallback);
/// - duplicate gids already in [emittedGids] or already picked into [pageGids]
///   are consumed and reported as [MergeStepKind.skipped] (never emitted twice);
/// - the policy only chooses from known heads; network/budget orchestration is
///   the caller's responsibility.
class PublishTimeMergePolicy<T> {
  static final RegExp _canonicalPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2})$');
  static final RegExp _isoPattern = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,6}))?)?(?:Z|[+-]\d{2}:?\d{2})?)?$',
  );

  final int Function(T) gidOf;
  final String Function(T) publishTimeOf;
  final void Function(T item, String sourceLabel)? onInvalidPublishTime;

  PublishTimeMergePolicy({
    required this.gidOf,
    required this.publishTimeOf,
    this.onInvalidPublishTime,
  });

  /// Strict parser for E-Hentai list DOM publishTime strings.
  /// Returns null for invalid/overflowing dates instead of letting Dart or
  /// DateFormat normalize them into fabricated timestamps.
  DateTime? tryParsePublishTime(String value) {
    RegExpMatch? canonical = _canonicalPattern.firstMatch(value);
    if (canonical != null) {
      int year = int.parse(canonical.group(1)!);
      int month = int.parse(canonical.group(2)!);
      int day = int.parse(canonical.group(3)!);
      int hour = int.parse(canonical.group(4)!);
      int minute = int.parse(canonical.group(5)!);
      DateTime parsed = DateTime.utc(year, month, day, hour, minute);
      if (parsed.year != year ||
          parsed.month != month ||
          parsed.day != day ||
          parsed.hour != hour ||
          parsed.minute != minute) {
        return null;
      }
      return parsed;
    }

    RegExpMatch? iso = _isoPattern.firstMatch(value);
    if (iso == null) {
      return null;
    }
    int year = int.parse(iso.group(1)!);
    int month = int.parse(iso.group(2)!);
    int day = int.parse(iso.group(3)!);
    DateTime date = DateTime.utc(year, month, day);
    if (date.year != year || date.month != month || date.day != day) {
      return null;
    }
    String? hourText = iso.group(4);
    if (hourText != null) {
      int hour = int.parse(hourText);
      int minute = int.parse(iso.group(5)!);
      int second = iso.group(6) == null ? 0 : int.parse(iso.group(6)!);
      if (hour > 23 || minute > 59 || second > 59) {
        return null;
      }
    }
    return DateTime.tryParse(value)?.toUtc();
  }

  /// Append only entries with a valid publishTime; reject others via callback.
  void appendValidPublishTime(List<T> target, Iterable<T> source, String sourceLabel) {
    for (T item in source) {
      if (tryParsePublishTime(publishTimeOf(item)) != null) {
        target.add(item);
      } else {
        onInvalidPublishTime?.call(item, sourceLabel);
      }
    }
  }

  /// Select one valid head, remove it, and report whether it was emitted.
  ///
  /// Duplicate heads and invalid-time heads are removed and returned as
  /// [MergeStepKind.skipped] so the caller can refill that stream before the
  /// next selection. The method never fetches pages itself.
  MergeStep<T> takeNext({
    required List<T> watchedBuffer,
    required List<LocalMergeStreamState<T>> localStreams,
    required Set<int> emittedGids,
    required Set<int> pageGids,
  }) {
    T? chosen;
    DateTime? chosenTime;
    LocalMergeStreamState<T>? chosenStream;

    if (watchedBuffer.isNotEmpty) {
      T candidate = watchedBuffer.first;
      DateTime? time = tryParsePublishTime(publishTimeOf(candidate));
      if (time == null) {
        watchedBuffer.removeAt(0);
        onInvalidPublishTime?.call(candidate, 'watched');
        return MergeStep<T>.skipped(localStreamIndex: null, reason: 'invalidTime');
      }
      chosen = candidate;
      chosenTime = time;
    }

    for (LocalMergeStreamState<T> stream in localStreams) {
      if (stream.buffer.isEmpty) {
        continue;
      }
      T candidate = stream.buffer.first;
      DateTime? time = tryParsePublishTime(publishTimeOf(candidate));
      if (time == null) {
        stream.buffer.removeAt(0);
        onInvalidPublishTime?.call(candidate, 'local batch ${stream.index}');
        return MergeStep<T>.skipped(localStreamIndex: stream.index, reason: 'invalidTime');
      }
      if (chosen == null || time.isAfter(chosenTime!)) {
        chosen = candidate;
        chosenTime = time;
        chosenStream = stream;
      }
    }

    if (chosen == null) {
      return MergeStep<T>.empty();
    }
    if (chosenStream == null) {
      watchedBuffer.removeAt(0);
    } else {
      chosenStream.buffer.removeAt(0);
    }

    int gid = gidOf(chosen);
    if (emittedGids.contains(gid) || pageGids.contains(gid)) {
      return MergeStep<T>.skipped(localStreamIndex: chosenStream?.index, reason: 'duplicate');
    }
    pageGids.add(gid);
    return MergeStep<T>.picked(chosen, localStreamIndex: chosenStream?.index);
  }

  bool allExhausted({
    required bool watchedExhausted,
    required List<T> watchedBuffer,
    required List<LocalMergeStreamState<T>> localStreams,
  }) {
    return watchedExhausted &&
        watchedBuffer.isEmpty &&
        localStreams.every((LocalMergeStreamState<T> s) => s.exhausted && s.buffer.isEmpty);
  }
}
