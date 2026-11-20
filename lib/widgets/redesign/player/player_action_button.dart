import 'package:flutter/material.dart';
import '../../../theme/redesign_tokens.dart';

/// Круглая (48x48, radius 12) кнопка управления плеером — используется для
/// prev/blacklist/volume/play-pause на панели "Сейчас в эфире" (Figma node
/// 1:1583 "controls"). Сам контент (иконка/спиннер) передаётся через [child],
/// чтобы кнопка одинаково подходила для статичной иконки и для лоадера.
class PlayerActionButton extends StatelessWidget {
  const PlayerActionButton({
    super.key,
    required this.child,
    this.onTap,
    this.backgroundColor = RColors.playerButtonBg,
    this.hoverColor,
    this.tooltip,
  });

  final Widget child;
  final VoidCallback? onTap;
  final Color backgroundColor;
  final Color? hoverColor;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final button = Material(
      color: backgroundColor,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.mdBr,
        onTap: onTap,
        hoverColor: hoverColor,
        child: SizedBox(width: 48, height: 48, child: Center(child: child)),
      ),
    );

    if (tooltip == null) return button;
    return Tooltip(message: tooltip!, child: button);
  }
}
