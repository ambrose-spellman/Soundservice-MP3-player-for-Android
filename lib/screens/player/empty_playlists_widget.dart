import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

/// «Нет плейлистов» — на аккаунте вообще нет плейлистов. В отличие от
/// «Нет активных плейлистов» (полноэкранный, Figma node 1:1348) рисуется
/// внутри NavigationPanel: оператору нужны Настройки (выход, код точки),
/// пока плейлисты не добавлены. Визуал — тот же, что у NoActivePlaylists.
///
/// Раньше текст отсылал к кнопке «Обновить», которой нигде нет; на деле
/// расписание перепроверяется раз в минуту (ScheduleService
/// _playlistCheckTimer) и экран сам сменится плеером.
class EmptyPlaylistsWidget extends StatelessWidget {
  const EmptyPlaylistsWidget({super.key});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(RSpacing.lg),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight.isFinite
                  ? constraints.maxHeight - RSpacing.lg * 2
                  : 0,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 416),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: RColors.border,
                        borderRadius: RRadius.mdBr,
                      ),
                      child: Center(
                        child: SizedBox(
                          width: 28,
                          height: 28,
                          child: SvgPicture.asset(
                            'assets/icon/no_playlists.svg',
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: RSpacing.xl),
                    const Text(
                      'Нет плейлистов',
                      style: RText.screenTitle,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: RSpacing.md),
                    const Text(
                      'На вашем аккаунте пока нет плейлистов. Добавьте их '
                      'в личном кабинете.',
                      style: RText.body,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: RSpacing.xl),
                    const _InfoToast(),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _InfoToast extends StatelessWidget {
  const _InfoToast();

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 320),
      padding: const EdgeInsets.symmetric(
        horizontal: RSpacing.lg,
        vertical: RSpacing.md,
      ),
      decoration: BoxDecoration(
        color: RColors.toastSurface,
        borderRadius: RRadius.smBr,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: SizedBox(
              width: 16,
              height: 16,
              child: SvgPicture.asset('assets/icon/info.svg'),
            ),
          ),
          const SizedBox(width: RSpacing.sm),
          const Flexible(
            child: Text(
              'После добавления плейлисты появятся здесь автоматически',
              style: RText.toastText,
            ),
          ),
        ],
      ),
    );
  }
}
