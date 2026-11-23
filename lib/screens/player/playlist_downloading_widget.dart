import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/breakpoints.dart';
import '../../theme/redesign_tokens.dart';
import '../../widgets/redesign/shimmer_progress_bar.dart';

/// Экран "Подготовка плейлиста" (Figma node 1:1040) — панель контента (с
/// сайдбаром, в отличие от самого первого запуска), показывается пока
/// скачиваются первые треки.
///
/// "N из M" — это агрегированный счётчик по объединённому пулу треков со
/// ВСЕХ активных плейлистов сразу (см. AppProvider._countDownloadedTracks),
/// а не одного конкретного плейлиста — надёжного единого имени/обложки
/// плейлиста в этот момент нет (у модели Playlist вообще нет поля обложки,
/// currentActivePlaylist может быть null или не отражать реальный микс).
/// Поэтому заголовок — статичный "Плейлист", без попытки показать реальное
/// название или обложку.
class PlaylistDownloadingWidget extends StatelessWidget {
  final int downloadedCount;
  final int requiredCount;
  final int bytesReceived;
  final int bytesTotal;

  const PlaylistDownloadingWidget({
    super.key,
    required this.downloadedCount,
    required this.requiredCount,
    this.bytesReceived = 0,
    this.bytesTotal = 0,
  });

  double get _progress {
    if (requiredCount <= 0) return 0.0;
    if (bytesTotal > 0) {
      return ((downloadedCount + bytesReceived / bytesTotal) / requiredCount)
          .clamp(0.0, 1.0);
    }
    return (downloadedCount / requiredCount).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    // Скролл — страховка для низких окон (ТВ 960x540, телефон в ландшафте);
    // на телефоне блок по центру по вертикали, на широком — сверху, как в
    // макете.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : 0,
          ),
          child: Align(
            alignment: context.isCompact
                ? Alignment.center
                : Alignment.topCenter,
            child: _buildContent(),
          ),
        ),
      ),
    );
  }

  Widget _buildContent() {
    return Padding(
      padding: const EdgeInsets.all(RSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            height: 40,
            child: Center(
              child: Text('Подготовка плейлиста', style: RText.sectionLabel),
            ),
          ),
          const SizedBox(height: RSpacing.lg),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                // 160 вместо 220 из Figma — как и с обложкой трека, реальная
                // высота текста (Manrope) больше расчётной, режем по месту,
                // чтобы гарантированно влезало без скролла.
                width: 160,
                height: 160,
                decoration: BoxDecoration(
                  color: RColors.overlayLight,
                  borderRadius: RRadius.xlBr,
                ),
                child: Center(
                  child: SizedBox(
                    width: 32,
                    height: 32,
                    child: SvgPicture.asset('assets/icon/download.svg'),
                  ),
                ),
              ),
              const SizedBox(height: RSpacing.md),
              const Text('Плейлист', style: RText.playlistTitle),
            ],
          ),
          const SizedBox(height: RSpacing.lg),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 572),
            child: ShimmerProgressBar(
              downloaded: downloadedCount,
              total: requiredCount,
              progress: _progress,
            ),
          ),
          const SizedBox(height: RSpacing.lg),
          SizedBox(
            width: double.infinity,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: RSpacing.lg,
                vertical: RSpacing.md,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: SvgPicture.asset('assets/icon/warning.svg'),
                  ),
                  const SizedBox(width: RSpacing.sm),
                  const Flexible(
                    child: Text(
                      'Воспроизведение начнется автоматически после загрузки '
                      'песен',
                      style: RText.infoBanner,
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
