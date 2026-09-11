import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

/// Логотип "Sound Service": иконка-метка + wordmark. Ассеты экспортированы
/// из Figma (node 1:1196, "Logo") в SVG — сохраняет прозрачный фон и
/// чёткость на любом масштабе. Итоговый блок — 82x34.
class SoundServiceLogo extends StatelessWidget {
  const SoundServiceLogo({super.key});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 19,
          height: 34,
          child: SvgPicture.asset('assets/icon/logo_sign.svg'),
        ),
        const SizedBox(width: RSpacing.sm),
        SizedBox(
          width: 55,
          height: 23,
          child: SvgPicture.asset('assets/icon/logo_wordmark.svg'),
        ),
      ],
    );
  }
}
