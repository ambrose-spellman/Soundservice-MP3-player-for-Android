import 'package:flutter/material.dart';
import 'glow_background.dart';

/// Общий каркас для полноэкранных состояний без сайдбара (сплэш, загрузка,
/// офлайн, «нет активных плейлистов» и т.п.): `GlowBackground` + прозрачный
/// `Scaffold` + защита от переполнения/схлопывания ширины.
///
/// Без `ConstrainedBox(minWidth: ...)` колонка внутри `SingleChildScrollView`
/// получает свободную по ширине область и схлопывается до ширины самого
/// широкого ребёнка, из-за чего контент прижимается к левому краю вместо
/// центрирования — это уже дважды всплывало (auth_screen,
/// no_active_playlists_widget), поэтому вынесено сюда одним местом.
class FullBleedScaffold extends StatelessWidget {
  const FullBleedScaffold({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(36),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return GlowBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              return SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: constraints.maxWidth,
                    minHeight: constraints.maxHeight,
                  ),
                  child: Padding(padding: padding, child: child),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
