import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../constants/colors.dart';
import '../widgets/refresh_overlay.dart';
import '../models/playlist.dart';
import 'player/playlist_tracks_modal.dart';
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
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return RefreshOverlay(
          message: 'Обновление плейлистов...',
          isLoading: provider.isRefreshingPlaylists,
          child: Scaffold(
            backgroundColor: AppColors.primaryBackground,
            appBar: AppBar(
              backgroundColor: AppColors.primaryBackground,
              elevation: 0,
              leading: IconButton(
                icon: const Icon(
                  Icons.arrow_back,
                  color: AppColors.textPrimary,
                ),
                onPressed: () => Navigator.of(context).pop(),
                tooltip: 'Назад',
              ),
              title: const Text(
                'Плейлисты',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              actions: const [],
            ),
            body: Builder(
              builder: (context) {
                final playlists =
                    provider.playlists; // Показываем все плейлисты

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

                return Column(
                  children: [
                    _buildPlaybackModeBanner(
                      isRandom: provider.scheduleService.isSongRandomMode,
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                        physics: const AlwaysScrollableScrollPhysics(),
                        itemCount: playlists.length,
                        itemBuilder: (context, index) {
                          final playlist = playlists[index];
                          return _buildPlaylistCard(
                            context,
                            provider,
                            playlist,
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }

  /// Показывает порядок воспроизведения, который пришёл с сервера. Меняется
  /// редко — настройка обновляется при старте плеера и не чаще раза в сутки
  /// в фоне (чтобы не дёргать сервер каждую минуту).
  Widget _buildPlaybackModeBanner({required bool isRandom}) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: AppColors.accent.withOpacity(0.25),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(
            isRandom ? Icons.shuffle : Icons.format_list_numbered,
            color: AppColors.accent,
            size: 18,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: RichText(
              text: TextSpan(
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 13,
                ),
                children: [
                  const TextSpan(text: 'Порядок воспроизведения: '),
                  TextSpan(
                    text: isRandom ? 'случайный' : 'по очереди',
                    style: const TextStyle(
                      color: AppColors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Tooltip(
            message: 'Настройка приходит с сервера',
            child: const Icon(
              Icons.cloud_outlined,
              size: 16,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlaylistCard(
    BuildContext context,
    AppProvider provider,
    Playlist playlist,
  ) {
    final now = provider.scheduleService.getNowSynced();
    final isActive = playlist.isActiveAt(now);
    final downloadedCount = provider.scheduleService.getPlaylistDownloadedCount(
      playlist.id,
    );
    final totalCount = provider.scheduleService.getPlaylistTotalCount(
      playlist.id,
    );

    // Вычисляем прогресс загрузки (0.0 - 1.0)
    final progress = totalCount > 0 ? downloadedCount / totalCount : 0.0;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: isActive
            ? AppColors.accent.withOpacity(0.1)
            : AppColors.cardBackground,
        borderRadius: BorderRadius.circular(12),
        border: isActive
            ? Border.all(color: AppColors.accent, width: 1.5)
            : null,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.1),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openPlaylistTracks(context, provider, playlist),
        child: Tooltip(
          message: 'Открыть список треков плейлиста',
          child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Первый ряд: Название плейлиста и тег статуса
              Row(
                children: [
                  Expanded(
                    child: Text(
                      playlist.name,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: isActive
                          ? AppColors.accent
                          : AppColors.textSecondary,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Text(
                      isActive ? 'Активен' : 'Не активен',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Второй ряд: Время работы и иконка информации
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${playlist.startTime} - ${playlist.endTime}',
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.info_outline,
                      color: AppColors.textSecondary,
                      size: 18,
                    ),
                    onPressed: () =>
                        _showPlaylistInfo(context, provider, playlist),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    tooltip: 'Информация о плейлисте',
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Третий ряд: Прогресс загрузки и прогресс-бар
              Row(
                children: [
                  Text(
                    'Скачано: $downloadedCount из $totalCount',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),

              // Прогресс-бар
              Container(
                height: 3,
                decoration: BoxDecoration(
                  color: AppColors.textSecondary.withOpacity(0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
                child: FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: progress,
                  child: Container(
                    decoration: BoxDecoration(
                      color: AppColors.accent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ],
          ),
          ),
        ),
      ),
    );
  }

  void _showPlaylistInfo(
    BuildContext context,
    AppProvider provider,
    Playlist playlist,
  ) {
    final now = provider.scheduleService.getNowSynced();
    final isActive = playlist.isActiveAt(now);
    final downloadedCount = provider.scheduleService.getPlaylistDownloadedCount(
      playlist.id,
    );
    final totalCount = provider.scheduleService.getPlaylistTotalCount(
      playlist.id,
    );

    // Debug: log all isActiveAt checks
    final nowMinutes = now.hour * 60 + now.minute;
    final startParts = playlist.startTime.split(':');
    final endParts = playlist.endTime.split(':');
    final startMinutes = int.parse(startParts[0]) * 60 + int.parse(startParts[1]);
    final endMinutes = int.parse(endParts[0]) * 60 + int.parse(endParts[1]);
    final weekdayApi = now.weekday - 1;
    debugPrint('[PlaylistInfo] ${playlist.name}: now=${now.hour}:${now.minute.toString().padLeft(2,'0')} (${now.weekday} → api=$weekdayApi), '
      'time=$nowMinutes, start=$startMinutes, end=$endMinutes, '
      'days=${playlist.days}, startDate=${playlist.startDate}, endDate=${playlist.endDate}, '
      'isActive=$isActive');

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.cardBackground,
        title: Text(
          playlist.name,
          style: const TextStyle(color: AppColors.textPrimary),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Время: ${playlist.startTime} - ${playlist.endTime}',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 8),
            Text(
              'Статус: ${isActive ? 'Активен' : 'Неактивен'}',
              style: TextStyle(
                color: isActive ? AppColors.accent : AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Скачано: $downloadedCount/$totalCount треков',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 8),
            Text(
              'Дни: ${_formatDays(playlist.days)}',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 8),
            Text(
              'Период: ${playlist.startDate} — ${playlist.endDate}',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 4),
            Text(
              'Сейчас (сервер): ${now.hour}:${now.minute.toString().padLeft(2, '0')} '
              'день недели: ${['Пн','Вт','Ср','Чт','Пт','Сб','Вс'][weekdayApi]}',
              style: TextStyle(
                fontSize: 12,
                color: Colors.grey[500],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text(
              'Закрыть',
              style: TextStyle(color: AppColors.accent),
            ),
          ),
          // Убрана кнопка "Воспроизвести" - плейлисты переключаются только по расписанию
        ],
      ),
    );
  }

  void _openPlaylistTracks(
    BuildContext context,
    AppProvider provider,
    Playlist playlist,
  ) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.cardBackground,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => PlaylistTracksModal(
        playlist: playlist,
        currentTrack: provider.currentTrack,
      ),
    );
  }

  String _formatDays(List<int> days) {
    const dayNames = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
    return days.map((day) => dayNames[day]).join(', ');
  }

  // Метод _playPlaylist удален - плейлисты переключаются только по расписанию

  Future<void> _refreshPlaylists(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);

    // Защита от повторных нажатий
    if (provider.isRefreshingPlaylists) {
      debugPrint(
        '[PlaylistsScreen] Refresh already in progress, ignoring request',
      );
      return;
    }

    try {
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

      // Обновляем плейлисты - шторка покажется автоматически
      await provider.refreshPlaylists();

      // Принудительно обновляем UI для пересчета активности плейлистов
      if (context.mounted) {
        setState(() {});
      }

      // Показываем уведомление об успешном обновлении
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Плейлисты обновлены'),
            backgroundColor: AppColors.accent,
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      debugPrint('[PlaylistsScreen] Error during refresh: $e');
      // Показываем ошибку пользователю
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка обновления: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }
}
