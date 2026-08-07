import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

/// Плашка "Рекламный блок" (Figma node 62:912, "toast") — показывается поверх
/// раскладки, пока играет рекламный ролик (`AudioService.isPlayingCommercial`).
class AdPlayingBanner extends StatelessWidget {
  const AdPlayingBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 261),
      padding: const EdgeInsets.symmetric(horizontal: RSpacing.lg, vertical: RSpacing.md),
      decoration: BoxDecoration(
        color: RColors.toastSurface,
        borderRadius: RRadius.smBr,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: SvgPicture.asset('assets/icon/voice_circle.svg'),
          ),
          const SizedBox(width: RSpacing.sm),
          const Flexible(
            child: Text(
              'Рекламный блок',
              style: RText.toastText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
