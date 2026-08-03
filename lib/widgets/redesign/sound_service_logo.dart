import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Логотип "Sound Service": иконка-метка + двухстрочный wordmark.
class SoundServiceLogo extends StatelessWidget {
  const SoundServiceLogo({super.key, this.iconSize = 36});

  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Image.asset(
          'assets/icon/main_logo.png',
          width: iconSize,
          height: iconSize,
        ),
        const SizedBox(width: RSpacing.sm),
        const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('SOUND', style: RText.logoWordmark),
            Text('SERVICE', style: RText.logoWordmark),
          ],
        ),
      ],
    );
  }
}
