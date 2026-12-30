import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';
import 'package:jhentai/src/utils/ex_permission_probe.dart';

import '../support/fake_local_favorite_tag_store.dart';
import '../support/path_service_harness.dart';

/// Stage-2 F-09 service-layer tests (matrix A1-A15) over the injected
/// clock/site/cookies/probe/store seams. Fully offline, fake clock only.

const String _grantedBody =
    '<form id="profile_form"></form><div class="optouter"></div>';

class _Env {
  DateTime now = DateTime.utc(2026, 12, 30, 12);
  String site = 'EX';
  List<LocalFavoriteCookie> cookies = <LocalFavoriteCookie>[
    (name: 'igneous', value: 'valid-token'),
    (name: 'ipb_member_id', value: '1'),
  ];
  bool cookiesThrow = false;
  int probeCalls = 0;
  Future<ExAccountProbeResult> Function() probeImpl = () async =>
      const ExAccountProbeResult(statusCode: 200, body: _grantedBody);
  final FakeLocalFavoriteTagStore store = FakeLocalFavoriteTagStore();
  int testerCalls = 0;
  bool? testerResult = true;

  LocalFavoriteService service() {
    return LocalFavoriteService(
      clock: () => now,
      siteProvider: () => site,
      cookiesProvider: () {
        if (cookiesThrow) {
          throw StateError('cookie manager not ready');
        }
        return cookies;
      },
      exAccountProbe: () {
        probeCalls++;
        return probeImpl();
      },
      store: store,
      bannedWordTester: (List<String> tags) async {
        testerCalls++;
        return testerResult;
      },
    );
  }
}

