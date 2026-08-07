import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Тёмный фон с двумя размытыми цветными пятнами (фиолетовое сверху-слева,
/// оранжевое снизу-справа), как на всех фреймах нового дизайна.
class GlowBackground extends StatelessWidget {
  const GlowBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: RColors.background,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(gradient: RColors.backgroundGlow),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RColors.backgroundGlowSecondary,
            ),
          ),
          child,
        ],
      ),
    );
  }
}
