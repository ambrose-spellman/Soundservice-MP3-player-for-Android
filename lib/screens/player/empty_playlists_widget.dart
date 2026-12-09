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
  const EmptyPlaylistsWidget({super.key})
    : title = 'Нет плейлистов',
      message = 'На вашем аккаунте пока нет плейлистов. Добавьте их '
          'в личном кабинете.',
      hint = 'После добавления плейлисты появятся здесь автоматически';

  /// Активный по расписанию плейлист есть, но треков в нём нет (пустой или
  /// всё в ЧС). Тоже внутри навигации: раньше этот экран рисовался на весь
  /// экран без единой кнопки — оператор не мог ни выйти, ни открыть
  /// настройки, а «Назад» закрывал приложение.
  const EmptyPlaylistsWidget.emptyTracks({super.key})
    : title = 'В плейлисте нет треков',
      message = 'Сейчас по расписанию активен плейлист без треков. Добавьте '
          'треки в личном кабинете — плеер начнёт играть автоматически',
      hint = 'Плейлисты будут автоматически активироваться согласно расписанию';

  final String title;
  final String message;
  final String hint;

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
                    Text(
                      title,
                      style: RText.screenTitle,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: RSpacing.md),
                    Text(
                      message,
                      style: RText.body,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: RSpacing.xl),
                    _InfoToast(text: hint),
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
  const _InfoToast({required this.text});

  final String text;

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
          Flexible(
            child: Text(text, style: RText.toastText),
          ),
        ],
      ),
    );
  }
}
