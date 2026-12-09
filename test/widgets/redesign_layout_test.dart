// Регрессия адаптивности редизайна: нижняя навигация и модалки не дают
// overflow от узкого телефона (320x568) до десктопа. Шрифт в тестах — Ahem
// (шире Manrope), так что запас по ширине проверяется с избытком.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/screens/player/empty_playlists_widget.dart';
import 'package:sound_service/screens/player/no_active_playlists_widget.dart';
import 'package:sound_service/screens/player/offline_no_tracks_widget.dart';
import 'package:sound_service/screens/player/playlist_downloading_widget.dart';
import 'package:sound_service/widgets/redesign/bottom_nav_bar.dart';
import 'package:sound_service/widgets/redesign/segmented_code_input.dart';
import 'package:sound_service/widgets/redesign/cache_limit_prompt_dialog.dart';
import 'package:sound_service/widgets/redesign/logout_confirm_dialog.dart';
import 'package:sound_service/widgets/redesign/nav_sidebar.dart';

Future<BuildContext> _pump(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  late BuildContext ctx;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (c) {
            ctx = c;
            return const SizedBox.expand();
          },
        ),
        bottomNavigationBar: RBottomNav(
          selected: NavSection.nowPlaying,
          onSelected: (_) {},
        ),
      ),
    ),
  );
  return ctx;
}

void main() {
  for (final size in const [
    Size(320, 568),
    Size(360, 640),
    Size(640, 480),
    Size(1280, 800),
  ]) {
    testWidgets('layout ok at $size', (tester) async {
      addTearDown(tester.view.reset);
      final ctx = await _pump(tester, size);
      expect(find.text('Эфир'), findsOneWidget);

      showLogoutConfirmDialog(ctx, onConfirm: () {});
      await tester.pumpAndSettle();
      expect(find.text('Выйти из аккаунта?'), findsOneWidget);
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();

      showCacheLimitPromptDialog(ctx, onSelected: (_) {});
      await tester.pumpAndSettle();
      expect(find.text('Без ограничений'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    // Экраны-состояния без зависимости от AppProvider. 960x540 — ТВ 1080p
    // (density 2.0): самый «низкий» целевой экран.
    testWidgets('state screens ok at $size', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      final screens = <String, Widget>{
        'Нет плейлистов': const Scaffold(body: EmptyPlaylistsWidget()),
        'Подготовка плейлиста': const Scaffold(
          body: PlaylistDownloadingWidget(
            downloadedCount: 3,
            requiredCount: 10,
          ),
        ),
        'Нет подключения к интернету': OfflineNoTracksWidget(
          isRetrying: false,
          onRetry: () {},
        ),
        'Нет активных плейлистов': const NoActivePlaylistsWidget(),
        'В плейлисте нет треков':
            const Scaffold(body: EmptyPlaylistsWidget.emptyTracks()),
      };
      for (final entry in screens.entries) {
        await tester.pumpWidget(MaterialApp(home: entry.value));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(entry.key), findsOneWidget, reason: entry.key);
        expect(tester.takeException(), isNull, reason: entry.key);
      }
    });
  }

  testWidgets('state screens ok on TV 960x540', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: PlaylistDownloadingWidget(downloadedCount: 1, requiredCount: 4),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });

  testWidgets('SegmentedCodeInput reports completion once all cells filled', (
    tester,
  ) async {
    final completed = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SegmentedCodeInput(
            onChanged: (_) {},
            onCompleted: completed.add,
          ),
        ),
      ),
    );
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(6));
    for (var i = 0; i < 5; i++) {
      await tester.enterText(fields.at(i), 'a');
      await tester.pump();
    }
    expect(completed, isEmpty);
    await tester.enterText(fields.at(5), '7');
    await tester.pump();
    expect(completed, ['AAAAA7']);
  });
}
