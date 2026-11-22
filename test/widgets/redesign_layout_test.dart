// Регрессия адаптивности редизайна: нижняя навигация и модалки не дают
// overflow от узкого телефона (320x568) до десктопа. Шрифт в тестах — Ahem
// (шире Manrope), так что запас по ширине проверяется с избытком.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/widgets/redesign/bottom_nav_bar.dart';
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
  }
}
