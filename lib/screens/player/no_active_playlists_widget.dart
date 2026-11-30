import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';
import '../../widgets/redesign/full_bleed_scaffold.dart';
import '../../widgets/redesign/sound_service_logo.dart';

/// Экран "Нет активных плейлистов" (Figma node 1:1348) — показывается, когда
/// в расписании сейчас нет плейлистов для воспроизведения.
///
/// [NoActivePlaylistsWidget.emptyTracks] — тот же экран для случая, когда
/// активный плейлист есть, но треков в нём нет (пустой или всё в ЧС).
class NoActivePlaylistsWidget extends StatelessWidget {
  const NoActivePlaylistsWidget({
    super.key,
    this.title = 'Нет активных плейлистов',
    this.message = 'Проверьте расписание в вашем личном кабинете',
  });

  const NoActivePlaylistsWidget.emptyTracks({super.key})
    : title = 'В плейлисте нет треков',
      message =
          'Сейчас по расписанию активен плейлист без треков. Добавьте треки '
          'в личном кабинете — плеер начнёт играть автоматически';

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return FullBleedScaffold(
      padding: const EdgeInsets.fromLTRB(36, 36, 36, 24),
      child: Column(
        // Без Expanded/Spacer — тот же контейнер скроллится при нехватке
        // места, а Spacer внутри SingleChildScrollView падает с "unbounded
        // height" (уже ловили это на карточке плеера).
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const SoundServiceLogo(),
          Column(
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
                    child: SvgPicture.asset('assets/icon/no_playlists.svg'),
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
            ],
          ),
          const _InfoToast(),
        ],
      ),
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
              'Плейлисты будут автоматически активироваться согласно расписанию',
              style: RText.toastText,
            ),
          ),
        ],
      ),
    );
  }
}
