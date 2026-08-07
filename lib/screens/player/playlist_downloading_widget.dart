import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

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
    return Padding(
      padding: const EdgeInsets.all(RSpacing.lg),
      child: Column(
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
            child: SizedBox(
              height: 48,
              child: Stack(
                children: [
                  ClipRRect(
                    borderRadius: RRadius.mdBr,
                    child: Container(
                      decoration: const BoxDecoration(color: RColors.border),
                      child: FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: _progress == 0 ? 0.001 : _progress,
                        child: CustomPaint(painter: _StripePainter()),
                      ),
                    ),
                  ),
                  Center(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(
                            text: 'Скачано',
                            style: RText.timeLabel,
                          ),
                          const TextSpan(text: ' · ', style: RText.timeLabel),
                          TextSpan(
                            text: '$downloadedCount из $requiredCount',
                            style: RText.timeLabel.copyWith(
                              color: RColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: RSpacing.lg),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: RSpacing.lg,
              vertical: RSpacing.md,
            ),
            decoration: BoxDecoration(
              color: RColors.border,
              borderRadius: RRadius.mdBr,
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
        ],
      ),
    );
  }
}

/// Диагональные полосы поверх заполненной части прогресс-бара — как в
/// Figma-макете (decorative "активность скачивания").
class _StripePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.06)
      ..strokeWidth = 8;
    const gap = 16.0;
    for (double x = -size.height; x < size.width; x += gap) {
      canvas.drawLine(
        Offset(x, size.height),
        Offset(x + size.height, 0),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _StripePainter oldDelegate) => false;
}
