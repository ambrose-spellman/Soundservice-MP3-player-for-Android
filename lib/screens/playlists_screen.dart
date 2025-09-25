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
          // Кнопка очистки кеша
          IconButton(
            icon: const Icon(Icons.clear_all, color: AppColors.textPrimary),
            onPressed: () => _showClearCacheDialog(context),
            tooltip: 'Очистить кеш',
          ),
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          final playlists = provider.playlists;
          final currentPlaylist = provider.currentPlaylist;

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

              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                color: isCurrent
                    ? AppColors.accent.withOpacity(0.2)
                    : AppColors.cardBackground,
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
                      Text(
                        '${playlist.startTime} - ${playlist.endTime}',
                        style: const TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                      if (isActive)
                        const Text(
                          'Активен сейчас',
                          style: TextStyle(
                            color: AppColors.accent,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                    ],
                  ),
                  trailing: isCurrent
                      ? const Icon(Icons.play_arrow, color: AppColors.accent)
                      : null,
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

  // Диалог подтверждения очистки кеша
  void _showClearCacheDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          backgroundColor: AppColors.cardBackground,
          title: const Text(
            'Очистить кеш',
            style: TextStyle(color: AppColors.textPrimary),
          ),
          content: const Text(
            'Это действие удалит все скачанные треки и заново загрузит плейлисты с сервера. Продолжить?',
            style: TextStyle(color: AppColors.textSecondary),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text(
                'Отмена',
                style: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            TextButton(
              onPressed: () async {
                Navigator.of(context).pop();
                await _clearCache(context);
              },
              child: const Text(
                'Очистить',
                style: TextStyle(color: AppColors.accent),
              ),
            ),
          ],
        );
      },
    );
  }

  // Очистка кеша
  Future<void> _clearCache(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);

    try {
      // Показываем индикатор загрузки
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (BuildContext context) {
          return const AlertDialog(
            backgroundColor: AppColors.cardBackground,
            content: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(color: AppColors.accent),
                SizedBox(width: 16),
                Text(
                  'Очистка кеша...',
                  style: TextStyle(color: AppColors.textPrimary),
                ),
              ],
            ),
          );
        },
      );

      await provider.clearCacheAndSync();

      // Закрываем диалог загрузки
      Navigator.of(context).pop();

      // Показываем сообщение об успехе
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Кеш очищен успешно'),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 2),
        ),
      );
    } catch (e) {
      // Закрываем диалог загрузки
      Navigator.of(context).pop();

      // Показываем ошибку
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Ошибка очистки кеша: $e'),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }
}
