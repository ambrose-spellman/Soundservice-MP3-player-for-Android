import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import '../../services/schedule_service.dart';

class PlaylistDownloadCard extends StatelessWidget {
  final Playlist playlist;
  final int downloaded;
  final int total;
  final ScheduleService scheduleService;

  const PlaylistDownloadCard({
    super.key,
    required this.playlist,
    required this.downloaded,
    required this.total,
    required this.scheduleService,
  });

  @override
  Widget build(BuildContext context) {
    // Используем глобальный прогресс скачивания, если идет скачивание
    final currentProgress = scheduleService.isDownloading
        ? (scheduleService.downloadCurrent ?? 0)
        : downloaded;
    final totalProgress = scheduleService.isDownloading
        ? (scheduleService.downloadTotal ?? total)
        : total;

    return Padding(
      padding: const EdgeInsets.all(24.0),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          LinearProgressIndicator(
            value: totalProgress > 0
                ? (currentProgress > totalProgress
                      ? 1.0
                      : currentProgress / totalProgress)
                : 0,
            backgroundColor: AppColors.divider,
            color: AppColors.accent,
            minHeight: 8,
          ),
          const SizedBox(height: 16),
          Text(
            'Плейлист загружается, недоступен к проигрыванию',
            style: TextStyle(
              color: Colors.grey,
              fontSize: 18,
              fontWeight: FontWeight.w500,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'Загружено: $currentProgress из $totalProgress',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: AppColors.accent),
          ),
        ],
      ),
    );
  }
}