void main() {
  setUpAll(initPathServiceForTests);
  group('A1/A2 cookie shape pre-check', () {
    test('non-EX site, missing/empty/mystery/deleted igneous: denied, no probe',
        () async {
      for (final void Function(_Env) mutate in <void Function(_Env)>[
        (_Env e) => e.site = 'EH',
        (_Env e) => e.cookies = <LocalFavoriteCookie>[
              (name: 'ipb_member_id', value: '1')
            ],
        (_Env e) =>
            e.cookies = <LocalFavoriteCookie>[(name: 'igneous', value: '')],
        (_Env e) => e.cookies = <LocalFavoriteCookie>[
              (name: 'igneous', value: 'mystery')
            ],
        (_Env e) => e.cookies = <LocalFavoriteCookie>[
              (name: 'igneous', value: 'deleted')
            ],
      ]) {
        final _Env env = _Env();
        mutate(env);
        expect(await env.service().resolveExPermission(),
            ExPermissionStatus.denied);
        expect(env.probeCalls, 0);
      }
    });

    test('cookiesProvider throwing is denied, never crashes, no probe',
        () async {
      final _Env env = _Env()..cookiesThrow = true;
      expect(
          await env.service().resolveExPermission(), ExPermissionStatus.denied);
      expect(env.probeCalls, 0);
    });
  });

  group('A3-A6 TTL tiers and fingerprint invalidation', () {
    test('granted cached 10min, then re-probes', () async {
      final _Env env = _Env();
      final LocalFavoriteService s = env.service();
      expect(await s.resolveExPermission(), ExPermissionStatus.granted);
      env.now = env.now.add(const Duration(minutes: 9, seconds: 59));
      expect(await s.resolveExPermission(), ExPermissionStatus.granted);
      expect(env.probeCalls, 1);
      env.now = env.now.add(const Duration(seconds: 2));
      expect(await s.resolveExPermission(), ExPermissionStatus.granted);
      expect(env.probeCalls, 2);
    });

    test('denied cached 5min; unknown cached 30s', () async {
      final _Env denied = _Env()
        ..probeImpl =
            () async => const ExAccountProbeResult(statusCode: 302, body: '');
      final LocalFavoriteService ds = denied.service();
      expect(await ds.resolveExPermission(), ExPermissionStatus.denied);
      denied.now = denied.now.add(const Duration(minutes: 4, seconds: 59));
      await ds.resolveExPermission();
      expect(denied.probeCalls, 1);
      denied.now = denied.now.add(const Duration(seconds: 2));
      await ds.resolveExPermission();
      expect(denied.probeCalls, 2);

      final _Env unknown = _Env()
        ..probeImpl =
            () async => const ExAccountProbeResult(statusCode: 403, body: 'cf');
      final LocalFavoriteService us = unknown.service();
      expect(await us.resolveExPermission(), ExPermissionStatus.unknown);
      unknown.now = unknown.now.add(const Duration(seconds: 29));
      await us.resolveExPermission();
      expect(unknown.probeCalls, 1);
      unknown.now = unknown.now.add(const Duration(seconds: 2));
      await us.resolveExPermission();
      expect(unknown.probeCalls, 2);
    });

    test('cookie change invalidates immediately inside TTL', () async {
      final _Env env = _Env();
      final LocalFavoriteService s = env.service();
      await s.resolveExPermission();
      env.cookies = <LocalFavoriteCookie>[
        (name: 'igneous', value: 'rotated-token')
      ];
      await s.resolveExPermission();
      expect(env.probeCalls, 2);
    });

    test('force bypasses TTL but joins same-fingerprint in-flight probe',
        () async {
      final _Env env = _Env();
      final LocalFavoriteService s = env.service();
      await s.resolveExPermission();
      await s.resolveExPermission(force: true);
      expect(env.probeCalls, 2, reason: 'force re-probes despite fresh cache');
    });
  });

  group('A7/A8 single-flight', () {
    test('concurrent same-fingerprint calls share one probe', () async {
      final _Env env = _Env();
      final Completer<ExAccountProbeResult> gate =
          Completer<ExAccountProbeResult>();
      env.probeImpl = () => gate.future;
      final LocalFavoriteService s = env.service();
      final List<Future<ExPermissionStatus>> futures =
          <Future<ExPermissionStatus>>[
        for (int i = 0; i < 5; i++) s.resolveExPermission(),
      ];
      gate.complete(
          const ExAccountProbeResult(statusCode: 200, body: _grantedBody));
      expect(
          await Future.wait(futures), everyElement(ExPermissionStatus.granted));
      expect(env.probeCalls, 1);
    });

    test(
        'cookie change during probe: stale result not cached, next call re-probes',
        () async {
      final _Env env = _Env();
      final Completer<ExAccountProbeResult> gate =
          Completer<ExAccountProbeResult>();
      env.probeImpl = () => gate.future;
      final LocalFavoriteService s = env.service();
      final Future<ExPermissionStatus> pending = s.resolveExPermission();
      env.cookies = <LocalFavoriteCookie>[
        (name: 'igneous', value: 'new-token')
      ];
      gate.complete(
          const ExAccountProbeResult(statusCode: 200, body: _grantedBody));
      expect(await pending, ExPermissionStatus.granted);
      env.probeImpl =
          () async => const ExAccountProbeResult(statusCode: 302, body: '');
      expect(await s.resolveExPermission(), ExPermissionStatus.denied,
          reason: 'must not serve the stale-fingerprint granted from cache');
      expect(env.probeCalls, 2);
    });
  });

  group('A9/A10 probe classification through service', () {
    test('302 and blankBody are denied; 403 and transport errors unknown',
        () async {
      Future<ExPermissionStatus> run(
          Future<ExAccountProbeResult> Function() impl) {
        final _Env env = _Env()..probeImpl = impl;
        return env.service().resolveExPermission();
      }

      expect(
          await run(() async =>
              const ExAccountProbeResult(statusCode: 302, body: '')),
          ExPermissionStatus.denied);
      expect(
        await run(() async => throw EHSiteException(
              type: EHSiteExceptionType.blankBody,
              message: 'blank',
              shouldPauseAllDownloadTasks: false,
            )),
        ExPermissionStatus.denied,
      );
      expect(
          await run(() async => const ExAccountProbeResult(
              statusCode: 403, body: 'Just a moment')),
          ExPermissionStatus.unknown);
      expect(await run(() async => throw StateError('socket closed')),
          ExPermissionStatus.unknown);
    });
  });

  group('A12-A15 searchable tags and detection branches', () {
    _Env seeded(Future<ExAccountProbeResult> Function() impl) {
      final _Env env = _Env()..probeImpl = impl;
      env.store.seed('artist:ok');
      env.store.seed('parody:blocked-one', blocked: true);
      return env;
    }

    test('granted includes blocked tags; denied and unknown exclude them',
        () async {
      final _Env granted = seeded(() async =>
          const ExAccountProbeResult(statusCode: 200, body: _grantedBody));
      expect((await granted.service().getSearchableTags()).length, 2);

      final _Env denied = seeded(
          () async => const ExAccountProbeResult(statusCode: 302, body: ''));
      final List<String> deniedTags =
          (await denied.service().getSearchableTags())
              .map((t) => t.tag)
              .toList();
      expect(deniedTags, <String>['artist:ok']);

      final _Env unknown = seeded(
          () async => const ExAccountProbeResult(statusCode: 403, body: 'cf'));
      final List<String> unknownTags =
          (await unknown.service().getSearchableTags())
              .map((t) => t.tag)
              .toList();
      expect(unknownTags, <String>['artist:ok']);
    });

    test(
        'granted skips banned-word network test; unknown runs it and writes no blocked',
        () async {
      final _Env granted = seeded(() async =>
          const ExAccountProbeResult(statusCode: 200, body: _grantedBody));
      await granted.service().detectBannedTags(<String>['artist:ok']);
      expect(granted.testerCalls, 0);

      final _Env unknown = seeded(
          () async => const ExAccountProbeResult(statusCode: 403, body: 'cf'));
      unknown.testerResult = true; // clean
      await unknown.service().detectBannedTags(<String>['artist:ok']);
      expect(unknown.testerCalls, greaterThan(0));
      expect(
          unknown.store.rows
              .every((r) => r.tag != 'artist:ok' || !r.blockedOnEhSite),
          isTrue,
          reason: 'unknown permission must never write blockedOnEhSite');
    });
  });
}
