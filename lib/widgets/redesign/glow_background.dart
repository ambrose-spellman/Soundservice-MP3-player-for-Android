import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Тёмный фон с размытыми цветными пятнами (фиолетовое снизу-слева,
/// оранжевое по правой стороне), как на всех фреймах нового дизайна.
///
/// Раньше это были два приблизительных круглых RadialGradient — они не
/// совпадали с реальной формой пятен в Figma (там 4 эллипса разного размера
/// со сложным блюром, не окружности). Теперь используется тот же экспорт
/// blur-слоя, что и в макете (Figma node 62:797 "Group 5", экспортирован
/// 1:1 под фрейм Player 960x600 — см. assets/images/player_bg_glow.png),
/// поэтому форма пятен пиксель-в-пиксель совпадает с дизайном.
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
          Image.asset(
            'assets/images/player_bg_glow.png',
            fit: BoxFit.cover,
          ),
          child,
        ],
      ),
    );
  }
}
