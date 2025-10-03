import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../constants/colors.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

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
          // Кнопка обновления плейлистов
          IconButton(
            icon: const Icon(Icons.refresh, color: AppColors.textPrimary),
            onPressed: () => _refreshPlaylists(context),
            tooltip: 'Обновить плейлисты',
          ),
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          final playlists = provider.playlists;

          if (playlists.isEmpty) {
            return const Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.queue_music,
                    size: 64,
                    color: AppColors.textSecondary,
                  ),
                  SizedBox(height: 16),
                  Text(
                    'Нет плейлистов',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                    ),
                  ),
                ],
              ),
            );
          }

          return ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: playlists.length,
            itemBuilder: (context, index) {
              final playlist = playlists[index];
              return _buildPlaylistCard(context, provider, playlist);
            },
          );
        },
      ),
    );
  }

  Widget _buildPlaylistCard(
    BuildContext context,
    AppProvider provider,
    dynamic playlist,
  ) {
    final now = provider.scheduleService.getNowSynced();
    final isActive = playlist.isActiveAt(now);
    final isCurrentPlaylist = provider.currentPlaylist?.id == playlist.id;
    final isPlaying = provider.scheduleService.audioService.playing;
    final downloadedCount = provider.scheduleService.getPlaylistDownloadedCount(
      playlist.id,
    );
    final totalCount = provider.scheduleService.getPlaylistTotalCount(
      playlist.id,
    );
    final progress = totalCount > 0 ? downloadedCount / totalCount : 0.0;

    // Определяем статус плейлиста
    String statusText;
    Color statusColor;
    if (isCurrentPlaylist && isPlaying) {
      statusText = 'Играет';
      statusColor = AppColors.accent;
    } else if (isActive) {
      statusText = 'Активен';
      statusColor = AppColors.accent;
    } else {
      statusText = 'Не активен';
      statusColor = AppColors.textSecondary;
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: (isCurrentPlaylist && isPlaying)
              ? AppColors.accent
              : Colors.transparent,
          width: 2,
        ),
      ),
      child: InkWell(
        onTap: isActive
            ? () => _playPlaylist(context, provider, playlist)
            : null,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Заголовок плейлиста
              Row(
                children: [
                  Expanded(
                    child: Text(
                      playlist.name,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  // Статус плейлиста
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: statusColor.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Text(
                      statusText,
                      style: TextStyle(
                        color: statusColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Время активности
              Text(
                '${playlist.startTime} - ${playlist.endTime}',
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 12),

              // Прогресс скачивания
              Row(
                children: [
                  Text(
                    'Скачано: $downloadedCount из $totalCount',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 14,
                    ),
                  ),
                  const Spacer(),
                  if (downloadedCount > 0)
                    Icon(Icons.check_circle, color: AppColors.accent, size: 16),
                ],
              ),
              const SizedBox(height: 8),

              // Прогресс-бар
              LinearProgressIndicator(
                value: progress,
                backgroundColor: AppColors.textSecondary.withOpacity(0.2),
                valueColor: AlwaysStoppedAnimation<Color>(
                  isActive ? AppColors.accent : AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _playPlaylist(
    BuildContext context,
    AppProvider provider,
    dynamic playlist,
  ) {
    provider.updateCurrentPlaylist(force: playlist);
    Navigator.of(context).pop();
  }

  Future<void> _refreshPlaylists(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Нет подключения к интернету'),
            backgroundColor: Colors.red,
            duration: Duration(seconds: 3),
          ),
        );
      }
      return;
    }

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
              SizedBox(width: 12),
              Text('Обновление плейлистов...'),
            ],
          ),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 30),
        ),
      );
    }

    await provider.refreshPlaylists();

    if (context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Плейлисты обновлены'),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }
}
