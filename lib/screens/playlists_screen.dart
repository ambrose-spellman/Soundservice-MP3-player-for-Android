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
  void initState() {
    super.initState();
    // Обновляем статус кеша при открытии экрана
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final provider = Provider.of<AppProvider>(context, listen: false);
      provider.scheduleService.refreshAllPlaylistsCacheStatus();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.primaryBackground,
      appBar: AppBar(
        backgroundColor: AppColors.primaryBackground,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text(
          'Плейлисты',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        actions: [
          // Кнопка черного списка
          Consumer<AppProvider>(
            builder: (context, provider, child) {
              final blacklistCount =
                  provider.blacklistService.blacklistedTrackIds.length;
              return Stack(
                children: [
                  IconButton(
                    icon: const Icon(Icons.block, color: AppColors.textPrimary),
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (context) => const BlacklistScreen(),
                        ),
                      );
                    },
                    tooltip: 'Черный список',
                  ),
                  if (blacklistCount > 0)
                    Positioned(
                      right: 8,
                      top: 8,
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: const BoxDecoration(
                          color: AppColors.accent,
                          shape: BoxShape.circle,
                        ),
                        constraints: const BoxConstraints(
                          minWidth: 16,
                          minHeight: 16,
                        ),
                        child: Text(
                          '$blacklistCount',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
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
          // Убираем кнопку очистки кеша
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          final playlists = provider.playlists;
          final currentPlaylist = provider.currentPlaylist;
          final scheduleService = provider.scheduleService;

          if (playlists.isEmpty) {
            return const Center(
              child: Text(
                'Нет доступных плейлистов',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 16),
              ),
            );
          }

          return ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: playlists.length,
            itemBuilder: (context, index) {
              final playlist = playlists[index];
              final isCurrent = currentPlaylist?.id == playlist.id;
              final isActive = playlist.isActiveAt(DateTime.now());

              // Получаем информацию о прогрессе скачивания
              final downloadedCount = scheduleService
                  .getPlaylistDownloadedCount(playlist.id);
              final totalCount = playlist.tracks.length;
              final progress = totalCount > 0
                  ? downloadedCount / totalCount
                  : 0.0;

              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                // Обводка плейлиста как индикатор активности
                color: isCurrent
                    ? AppColors.accent.withOpacity(0.2)
                    : AppColors.cardBackground,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: isCurrent ? AppColors.accent : Colors.transparent,
                    width: 2,
                  ),
                ),
                child: ListTile(
                  title: Text(
                    playlist.name,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontWeight: isCurrent
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Время работы
                      Text(
                        '${playlist.startTime} - ${playlist.endTime}',
                        style: const TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 4),

                      // Статус активности
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: isActive
                              ? AppColors.accent.withOpacity(0.2)
                              : AppColors.textSecondary.withOpacity(0.2),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          isActive ? 'Активен сейчас' : 'Не активен',
                          style: TextStyle(
                            color: isActive
                                ? AppColors.accent
                                : AppColors.textSecondary,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),

                      const SizedBox(height: 8),

                      // Прогресс бар скачивания
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Только счетчик без процентов
                          Text(
                            'Скачано: $downloadedCount из $totalCount',
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 11,
                            ),
                          ),
                          const SizedBox(height: 4),

                          // Прогресс бар
                          LinearProgressIndicator(
                            value: progress,
                            backgroundColor: AppColors.textSecondary
                                .withOpacity(0.2),
                            valueColor: AlwaysStoppedAnimation<Color>(
                              AppColors.accent,
                            ),
                            minHeight: 4,
                          ),
                        ],
                      ),
                    ],
                  ),
                  // Убираем trailing полностью
                  onTap: () {
                    if (isActive || isCurrent) {
                      // Используем правильный метод
                      provider.updateCurrentPlaylist(force: playlist);
                      Navigator.of(context).pop();
                    } else {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Плейлист не активен по расписанию'),
                          backgroundColor: AppColors.accent,
                          duration: Duration(seconds: 2),
                        ),
                      );
                    }
                  },
                ),
              );
            },
          );
        },
      ),
    );
  }
}
