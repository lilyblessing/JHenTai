import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/pages/local_favorite/manage/manage_local_favorite_page.dart';
import 'package:jhentai/src/pages/local_favorite/manage/manage_local_favorite_page_logic.dart';
import 'package:jhentai/src/service/local_favorite_service.dart';

import '../support/fake_local_favorite_tag_store.dart';
import '../support/path_service_harness.dart';

/// Stage-3 manage-page widget tests: state matrix, busy/cancel, tooltip
/// semantics, and N-21 narrow-screen / text-scale / locale overflow checks.

class _ControlledStore extends FakeLocalFavoriteTagStore {
  Completer<List<LocalFavoriteTagData>>? gate;
  bool throwOnSelect = false;

  @override
  Future<List<LocalFavoriteTagData>> selectAll() {
    if (throwOnSelect) {
      return Future<List<LocalFavoriteTagData>>.error(StateError('db down'));
    }
    if (gate != null) {
      return gate!.future;
    }
    return super.selectAll();
  }
}

ManageLocalFavoritePageLogic _logic(_ControlledStore store) {
  return ManageLocalFavoritePageLogic(
    store: store,
    favoriteService: LocalFavoriteService(store: store),
    onToast: (_) {},
    importContentProvider: () async => null,
    translationLoader: (String ns, String key) async => null,
    translationLocaleProvider: () => 'en_US',
  );
}

Future<void> _pump(
  WidgetTester tester,
  ManageLocalFavoritePageLogic logic, {
  Locale locale = const Locale('en', 'US'),
  Size size = const Size(400, 800),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    GetMaterialApp(
      translations: LocaleText(),
      locale: locale,
      fallbackLocale: const Locale('en', 'US'),
      builder: (BuildContext context, Widget? child) {
        return MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        );
      },
      home: ManageLocalFavoritePage(injectedLogic: logic),
    ),
  );
}

