import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../constants/colors.dart';
import 'blacklist_screen.dart';

class PlaylistsScreen extends StatefulWidget {
  const PlaylistsScreen({super.key});

  @override
  State<PlaylistsScreen> createState() => _PlaylistsScreenState();
}

class _PlaylistsScreenState extends State<PlaylistsScreen> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.primaryBackground,
      appBar: AppBar(
        backgroundColor: AppColors.primaryBackground,
        elevation: 0,
        title: Text(
          'Плейлисты',
          style: Theme.of(context).textTheme.titleLarge?.copyWith(
            color: AppColors.textPrimary,
            fontWeight: FontWeight.bold,
          ),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          // Кнопка черного списка
          Consumer<AppProvider>(
            builder: (context, provider, child) {
              final blacklistedCount = provider.getBlacklistedTracks().length;
              return Stack(
                children: [
                  IconButton(
                    icon: const Icon(Icons.block),
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (context) => const BlacklistScreen(),
                        ),
                      );
                    },
                    tooltip: 'Черный список',
                  ),
                  if (blacklistedCount > 0)
                    Positioned(
                      right: 8,
                      top: 8,
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: AppColors.accent,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        constraints: const BoxConstraints(
                          minWidth: 16,
                          minHeight: 16,
                        ),
                        child: Text(
                          '$blacklistedCount',
                          style: const TextStyle(
                            color: AppColors.primaryBackground,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          return StreamBuilder<Map<int, int>>(
            stream: provider.scheduleService.downloadProgressStream,
            initialData: {},
            builder: (context, progressSnapshot) {
              if (provider.playlists.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24.0),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.library_music,
                          size: 80,
                          color: AppColors.textSecondary,
                        ),
                        const SizedBox(height: 24),
                        Text(
                          'Нет плейлистов',
                          style: Theme.of(context).textTheme.headlineMedium,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Плейлисты будут загружены после авторизации.',
                          style: Theme.of(context).textTheme.bodyMedium,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                );
              }

              return ListView.builder(
                padding: const EdgeInsets.all(16.0),
                itemCount: provider.playlists.length,
                itemBuilder: (context, index) {
                  final playlist = provider.playlists[index];
                  final isActive =
                      provider.scheduleService.currentActivePlaylist?.id ==
                      playlist.id;
                  final isSelected =
                      provider.currentPlaylist?.id == playlist.id;
                  final totalCount = playlist.tracks.length;

                  // Получаем актуальный счетчик из стрима или из памяти
                  final downloadedCount =
                      progressSnapshot.data?[playlist.id] ??
                      provider.scheduleService.getPlaylistDownloadedCount(
                        playlist.id,
                      );

                  final isReady = provider.scheduleService
                      .isPlaylistReadyToPlay(playlist.id);
                  final isDownloading =
                      provider.scheduleService.isDownloading &&
                      provider.scheduleService.currentDownloadingPlaylist?.id ==
                          playlist.id;
                  final progress = totalCount > 0
                      ? downloadedCount / totalCount
                      : 0.0;

                  // Определяем цвет бордера и иконки
                  Color borderColor = Colors.transparent;
                  Color iconColor = AppColors.textSecondary;
                  Color iconBackgroundColor = AppColors.textSecondary
                      .withValues(alpha: 0.1);
                  IconData iconData = Icons.queue_music;

                  if (isActive) {
                    // Активный плейлист (по расписанию)
                    borderColor = AppColors.accent;
                    iconColor = AppColors.primaryBackground;
                    iconBackgroundColor = AppColors.accent;
                    iconData = Icons.play_arrow;
                  } else if (isSelected) {
                    // Выбранный плейлист (пользователем)
                    borderColor = AppColors.accent.withValues(alpha: 0.6);
                    iconColor = AppColors.accent;
                    iconBackgroundColor = AppColors.accent.withValues(
                      alpha: 0.1,
                    );
                    iconData = Icons.queue_music;
                  }

                  return Card(
                    margin: const EdgeInsets.only(bottom: 12.0),
                    color: AppColors.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: borderColor, width: 2),
                    ),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      leading: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: iconBackgroundColor,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Icon(iconData, color: iconColor, size: 24),
                      ),
                      title: Text(
                        playlist.name,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(
                              color: AppColors.textPrimary,
                              fontWeight: (isActive || isSelected)
                                  ? FontWeight.bold
                                  : FontWeight.w500,
                            ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 4),
                          // Всегда показываем общее количество треков
                          Text(
                            '$totalCount треков',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: AppColors.textSecondary),
                          ),
                          const SizedBox(height: 4),
                          // Всегда показываем счетчик скачанных треков
                          Row(
                            children: [
                              Icon(
                                downloadedCount > 0
                                    ? (isReady
                                          ? Icons.check_circle
                                          : Icons.download_done)
                                    : Icons.download,
                                size: 14,
                                color: downloadedCount > 0
                                    ? (isReady
                                          ? AppColors.accent
                                          : AppColors.textSecondary)
                                    : AppColors.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '$downloadedCount/$totalCount',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: downloadedCount > 0
                                          ? (isReady
                                                ? AppColors.accent
                                                : AppColors.textPrimary)
                                          : AppColors.textSecondary,
                                      fontWeight: downloadedCount > 0
                                          ? FontWeight.w600
                                          : FontWeight.normal,
                                    ),
                              ),
                            ],
                          ),
                          // Всегда показываем линейный прогресс бар
                          if (totalCount > 0) ...[
                            const SizedBox(height: 6),
                            LinearProgressIndicator(
                              value: progress,
                              backgroundColor: AppColors.textSecondary
                                  .withValues(alpha: 0.2),
                              valueColor: AlwaysStoppedAnimation<Color>(
                                isReady
                                    ? AppColors.accent
                                    : (isDownloading
                                          ? AppColors.accent
                                          : AppColors.textSecondary),
                              ),
                              minHeight: 4,
                            ),
                          ],
                        ],
                      ),
                      trailing: isActive
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.accent,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                'АКТИВЕН',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: AppColors.primaryBackground,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 10,
                                    ),
                              ),
                            )
                          : Icon(
                              Icons.arrow_forward_ios,
                              color: AppColors.textSecondary,
                              size: 16,
                            ),
                      onTap: () {
                        if (!isActive) {
                          // Переключаем плейлист
                          provider.updateCurrentPlaylist(force: playlist);

                          // Закрываем экран плейлистов
                          Navigator.of(context).pop();
                        }
                      },
                    ),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }
}
