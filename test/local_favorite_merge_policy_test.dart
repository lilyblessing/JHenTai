import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/local_favorite_merge_policy.dart';

class _Entry {
  final int gid;
  final String publishTime;

  const _Entry(this.gid, this.publishTime);
}

PublishTimeMergePolicy<_Entry> _policy() => PublishTimeMergePolicy<_Entry>(
      gidOf: (e) => e.gid,
      publishTimeOf: (e) => e.publishTime,
    );

List<int> _drain(PublishTimeMergePolicy<_Entry> policy, List<_Entry> watched, List<LocalMergeStreamState<_Entry>> locals) {
  final emitted = <int>{};
  final pageGids = <int>{};
  final out = <int>[];
  while (true) {
    MergeStep<_Entry> step = policy.takeNext(
      watchedBuffer: watched,
      localStreams: locals,
      emittedGids: emitted,
      pageGids: pageGids,
    );
    if (step.kind == MergeStepKind.empty) break;
    if (step.kind == MergeStepKind.skipped) continue;
    out.add(step.item!.gid);
  }
  emitted.addAll(pageGids);
  return out;
}

void main() {
  test('strict publishTime descending across watched and local batches', () {
    final policy = _policy();
    final watched = [_Entry(1, '2026-12-30 10:00')];
    final local = [
      LocalMergeStreamState<_Entry>(0)..buffer.addAll([_Entry(2, '2026-12-30 11:00'), _Entry(3, '2026-12-30 09:00')]),
      LocalMergeStreamState<_Entry>(1)..buffer.addAll([_Entry(4, '2026-12-30 12:00'), _Entry(5, '2026-12-30 08:00')]),
    ];
    expect(_drain(policy, watched, local), [4, 2, 1, 3, 5]);
  });

  test('ties prefer watched, then lower local batch index', () {
    final policy = _policy();
    final watched = [_Entry(1, '2026-12-30 10:00')];
    final local = [
      LocalMergeStreamState<_Entry>(0)..buffer.add(_Entry(2, '2026-12-30 10:00')),
      LocalMergeStreamState<_Entry>(1)..buffer.add(_Entry(3, '2026-12-30 10:00')),
    ];
    expect(_drain(policy, watched, local), [1, 2, 3]);
  });

  test('duplicate gid is skipped once and never emitted twice', () {
    final policy = _policy();
    final watched = [_Entry(7, '2026-12-30 12:00'), _Entry(8, '2026-12-30 09:00')];
    final local = [
      LocalMergeStreamState<_Entry>(0)..buffer.addAll([_Entry(7, '2026-12-30 12:00'), _Entry(9, '2026-12-30 10:00')]),
    ];
    expect(_drain(policy, watched, local), [7, 9, 8]);
  });

  test('invalid publishTime is explicitly filtered and never epoch-sorted', () {
    final policy = _policy();
    final valid = <_Entry>[];
    final invalid = <_Entry>[];
    final p2 = PublishTimeMergePolicy<_Entry>(
      gidOf: (e) => e.gid,
      publishTimeOf: (e) => e.publishTime,
      onInvalidPublishTime: (e, source) => invalid.add(e),
    );
    p2.appendValidPublishTime(valid, [_Entry(1, '2026-12-30 10:00'), _Entry(2, 'not-a-date')], 'local batch 0');
    expect(valid.map((e) => e.gid), [1]);
    expect(invalid.map((e) => e.gid), [2]);
    final stream = LocalMergeStreamState<_Entry>(0)..buffer.add(_Entry(3, 'bad'));
    final step = policy.takeNext(watchedBuffer: [], localStreams: [stream], emittedGids: {}, pageGids: {});
    expect(step.kind, MergeStepKind.skipped);
    expect(stream.buffer, isEmpty);
  });

  test('tryParsePublishTime rejects overflowing dates and keeps valid UTC/ISO', () {
    final policy = _policy();
    expect(policy.tryParsePublishTime('2026-12-30 10:00'), DateTime.utc(2026, 12, 30, 10, 0));
    expect(policy.tryParsePublishTime('2026-12-30T10:00:00Z'), DateTime.utc(2026, 12, 30, 10, 0));
    expect(policy.tryParsePublishTime('2026-13-40 99:99'), isNull);
    expect(policy.tryParsePublishTime('2026-02-30 10:00'), isNull);
    expect(policy.tryParsePublishTime('2026-12-30 24:00'), isNull);
    expect(policy.tryParsePublishTime('not-a-date'), isNull);
  });

  test('allExhausted requires exhausted sources and empty buffers', () {
    final policy = _policy();
    final stream = LocalMergeStreamState<_Entry>(0)..exhausted = true;
    expect(policy.allExhausted(watchedExhausted: true, watchedBuffer: [], localStreams: [stream]), isTrue);
    stream.buffer.add(_Entry(1, '2026-12-30 10:00'));
    expect(policy.allExhausted(watchedExhausted: true, watchedBuffer: [], localStreams: [stream]), isFalse);
  });
}
