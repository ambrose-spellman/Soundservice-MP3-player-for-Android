import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

/// Логотип: иконка-метка (Figma node 1:1196, "Logo" — SVG-ассет, сохраняет
/// прозрачный фон и чёткость на любом масштабе) + название "Music Player".
///
/// Название рендерится текстом, а не SVG-wordmark-ом: прежний
/// logo_wordmark.svg — это буквы "SOUND SERVICE", сведённые в конкретные
/// vector path-ы при экспорте из Figma, их нельзя просто "переименовать" без
/// пересборки ассета в дизайн-инструменте.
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
        const Text(
          'Music Player',
          style: TextStyle(
            fontFamily: RText.fontFamily,
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            height: 1.0,
            decoration: TextDecoration.none,
          ),
        ),
      ],
    );
  }
}
