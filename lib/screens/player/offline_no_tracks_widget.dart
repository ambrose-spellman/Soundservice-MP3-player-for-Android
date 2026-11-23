import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/breakpoints.dart';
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
    this.clockSkewDetected = false,
  });

  final bool isRetrying;
  final VoidCallback onRetry;

  /// true, если офлайн-состояние вызвано TLS-сертификатом, упавшим из-за
  /// неверных даты/времени устройства (см. ScheduleService.clockSkewDetected
  /// / ApiService.onClockSkewDetected), а не реальным отсутствием сети —
  /// реальный кейс с устройства: пользователь сбил часы, здесь показывало
  /// "Нет подключения к интернету", хотя интернет работал и до, и после.
  final bool clockSkewDetected;

  @override
  Widget build(BuildContext context) {
    return FullBleedScaffold(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SoundServiceLogo(),
          SizedBox(height: context.isCompact ? 48 : 90),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 416),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 64,
                  height: 64,
                  child: SvgPicture.asset(
                    clockSkewDetected
                        ? 'assets/icon/warning.svg'
                        : 'assets/icon/wifi_off.svg',
                  ),
                ),
                const SizedBox(height: RSpacing.xl),
                Text(
                  clockSkewDetected
                      ? 'Некорректные дата и время на устройстве'
                      : 'Нет подключения к интернету',
                  style: RText.screenTitle,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: RSpacing.md),
                Text(
                  clockSkewDetected
                      ? 'Проверьте системные часы и нажмите "Повторить"'
                      : 'Треки еще не загружены. Подключитесь к '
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
