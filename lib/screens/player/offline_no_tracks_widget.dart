import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';
import '../../widgets/redesign/full_bleed_scaffold.dart';
import '../../widgets/redesign/primary_button.dart';
import '../../widgets/redesign/sound_service_logo.dart';

/// Экран "Нет подключения к интернету" (Figma node 1:1150) — показывается,
/// когда нет сети при старте и ещё нет ни одного закешированного трека.
class OfflineNoTracksWidget extends StatelessWidget {
  const OfflineNoTracksWidget({
    super.key,
    required this.isRetrying,
    required this.onRetry,
  });

  final bool isRetrying;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return FullBleedScaffold(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SoundServiceLogo(),
          const SizedBox(height: 90),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 416),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 64,
                  height: 64,
                  child: SvgPicture.asset('assets/icon/wifi_off.svg'),
                ),
                const SizedBox(height: RSpacing.xl),
                const Text(
                  'Нет подключения к интернету',
                  style: RText.screenTitle,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: RSpacing.md),
                const Text(
                  'Треки еще не загружены. Подключитесь к '
                  'интернету и нажмите "Повторить"',
                  style: RText.body,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: RSpacing.xl),
                PrimaryButton(
                  label: 'Повторить',
                  isLoading: isRetrying,
                  onPressed: onRetry,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