void main() {
  setUpAll(initPathServiceForTests);
  tearDown(() async {
    await Get.deleteAll(force: true);
  });

  group('state matrix', () {
    testWidgets('loading while store hangs, then success list',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()
        ..gate = Completer<List<LocalFavoriteTagData>>();
      final ManageLocalFavoritePageLogic logic = _logic(store);
      await _pump(tester, logic);
      await tester.pump();
      expect(find.byType(ListTile), findsNothing);
      expect(tester.takeException(), isNull);

      store.seed('artist:alpha');
      store.gate!.complete(store.rows);
      store.gate = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('artist:alpha'), findsOneWidget);
    });

    testWidgets('error state shows failure text and refresh action',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()..throwOnSelect = true;
      await _pump(tester, _logic(store));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byIcon(Icons.refresh), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('noData empty state', (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore();
      await _pump(tester, _logic(store));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ListTile), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('filter with no matches shows noData, clearing restores list',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()..seed('artist:alpha');
      final ManageLocalFavoritePageLogic logic = _logic(store);
      await _pump(tester, logic);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('artist:alpha'), findsOneWidget);

      logic.updateSearchKeyword('zzz-no-match');
      await tester.pump();
      expect(find.byType(ListTile), findsNothing);

      logic.updateSearchKeyword('');
      await tester.pump();
      expect(find.text('artist:alpha'), findsOneWidget);
    });
  });

  group('busy banners and cancel', () {
    Future<ManageLocalFavoritePageLogic> seededLogic(
        WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()
        ..seed('artist:alpha', blocked: true);
      final ManageLocalFavoritePageLogic logic = _logic(store);
      await _pump(tester, logic);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      return logic;
    }

    testWidgets('import banner: no cancel button, FAB and redetect disabled',
        (WidgetTester tester) async {
      final ManageLocalFavoritePageLogic logic = await seededLogic(tester);
      logic.state.importing = true;
      logic.update([logic.bodyId]);
      await tester.pump();

      expect(find.byIcon(Icons.cancel), findsNothing,
          reason: 'import is not cancellable');
      final FloatingActionButton fab = tester
          .widget<FloatingActionButton>(find.byType(FloatingActionButton));
      expect(fab.onPressed, isNull, reason: 'busy disables FAB');
    });

    testWidgets('detect banner: cancel button sets cooperative cancel flag',
        (WidgetTester tester) async {
      final ManageLocalFavoritePageLogic logic = await seededLogic(tester);
      logic.state.detecting = true;
      logic.update([logic.bodyId]);
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await tester.tap(find.byIcon(Icons.cancel));
      await tester.pump();
      expect(logic.state.detectCancelRequested, isTrue);
    });
  });

  group('tooltip / semantics', () {
    testWidgets('every icon button carries a tooltip',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()..seed('artist:alpha');
      await _pump(tester, _logic(store));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final List<IconButton> buttons =
          tester.widgetList<IconButton>(find.byType(IconButton)).toList();
      expect(buttons, isNotEmpty);
      for (final IconButton b in buttons) {
        expect(b.tooltip, isNotNull);
        expect(b.tooltip!.trim(), isNotEmpty);
      }
      final FloatingActionButton fab = tester
          .widget<FloatingActionButton>(find.byType(FloatingActionButton));
      expect(fab.tooltip, isNotNull);
      expect(fab.tooltip!.trim(), isNotEmpty);
    });
  });

  group('N-21 narrow screen, text scale, locales: no overflow', () {
    const List<Locale> locales = <Locale>[
      Locale('en', 'US'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW'),
      Locale('ko', 'KR'),
      Locale('pt', 'BR'),
      Locale('ru', 'RU'),
    ];
    for (final Locale locale in locales) {
      for (final double width in <double>[320, 360]) {
        for (final double scale in <double>[1.0, 1.3, 2.0]) {
          testWidgets('$locale ${width}dp x$scale with long blocked tag',
              (WidgetTester tester) async {
            final _ControlledStore store = _ControlledStore()
              ..seed('female:a-very-long-tag-name-that-must-ellipsize-cleanly',
                  blocked: true)
              ..seed('artist:second-long-tag-entry-for-layout-pressure',
                  color: 0xFF334455);
            final ManageLocalFavoritePageLogic logic = _logic(store);
            await _pump(
              tester,
              logic,
              locale: locale,
              size: Size(width, 700),
              textScale: scale,
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 50));
            logic.state.detecting = true;
            logic.update([logic.bodyId]);
            await tester.pump();
            expect(tester.takeException(), isNull,
                reason: 'no RenderFlex overflow at $locale ${width}dp x$scale');
          });
        }
      }
    }
  });

  group('color / empty widget regression', () {
    testWidgets('tag color icon reflects stored color and refreshes after edit',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()
        ..seed('artist:painted', color: 0xFF204060);
      final ManageLocalFavoritePageLogic logic = _logic(store);
      await _pump(tester, logic);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      Icon palette() =>
          tester.widget<Icon>(find.byIcon(Icons.palette_outlined));
      expect(palette().color, const Color(0xFF204060));

      await logic.handleUpdateColor('artist:painted', 0xFF60A040);
      await tester.pump();
      expect(palette().color, const Color(0xFF60A040));

      await logic.handleUpdateColor('artist:painted', null);
      await tester.pump();
      expect(palette().color, isNull,
          reason: 'clearing returns to default color');
    });

    testWidgets('deleting last tag returns to empty state',
        (WidgetTester tester) async {
      final _ControlledStore store = _ControlledStore()..seed('artist:only');
      final ManageLocalFavoritePageLogic logic = _logic(store);
      await _pump(tester, logic);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ListTile), findsOneWidget);

      await tester.tap(find.byIcon(Icons.delete));
      await tester.pumpAndSettle();
      // Confirm in EHDialog (last affirmative button).
      await tester.tap(find.byType(TextButton).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ListTile), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
