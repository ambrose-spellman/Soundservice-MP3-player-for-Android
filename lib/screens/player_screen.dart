import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:just_audio/just_audio.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../screens/player/play_pause_button.dart';
import '../screens/player/player_progress_bar.dart';
import '../screens/player/current_track_info.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/player/playlist_tracks_modal.dart';
import '../screens/playlists_screen.dart';
import '../screens/blacklist_screen.dart';
import '../models/playlist.dart';
import 'dart:async';

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key});

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  @override
  void initState() {
    super.initState();

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      if (mounted) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        // Показываем загрузку если приложение еще инициализируется
        if (provider.isLoading) {
          return Scaffold(
            backgroundColor: AppColors.primaryBackground,
            body: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const CircularProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Загружаем плейлисты...',
                    style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final audioService = provider.scheduleService.audioService;
        final currentPlaylist = provider.currentPlaylist;

        // Проверяем готовность плейлиста к воспроизведению
        final isPlaylistReady =
            currentPlaylist != null &&
            provider.scheduleService.isPlaylistReadyToPlay(currentPlaylist.id);

        // Показываем полный плеер всегда, но с скелетоном если не готов
        return Scaffold(
          backgroundColor: AppColors.primaryBackground,
          body: Stack(
            children: [
              // Основной контент
              Column(
                children: [
                  // AppBar
                  AppBar(
                    backgroundColor: AppColors.primaryBackground,
                    elevation: 0,
                    title: Row(
                      children: [
                        Image.asset(
                          'assets/icon/app_icon.png',
                          width: 24,
                          height: 24,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Sound Service',
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(
                                color: AppColors.textPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ],
                    ),
                    actions: [
                      // Обновить
                      IconButton(
                        icon: const Icon(
                          Icons.refresh,
                          color: AppColors.textPrimary,
                        ),
                        onPressed: () {
                          provider.refreshPlaylists();
                        },
                      ),
                      // Плейлисты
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
                      ),
                      // Выход
                      IconButton(
                        icon: const Icon(
                          Icons.logout,
                          color: AppColors.textPrimary,
                        ),
                        onPressed: () {
                          showDialog(
                            context: context,
                            builder: (context) => LogoutDialog(
                              onLogout: () {
                                provider.logout();
                                Navigator.of(
                                  context,
                                ).pushReplacementNamed('/auth');
                              },
                            ),
                          );
                        },
                      ),
                    ],
                  ),

                  // Основной контент плеера
                  Expanded(
                    child: Column(
                      children: [
                        const SizedBox(height: 20),

                        // Название плейлиста (кликабельное)
                        if (currentPlaylist != null)
                          GestureDetector(
                            onTap: () {
                              showModalBottomSheet(
                                context: context,
                                isScrollControlled: true,
                                backgroundColor: Colors.transparent,
                                builder: (context) => PlaylistTracksModal(
                                  playlist: currentPlaylist,
                                  currentTrack: audioService.currentTrack,
                                ),
                              );
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.surface,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: AppColors.accent.withValues(
                                    alpha: 0.3,
                                  ),
                                  width: 1,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.queue_music,
                                    color: AppColors.accent,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    currentPlaylist.name,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          color: AppColors.accent,
                                          fontWeight: FontWeight.w500,
                                        ),
                                  ),
                                  const SizedBox(width: 4),
                                  Icon(
                                    Icons.expand_more,
                                    color: AppColors.accent,
                                    size: 16,
                                  ),
                                ],
                              ),
                            ),
                          ),

                        const SizedBox(height: 20),

                        // Информация о текущем треке (всегда показывается, с скелетоном если нужно)
                        CurrentTrackInfo(audioService: audioService),
                        const SizedBox(height: 8),

                        // Прогресс бар (показываем всегда когда плейлист готов)
                        StreamBuilder<PlayerState>(
                          stream: audioService.playerStateStream,
                          builder: (context, snapshot) {
                            final playerState =
                                snapshot.data ??
                                PlayerState(false, ProcessingState.idle);

                            // Проверяем готовность плейлиста
                            final isPlaylistReady =
                                currentPlaylist != null &&
                                provider.scheduleService.isPlaylistReadyToPlay(
                                  currentPlaylist.id,
                                );

                            // Показываем прогресс бар если плейлист готов
                            if (isPlaylistReady) {
                              return StreamBuilder<Duration?>(
                                stream: audioService.positionStream,
                                initialData:
                                    audioService.position ?? Duration.zero,
                                builder: (context, snapshot) {
                                  final position =
                                      snapshot.data ?? Duration.zero;
                                  return StreamBuilder<Duration?>(
                                    stream: audioService.durationStream,
                                    initialData: audioService.duration,
                                    builder: (context, durationSnapshot) {
                                      final duration = durationSnapshot.data;
                                      return PlayerProgressBar(
                                        position: position,
                                        duration: duration ?? Duration.zero,
                                        onSeek: (newPosition) {
                                          audioService.seek(newPosition);
                                        },
                                      );
                                    },
                                  );
                                },
                              );
                            } else {
                              // Показываем заглушку для прогресс бара пока плейлист не готов
                              return const SizedBox(height: 60);
                            }
                          },
                        ),

                        const SizedBox(height: 24),

                        // Кнопки управления
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            // Предыдущий трек
                            IconButton(
                              icon: const Icon(
                                Icons.skip_previous,
                                color: AppColors.textPrimary,
                                size: 32,
                              ),
                              onPressed: () {
                                audioService.previous();
                              },
                            ),

                            // Play/Pause
                            StreamBuilder<PlayerState>(
                              stream: audioService.playerStateStream,
                              builder: (context, snapshot) {
                                final playerState =
                                    snapshot.data ??
                                    PlayerState(false, ProcessingState.idle);
                                return PlayPauseButton(
                                  audioService: audioService,
                                  onPlay: () => audioService.play(),
                                  onPause: () => audioService.pause(),
                                  processingState: playerState.processingState,
                                );
                              },
                            ),

                            // Добавить в черный список
                            IconButton(
                              icon: const Icon(
                                Icons.block,
                                color: AppColors.textPrimary,
                                size: 32,
                              ),
                              onPressed: () {
                                final currentTrack = audioService.currentTrack;
                                if (currentTrack != null) {
                                  if (provider.isTrackBlacklisted(
                                    currentTrack.id,
                                  )) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '${currentTrack.title} уже в черном списке',
                                        ),
                                        backgroundColor: AppColors.surface,
                                        behavior: SnackBarBehavior.floating,
                                      ),
                                    );
                                  } else {
                                    provider.addCurrentTrackToBlacklist();
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '${currentTrack.title} добавлен в черный список',
                                        ),
                                        backgroundColor: AppColors.accent,
                                        behavior: SnackBarBehavior.floating,
                                      ),
                                    );
                                  }
                                }
                              },
                            ),
                          ],
                        ),

                        const SizedBox(height: 20),

                        // Сообщение о загрузке песен
                        StreamBuilder<PlayerState>(
                          stream: audioService.playerStateStream,
                          builder: (context, snapshot) {
                            final playerState =
                                snapshot.data ??
                                PlayerState(false, ProcessingState.idle);
                            final isLoading =
                                playerState.processingState ==
                                    ProcessingState.loading ||
                                playerState.processingState ==
                                    ProcessingState.buffering;

                            if (isLoading) {
                              return Padding(
                                padding: const EdgeInsets.only(top: 16),
                                child: Text(
                                  'Подгружаем песни...',
                                  style: Theme.of(context).textTheme.bodyMedium
                                      ?.copyWith(
                                        color: AppColors.textSecondary,
                                        fontStyle: FontStyle.italic,
                                      ),
                                  textAlign: TextAlign.center,
                                ),
                              );
                            }
                            return const SizedBox.shrink();
                          },
                        ),

                        const SizedBox(height: 40),
                      ],
                    ),
                  ),
                ],
              ),

              // SnackBar для уведомлений об интернете
              if (provider.errorMessage != null)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    margin: const EdgeInsets.all(16),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color:
                          provider.errorMessage!.contains('Интернет отключен')
                          ? Colors.orange
                          : Colors.red,
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.2),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Icon(
                          provider.errorMessage!.contains('Интернет отключен')
                              ? Icons.wifi_off
                              : Icons.error,
                          color: Colors.white,
                          size: 20,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            provider.errorMessage!,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: () => provider.clearError(),
                          icon: const Icon(
                            Icons.close,
                            color: Colors.white,
                            size: 20,
                          ),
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

    if (mounted) {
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

    if (mounted) {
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
        onLogout: () async {
          final provider = Provider.of<AppProvider>(context, listen: false);
          await provider.logout();
          if (mounted) {
            Navigator.of(context).pushReplacementNamed('/auth');
          }
        },
      ),
    );
  }

  void _showPlaylistsScreen(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const PlaylistsScreen()));
  }

  void _showBlacklistScreen(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const BlacklistScreen()));
  }

  void _showPlaylistTracksModal(BuildContext context, Playlist playlist) {
    final provider = Provider.of<AppProvider>(context, listen: false);
    final currentTrack = provider.scheduleService.audioService.currentTrack;

    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.primaryBackground,
      isScrollControlled: true,
      builder: (context) =>
          PlaylistTracksModal(playlist: playlist, currentTrack: currentTrack),
    );
  }
}
