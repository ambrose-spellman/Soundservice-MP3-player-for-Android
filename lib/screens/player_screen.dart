import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../screens/player/play_pause_button.dart';
import '../screens/player/streaming_player_progress_bar.dart'; // Используем потоковый прогресс-бар
import '../screens/player/current_track_info.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/playlists_screen.dart';

class PlayerScreen extends StatelessWidget {
  const PlayerScreen({super.key});

  // Проверяем, нужно ли показывать экран "нет интернета"
  bool _shouldShowNoInternetScreen(AppProvider provider) {
    // Показываем экран только если:
    // 1. Есть сообщение об ошибке
    // 2. Нет текущего плейлиста ИЛИ нет треков в кеше
    if (provider.currentPlaylist == null) {
      return true;
    }

    // Проверяем, есть ли треки в кеше для текущего плейлиста
    final currentPlaylist = provider.currentPlaylist!;
    final hasCachedTracks = currentPlaylist.tracks.any(
      (track) => track.localPath != null && track.localPath!.isNotEmpty,
    );

    return !hasCachedTracks;
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        final isPlaylistSwitching = provider.isPlaylistSwitching;

        // Показываем сообщение об ошибке только если нет треков в кеше
        if (provider.errorMessage != null &&
            _shouldShowNoInternetScreen(provider)) {
          return Scaffold(
            backgroundColor: AppColors.primaryBackground,
            appBar: AppBar(
              backgroundColor: AppColors.primaryBackground,
              elevation: 0,
              leading: Padding(
                padding: const EdgeInsets.all(8.0),
                child: Image.asset(
                  'assets/icon/app_icon.png',
                  width: 32,
                  height: 32,
                ),
              ),
              title: const Text(
                'Sound Service',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              actions: [
                IconButton(
                  icon: const Icon(Icons.logout, color: AppColors.textPrimary),
                  onPressed: () => _showLogoutDialog(context),
                  tooltip: 'Выйти',
                ),
              ],
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.wifi_off,
                      size: 64,
                      color: AppColors.textSecondary,
                    ),
                    const SizedBox(height: 24),
                    const Text(
                      'Нет интернета',
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      provider.errorMessage ??
                          'Нет интернета и нет скачанных треков',
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 16,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 32),
                    ElevatedButton.icon(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (context) => const PlaylistsScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.queue_music),
                      label: const Text('Открыть плейлисты'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.accent,
                        foregroundColor: AppColors.textPrimary,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        // Показываем лоадер только при переключении плейлистов
        if (provider.isPlaylistSwitching) {
          return Scaffold(
            backgroundColor: AppColors.primaryBackground,
            appBar: AppBar(
              backgroundColor: AppColors.primaryBackground,
              elevation: 0,
              leading: Padding(
                padding: const EdgeInsets.all(8.0),
                child: Image.asset(
                  'assets/icon/app_icon.png',
                  width: 32,
                  height: 32,
                ),
              ),
              title: const Text(
                'Sound Service',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              centerTitle: true,
            ),
            body: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const CircularProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
                    strokeWidth: 3,
                  ),
                  const SizedBox(height: 24),
                  const Text(
                    'Переключаем плейлист...',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Это займет несколько секунд',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 14,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        // Обычный интерфейс плеера
        return Scaffold(
          backgroundColor: AppColors.primaryBackground,
          appBar: AppBar(
            backgroundColor: AppColors.primaryBackground,
            elevation: 0,
            leading: Padding(
              padding: const EdgeInsets.all(8.0),
              child: Image.asset(
                'assets/icon/app_icon.png',
                width: 32,
                height: 32,
              ),
            ),
            title: const Text(
              'Sound Service',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            actions: [
              IconButton(
                icon: const Icon(
                  Icons.queue_music,
                  color: AppColors.textPrimary,
                ),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => const PlaylistsScreen(),
                    ),
                  );
                },
                tooltip: 'Плейлисты',
              ),
              IconButton(
                icon: const Icon(Icons.logout, color: AppColors.textPrimary),
                onPressed: () => _showLogoutDialog(context),
                tooltip: 'Выйти',
              ),
            ],
          ),
          body: Column(
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      // Информация о текущем треке
                      const CurrentTrackInfo(),
                      const SizedBox(height: 32),

                      // Прогресс бар - показываем только если не переключаемся
                      if (!isPlaylistSwitching) ...[
                        StreamingPlayerProgressBar(
                          positionStream: audioService.positionStream,
                          durationStream: audioService.durationStream,
                          onSeek: (position) => audioService.seek(position),
                        ),
                        const SizedBox(height: 32),
                      ],

                      // Кнопки управления - показываем только если не переключаемся
                      if (!isPlaylistSwitching) ...[
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            // Кнопка предыдущий трек
                            IconButton(
                              onPressed: () => audioService.previous(),
                              icon: const Icon(Icons.skip_previous),
                              iconSize: 32,
                              color: AppColors.textPrimary,
                              tooltip: 'Предыдущий трек',
                            ),

                            // Кнопка плей/пауза
                            PlayPauseButton(
                              audioService: audioService,
                              onPlay: () => audioService.play(),
                              onPause: () => audioService.pause(),
                              processingState:
                                  audioService.playerState.processingState,
                            ),

                            // Кнопка добавления в черный список
                            Consumer<AppProvider>(
                              builder: (context, provider, child) {
                                return IconButton(
                                  onPressed: provider.isAddingToBlacklist
                                      ? null
                                      : () => _addToBlacklist(context),
                                  icon: provider.isAddingToBlacklist
                                      ? const SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  AppColors.accent,
                                                ),
                                          ),
                                        )
                                      : const Icon(Icons.block),
                                  iconSize: 32,
                                  color: provider.isAddingToBlacklist
                                      ? AppColors.accent
                                      : AppColors.textPrimary,
                                  tooltip: provider.isAddingToBlacklist
                                      ? 'Добавление в черный список...'
                                      : 'Добавить в черный список',
                                );
                              },
                            ),
                          ],
                        ),
                      ] else ...[
                        // Показываем индикатор загрузки при переключении
                        const SizedBox(height: 32),
                        const CircularProgressIndicator(
                          valueColor: AlwaysStoppedAnimation<Color>(
                            AppColors.accent,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _addToBlacklist(BuildContext context) {
    final provider = Provider.of<AppProvider>(context, listen: false);

    // Добавляем трек в черный список (это автоматически переключит на следующий трек)
    provider.addCurrentTrackToBlacklist();

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Трек добавлен в черный список'),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _showLogoutDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => LogoutDialog(
        onLogout: () {
          // Логика выхода
          final provider = Provider.of<AppProvider>(context, listen: false);
          provider.logout();
          Navigator.of(context).pushReplacementNamed('/auth');
        },
      ),
    );
  }
}
