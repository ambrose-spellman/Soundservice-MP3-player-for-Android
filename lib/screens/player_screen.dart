import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../screens/player/play_pause_button.dart';
import '../screens/player/player_progress_bar.dart';
import '../screens/player/current_track_info.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/playlists_screen.dart';

class PlayerScreen extends StatelessWidget {
  const PlayerScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;

        // Показываем сообщение об отсутствии интернета и треков
        if (provider.isOfflineMode && provider.errorMessage != null) {
          return Scaffold(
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
              ),
              title: Row(
                children: [
                  Image.asset(
                    'assets/icon/main_logo.png',
                    width: 32,
                    height: 32,
                  ),
                  const SizedBox(width: 12),
                  const Text(
                    'Sound Service',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              actions: [
                IconButton(
                  icon: const Icon(Icons.refresh, color: AppColors.textPrimary),
                  onPressed: () => _refreshPlaylists(context),
                  tooltip: 'Обновить',
                ),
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
                      onPressed: () => _refreshPlaylists(context),
                      icon: const Icon(Icons.refresh),
                      label: const Text('Попробовать снова'),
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

        // Обычный интерфейс плеера
        return Scaffold(
          backgroundColor: AppColors.primaryBackground,
          appBar: AppBar(
            backgroundColor: AppColors.primaryBackground,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back, color: AppColors.textPrimary),
              onPressed: () => Navigator.of(context).pop(),
            ),
            title: Row(
              children: [
                Image.asset('assets/icon/main_logo.png', width: 32, height: 32),
                const SizedBox(width: 12),
                const Text(
                  'Sound Service',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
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
                icon: const Icon(Icons.refresh, color: AppColors.textPrimary),
                onPressed: () => _refreshPlaylists(context),
                tooltip: 'Обновить',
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

                      // Прогресс бар
                      PlayerProgressBar(
                        position: audioService.position,
                        duration: audioService.duration,
                        onSeek: (position) => audioService.seek(position),
                      ),
                      const SizedBox(height: 32),

                      // Кнопки управления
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

                          // Кнопка следующий трек
                          IconButton(
                            onPressed: () => audioService.next(),
                            icon: const Icon(Icons.skip_next),
                            iconSize: 32,
                            color: AppColors.textPrimary,
                            tooltip: 'Следующий трек',
                          ),

                          // Кнопка добавления в черный список
                          IconButton(
                            onPressed: () => _addToBlacklist(context),
                            icon: const Icon(Icons.block),
                            iconSize: 32,
                            color: AppColors.textPrimary,
                            tooltip: 'Добавить в черный список',
                          ),
                        ],
                      ),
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

  void _refreshPlaylists(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);
    await provider.refreshPlaylists();

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Плейлисты обновлены'),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _addToBlacklist(BuildContext context) {
    final provider = Provider.of<AppProvider>(context, listen: false);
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
