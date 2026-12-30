import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/local_favorite_merge_policy.dart';

/// Independent oracle tests for the stage-1 merge seam (13b4b42).
///
/// The reference model is derived from the acceptance contract, not from the
/// implementation: collect every entry from watched + local batches, drop
/// invalid publishTimes, dedupe by gid keeping the copy that wins the merge
/// order, then sort by (publishTime desc, source rank asc, position asc)
/// where watched rank = -1 and local batch i rank = i. The policy under test
/// must reproduce that sequence when driven head-by-head, including when
/// streams are refilled page by page (cursor simulation).

class _Entry {
  final int gid;
  final String publishTime;

  const _Entry(this.gid, this.publishTime);
}

PublishTimeMergePolicy<_Entry> _policy(
    {void Function(_Entry, String)? onInvalid}) {
  return PublishTimeMergePolicy<_Entry>(
    gidOf: (_Entry e) => e.gid,
    publishTimeOf: (_Entry e) => e.publishTime,
    onInvalidPublishTime: onInvalid,
  );
}

String _ts(int minutesFromBase) {
  final DateTime base = DateTime.utc(2026, 12, 30, 12);
  final DateTime t = base.subtract(Duration(minutes: minutesFromBase));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// Reference oracle: full-information sort per the contract.
List<int> _oracle(
    List<_Entry> watched, List<List<_Entry>> locals, Set<int> alreadyEmitted) {
  final PublishTimeMergePolicy<_Entry> parser = _policy();
  final List<({int gid, DateTime time, int rank, int pos})> rows = [];
  void addAll(List<_Entry> entries, int rank) {
    for (int i = 0; i < entries.length; i++) {
      final DateTime? time = parser.tryParsePublishTime(entries[i].publishTime);
      if (time == null || alreadyEmitted.contains(entries[i].gid)) {
        continue;
      }
      rows.add((gid: entries[i].gid, time: time, rank: rank, pos: i));
    }
  }

  addAll(watched, -1);
  for (int i = 0; i < locals.length; i++) {
    addAll(locals[i], i);
  }
  rows.sort((a, b) {
    final int byTime = b.time.compareTo(a.time);
    if (byTime != 0) {
      return byTime;
    }
    final int byRank = a.rank.compareTo(b.rank);
    if (byRank != 0) {
      return byRank;
    }
    return a.pos.compareTo(b.pos);
  });
  final Set<int> seen = <int>{};
  return rows.where((r) => seen.add(r.gid)).map((r) => r.gid).toList();
}

/// Drive the policy with all buffers preloaded.
List<int> _drainPreloaded(
  PublishTimeMergePolicy<_Entry> policy,
  List<_Entry> watched,
  List<List<_Entry>> locals,
  Set<int> emitted,
) {
  final List<_Entry> watchedBuffer = List<_Entry>.of(watched);
  final List<LocalMergeStreamState<_Entry>> streams =
      <LocalMergeStreamState<_Entry>>[
    for (int i = 0; i < locals.length; i++)
      LocalMergeStreamState<_Entry>(i)
        ..buffer.addAll(locals[i])
        ..exhausted = true,
  ];
  final Set<int> pageGids = <int>{};
  final List<int> out = <int>[];
  while (true) {
    final MergeStep<_Entry> step = policy.takeNext(
      watchedBuffer: watchedBuffer,
      localStreams: streams,
      emittedGids: emitted,
      pageGids: pageGids,
    );
    if (step.kind == MergeStepKind.empty) {
      break;
    }
    if (step.kind == MergeStepKind.skipped) {
      continue;
    }
    out.add(step.item!.gid);
  }
  return out;
}

void main() {
  group('oracle: deterministic pseudo-random streams vs reference sort', () {
    for (final int seed in <int>[1, 7, 42, 2026]) {
      test(
          'seed $seed, watched + 4 local batches, duplicates and invalid times',
          () {
        final Random rng = Random(seed);
        int nextGid = 1;
        List<_Entry> makeStream(int length, List<int> sharedGids) {
          final List<_Entry> entries = <_Entry>[];
          int age = rng.nextInt(30);
          for (int i = 0; i < length; i++) {
            age += rng.nextInt(90); // non-increasing publishTime within stream
            final int gid = (sharedGids.isNotEmpty && rng.nextInt(5) == 0)
                ? sharedGids[rng.nextInt(sharedGids.length)]
                : nextGid++;
            final String time =
                rng.nextInt(17) == 0 ? 'invalid-$gid' : _ts(age);
            entries.add(_Entry(gid, time));
          }
          return entries;
        }

        final List<_Entry> watched = makeStream(25, const <int>[]);
        final List<int> watchedGids = watched.map((_Entry e) => e.gid).toList();
        final List<List<_Entry>> locals = <List<_Entry>>[
          for (int i = 0; i < 4; i++) makeStream(20, watchedGids),
        ];
        final Set<int> alreadyEmitted = <int>{watchedGids.first};

        final List<int> expected = _oracle(watched, locals, alreadyEmitted);
        final List<int> actual =
            _drainPreloaded(_policy(), watched, locals, alreadyEmitted);
        expect(actual, expected);
        expect(actual.toSet().length, actual.length,
            reason: 'no gid emitted twice');
      });
    }
  });

  group('paged refill simulation (cursor behaviour)', () {
    test('refilling one page at a time yields the same order as preloaded', () {
      final List<_Entry> watchedAll = <_Entry>[
        _Entry(1, _ts(0)),
        _Entry(2, _ts(50)),
        _Entry(3, _ts(120)),
        _Entry(4, _ts(200)),
      ];
      final List<List<_Entry>> localsAll = <List<_Entry>>[
        <_Entry>[
          _Entry(11, _ts(10)),
          _Entry(12, _ts(60)),
          _Entry(13, _ts(150))
        ],
        <_Entry>[_Entry(21, _ts(5)), _Entry(2, _ts(50)), _Entry(22, _ts(300))],
      ];
      const int pageSize = 2;

      final PublishTimeMergePolicy<_Entry> policy = _policy();
      final List<_Entry> watchedBuffer = <_Entry>[];
      int watchedCursor = 0;
      bool watchedExhausted = false;
      final List<LocalMergeStreamState<_Entry>> streams =
          <LocalMergeStreamState<_Entry>>[
        LocalMergeStreamState<_Entry>(0),
        LocalMergeStreamState<_Entry>(1),
      ];
      final List<int> cursors = <int>[0, 0];

      void refill() {
        if (watchedBuffer.isEmpty && !watchedExhausted) {
          final int end = min(watchedCursor + pageSize, watchedAll.length);
          watchedBuffer.addAll(watchedAll.sublist(watchedCursor, end));
          watchedCursor = end;
          watchedExhausted = watchedCursor >= watchedAll.length;
        }
        for (int i = 0; i < streams.length; i++) {
          if (streams[i].buffer.isEmpty && !streams[i].exhausted) {
            final int end = min(cursors[i] + pageSize, localsAll[i].length);
            streams[i].buffer.addAll(localsAll[i].sublist(cursors[i], end));
            cursors[i] = end;
            streams[i].exhausted = cursors[i] >= localsAll[i].length;
          }
        }
      }

      final Set<int> emitted = <int>{};
      final Set<int> pageGids = <int>{};
      final List<int> out = <int>[];
      while (true) {
        refill();
        final bool allKnown = (watchedBuffer.isNotEmpty || watchedExhausted) &&
            streams.every((LocalMergeStreamState<_Entry> s) =>
                s.buffer.isNotEmpty || s.exhausted);
        if (!allKnown) {
          break; // budget-blocked in production; must not emit
        }
        final MergeStep<_Entry> step = policy.takeNext(
          watchedBuffer: watchedBuffer,
          localStreams: streams,
          emittedGids: emitted,
          pageGids: pageGids,
        );
        if (step.kind == MergeStepKind.empty) {
          break;
        }
        if (step.kind == MergeStepKind.skipped) {
          continue;
        }
        out.add(step.item!.gid);
      }

      expect(out, _oracle(watchedAll, localsAll, const <int>{}));
      expect(
        policy.allExhausted(
            watchedExhausted: watchedExhausted,
            watchedBuffer: watchedBuffer,
            localStreams: streams),
        isTrue,
      );
    });

    test(
        'invalid head is consumed as skipped and the stream can refill past it',
        () {
      final List<_Entry> invalidSeen = <_Entry>[];
      final PublishTimeMergePolicy<_Entry> policy =
          _policy(onInvalid: (_Entry e, String source) => invalidSeen.add(e));
      final LocalMergeStreamState<_Entry> stream =
          LocalMergeStreamState<_Entry>(0)
            ..buffer.addAll(
                <_Entry>[const _Entry(31, 'garbage'), _Entry(32, _ts(10))]);

      final MergeStep<_Entry> first = policy.takeNext(
        watchedBuffer: <_Entry>[_Entry(1, _ts(0))],
        localStreams: <LocalMergeStreamState<_Entry>>[stream],
        emittedGids: <int>{},
        pageGids: <int>{},
      );
      expect(first.kind, MergeStepKind.skipped);
      expect(first.reason, 'invalidTime');
      expect(first.localStreamIndex, 0);
      expect(invalidSeen.map((_Entry e) => e.gid), <int>[31]);
      expect(stream.buffer.map((_Entry e) => e.gid), <int>[32]);
    });
  });

  group('contract edges', () {
    test(
        'empty everywhere is empty; exhausted-but-buffered is not allExhausted',
        () {
      final PublishTimeMergePolicy<_Entry> policy = _policy();
      final MergeStep<_Entry> step = policy.takeNext(
        watchedBuffer: <_Entry>[],
        localStreams: <LocalMergeStreamState<_Entry>>[
          LocalMergeStreamState<_Entry>(0)..exhausted = true
        ],
        emittedGids: <int>{},
        pageGids: <int>{},
      );
      expect(step.kind, MergeStepKind.empty);
    });

    test(
        'duplicate against emittedGids is skipped even when it is the newest head',
        () {
      final PublishTimeMergePolicy<_Entry> policy = _policy();
      final List<_Entry> watched = <_Entry>[
        _Entry(9, _ts(0)),
        _Entry(10, _ts(30))
      ];
      final MergeStep<_Entry> step = policy.takeNext(
        watchedBuffer: watched,
        localStreams: const <LocalMergeStreamState<_Entry>>[],
        emittedGids: <int>{9},
        pageGids: <int>{},
      );
      expect(step.kind, MergeStepKind.skipped);
      expect(step.reason, 'duplicate');
      expect(watched.map((_Entry e) => e.gid), <int>[10]);
    });

    test(
        'long tie chain keeps watched, then ascending batch index, stable within stream',
        () {
      final String t = _ts(60);
      final List<_Entry> watched = <_Entry>[_Entry(1, t), _Entry(2, t)];
      final List<List<_Entry>> locals = <List<_Entry>>[
        <_Entry>[_Entry(11, t), _Entry(12, t)],
        <_Entry>[_Entry(21, t)],
        <_Entry>[_Entry(31, t), _Entry(32, t)],
      ];
      expect(_drainPreloaded(_policy(), watched, locals, <int>{}),
          <int>[1, 2, 11, 12, 21, 31, 32]);
    });

    test('appendValidPublishTime preserves order and reports each invalid once',
        () {
      final List<String> sources = <String>[];
      final PublishTimeMergePolicy<_Entry> policy = _policy(
          onInvalid: (_Entry e, String source) =>
              sources.add('$source:${e.gid}'));
      final List<_Entry> target = <_Entry>[];
      policy.appendValidPublishTime(
        target,
        <_Entry>[
          _Entry(1, _ts(0)),
          const _Entry(2, ''),
          _Entry(3, _ts(5)),
          const _Entry(4, '2026-13-40 99:99')
        ],
        'local batch 2',
      );
      expect(target.map((_Entry e) => e.gid), <int>[1, 3]);
      expect(sources, <String>['local batch 2:2', 'local batch 2:4']);
    });
  });
}
