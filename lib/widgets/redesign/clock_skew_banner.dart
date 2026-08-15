import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../providers/app_provider.dart';
import '../../theme/redesign_tokens.dart';

/// Предупреждение "Некорректные дата и время на устройстве" — показывается,
/// когда фоновый запрос к серверу падает на проверке TLS-сертификата (см.
/// ApiService.onClockSkewDetected / ScheduleService.clockSkewDetected).
/// В отличие от того же текста на экране авторизации (AuthManager —
/// показывается только при явной попытке входа), это работает и для уже
/// авторизованной сессии в фоне — раньше такие сбои там были полностью
/// не видны пользователю.
class ClockSkewBanner extends StatelessWidget {
  const ClockSkewBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        if (!provider.scheduleService.clockSkewDetected) {
          return const SizedBox.shrink();
        }
        return Container(
          constraints: const BoxConstraints(maxWidth: 320),
          padding: const EdgeInsets.symmetric(
            horizontal: RSpacing.lg,
            vertical: RSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: RColors.errorSurface,
            borderRadius: RRadius.smBr,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: SvgPicture.asset(
                  'assets/icon/warning.svg',
                  colorFilter: const ColorFilter.mode(
                    RColors.accent,
                    BlendMode.srcIn,
                  ),
                ),
              ),
              const SizedBox(width: RSpacing.sm),
              const Expanded(
                child: Text(
                  'Некорректные дата и время на устройстве. Проверьте '
                  'системные часы',
                  style: RText.toastText,
                ),
              ),
              Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: RRadius.smBr,
                  onTap: provider.scheduleService.dismissClockSkewWarning,
                  child: const Padding(
                    padding: EdgeInsets.all(RSpacing.xs),
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: _CloseIcon(),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _CloseIcon extends StatelessWidget {
  const _CloseIcon();

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      'assets/icon/close.svg',
      colorFilter: const ColorFilter.mode(
        RColors.accent,
        BlendMode.srcIn,
      ),
    );
  }
}
