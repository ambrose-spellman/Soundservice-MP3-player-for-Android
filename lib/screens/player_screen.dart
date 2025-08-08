import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:just_audio/just_audio.dart';
import '../providers/app_provider.dart';
import '../constants/colors.dart';
import '../models/playlist.dart';
import '../services/audio_service.dart';
import 'dart:async';
import 'dart:io';
import 'package:volume_controller/volume_controller.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'player/player_controls.dart';
import 'player/track_cover.dart';
import 'player/track_info.dart';
import 'player/player_progress_bar.dart';
import 'player/playlist_tracks_modal.dart';
import 'player/download_progress_overlay.dart';
import 'player/logout_dialog.dart';
import 'player/player_utils.dart';
import 'player/playlist_download_card.dart';
import 'player/no_active_playlist_widget.dart';

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key});

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  Timer? _updateTimer;
  StreamSubscription<PlayerState>? _playerStateSubscription;
  PlayerState? _playerState;
  StreamSubscription<double>? _volumeSubscription;
  // ignore: unused_field
  double _currentVolume = 1.0;

  // Для управления громкостью
  late final VolumeController _volumeController;
  StreamSubscription<double>? _volumeListenerSubscription;
  StreamSubscription<ConnectivityResult>? _connectivitySubscription;
  ConnectivityResult? _connectivityResult;

  @override
  void initState() {
    super.initState();
    // Инициализируем контроллер громкости
    _volumeController = VolumeController.instance;

    // Подписываемся на состояние плеера и громкость
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _subscribeToPlayerState();
      _subscribeToVolume();
      _listenToSystemVolume();
    });

    // Listen to connectivity changes
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      result,
    ) {
      setState(() {
        _connectivityResult = result;
      });
    });
    // Get initial connectivity
    Connectivity().checkConnectivity().then((result) {
      if (mounted) {
        setState(() {
          _connectivityResult = result;
        });
      }
    });
  }

  void _subscribeToPlayerState() {
    if (!mounted) return;
    final audioService = context
        .read<AppProvider>()
        .scheduleService
        .audioService;
    _playerStateSubscription?.cancel(); // Отписываемся от старой подписки
    _playerStateSubscription = audioService.playerStateStream.listen((state) {
      if (mounted) {
        setState(() {
          _playerState = state;
        });
      }
    });
  }

  void _subscribeToVolume() {
    if (!mounted) return;
    final audioService = context
        .read<AppProvider>()
        .scheduleService
        .audioService;
    _volumeSubscription?.cancel();
    _volumeSubscription = audioService.volumeStream.listen((volume) {
      if (mounted) {
        setState(() {
          _currentVolume = volume;
        });
      }
    });
  }

  void _listenToSystemVolume() {
    _volumeListenerSubscription = _volumeController.addListener((volume) {
      if (mounted) {
        final audioService = context
            .read<AppProvider>()
            .scheduleService
            .audioService;
        audioService.setVolume(volume);
      }
    }, fetchInitialVolume: true);
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    _playerStateSubscription?.cancel();
    _volumeSubscription?.cancel();
    _volumeListenerSubscription?.cancel();
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  void _showLoadingMessage() async {
    final provider = context.read<AppProvider>();
    final currentPlaylist = provider.currentPlaylist;
    final downloaded = currentPlaylist != null
        ? provider.scheduleService.getPlaylistDownloadedCount(
            currentPlaylist.id,
          )
        : 0;
    final total = currentPlaylist != null
        ? provider.scheduleService.getPlaylistTotalCount(currentPlaylist.id)
        : 0;
    final isCompleted = total > 0 && downloaded == total;
    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity == ConnectivityResult.none && !isCompleted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Плейлист ещё не полностью загружен, поэтому невозможно воспроизвести. Подключите интернет, чтобы дозагрузить плейлист, и попробуйте снова.',
          ),
          duration: Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Подождите, пока плейлист полностью загрузится. После этого вы сможете воспроизвести музыку.',
          ),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _showPlaylistTracks(
    BuildContext context,
    Playlist playlist,
    Track? currentTrack,
  ) {
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.primaryBackground,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return PlaylistTracksModal(
          playlist: playlist,
          currentTrack: currentTrack,
        );
      },
    );
  }

  void _showLogoutDialog() {
    showDialog(
      context: context,
      builder: (context) =>
          LogoutDialog(onLogout: () => context.read<AppProvider>().logout()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<AppProvider>();
    final isOffline = _connectivityResult == ConnectivityResult.none;

    return FutureBuilder<List<Playlist>>(
      future: isOffline
          ? provider.getFullyDownloadedPlaylists()
          : Future.value(provider.playlists),
      builder: (context, snapshot) {
        final playlists = snapshot.data ?? [];

        // Получаем активный плейлист по расписанию
        final activeBySchedule = provider.scheduleService
            .getActivePlaylistForTime(DateTime.now());

        // Определяем текущий плейлист: сначала пользовательский выбор, затем активный по расписанию
        Playlist? currentPlaylist = provider.currentPlaylist;
        if (currentPlaylist == null &&
            activeBySchedule != null &&
            playlists.any((p) => p.id == activeBySchedule.id)) {
          currentPlaylist = activeBySchedule;
        } else if (currentPlaylist == null && playlists.isNotEmpty) {
          currentPlaylist = playlists.first;
        }

        final total = currentPlaylist != null
            ? currentPlaylist.tracks.length
            : 0;
        final isCompleted = currentPlaylist != null
            ? provider.scheduleService.isPlaylistFullyDownloaded(
                currentPlaylist,
              )
            : Future.value(false);

        // Show no internet page if offline and not loading from cache
        if (isOffline && playlists.isEmpty && !provider.isLoading) {
          return Scaffold(
            backgroundColor: AppColors.primaryBackground,
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(32.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.wifi_off, size: 80, color: Colors.grey),
                    const SizedBox(height: 24),
                    Text(
                      'Нет доступных плейлистов',
                      style: Theme.of(context).textTheme.headlineMedium,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Пожалуйста, подключитесь к интернету и авторизуйтесь, чтобы загрузить плейлисты.',
                      style: Theme.of(context).textTheme.bodyMedium,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return Scaffold(
          backgroundColor: AppColors.primaryBackground,
          appBar: AppBar(
            title: SizedBox(
              height: 40,
              child: Image.asset(
                'assets/icon/app_icon.png',
                fit: BoxFit.contain,
              ),
            ),
            backgroundColor: AppColors.primaryBackground,
            actions: [
              Consumer<AppProvider>(
                builder: (context, provider, _) {
                  return IconButton(
                    icon: provider.isLoading
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                    onPressed: provider.isLoading
                        ? null
                        : () async {
                            final connectivity = await Connectivity()
                                .checkConnectivity();
                            if (connectivity == ConnectivityResult.none) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Нет подключения к интернету.'),
                                ),
                              );
                              return;
                            }
                            provider.setLoading(true);
                            try {
                              await provider.refreshPlaylists();
                              // Проверка новых треков и запуск загрузки в фоне
                              final current = provider.currentPlaylist;
                              final updated = provider.playlists.firstWhere(
                                (p) => p.id == current?.id,
                                orElse: () => provider.playlists.first,
                              );
                              if (current != null && current.id != updated.id) {
                                provider.updateCurrentPlaylist(force: updated);
                              }
                              // Запускаем фоновое скачивание
                              provider.scheduleService
                                  .downloadAllPlaylistsInBackground();
                            } catch (e) {
                              debugPrint('Error refreshing playlists: $e');
                            } finally {
                              provider.setLoading(false);
                            }
                          },
                  );
                },
              ),
              IconButton(
                icon: const Icon(Icons.list),
                onPressed: () async {
                  // Переход на PlaylistsScreen с возвратом назад
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => const PlaylistsScreen(),
                    ),
                  );
                  // После возврата можно обновить UI, если нужно
                  setState(() {});
                },
              ),
              IconButton(
                icon: const Icon(Icons.logout),
                onPressed: () => _showLogoutDialog(),
              ),
            ],
          ),
          body: Consumer<AppProvider>(
            builder: (context, provider, child) {
              // Переопределяем currentPlaylist с актуальными данными
              Playlist? currentPlaylist = provider.currentPlaylist;
              if (currentPlaylist == null &&
                  activeBySchedule != null &&
                  playlists.any((p) => p.id == activeBySchedule.id)) {
                currentPlaylist = activeBySchedule;
              } else if (currentPlaylist == null && playlists.isNotEmpty) {
                currentPlaylist = playlists.first;
              }

              return RefreshIndicator(
                onRefresh: () async {
                  await context.read<AppProvider>().refreshPlaylists();
                },
                child: Stack(
                  children: [
                    SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Вернуть кликабельную карточку активного плейлиста:
                          if (currentPlaylist != null) ...[
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                              child: GestureDetector(
                                onTap: () {
                                  final audioService = context
                                      .read<AppProvider>()
                                      .scheduleService
                                      .audioService;
                                  final currentTrack =
                                      audioService.currentTrack;
                                  if (currentPlaylist != null) {
                                    _showPlaylistTracks(
                                      context,
                                      currentPlaylist,
                                      currentTrack,
                                    );
                                  }
                                },
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: AppColors.surface,
                                    borderRadius: BorderRadius.circular(12),
                                    boxShadow: [
                                      BoxShadow(
                                        color: AppColors.accent.withAlpha(
                                          (0.15 * 255).toInt(),
                                        ),
                                        blurRadius: 8,
                                        offset: const Offset(0, 2),
                                      ),
                                    ],
                                  ),
                                  child: ListTile(
                                    leading: const Icon(
                                      Icons.playlist_play,
                                      color: Colors.orange,
                                    ),
                                    title: Text(
                                      currentPlaylist.name,
                                      style: Theme.of(
                                        context,
                                      ).textTheme.titleMedium,
                                    ),
                                    subtitle: Text(
                                      currentPlaylist.isActiveAt(
                                                DateTime.now(),
                                              ) ==
                                              true
                                          ? '${currentPlaylist.startTime} - ${currentPlaylist.endTime}'
                                          : '${currentPlaylist.tracks.length} треков',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall,
                                    ),
                                    trailing:
                                        currentPlaylist.isActiveAt(
                                              DateTime.now(),
                                            ) ==
                                            true
                                        ? const Icon(
                                            Icons.equalizer,
                                            color: Colors.green,
                                          )
                                        : const Icon(
                                            Icons.playlist_play,
                                            color: Colors.orange,
                                          ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                          Consumer<AppProvider>(
                            builder: (context, provider, child) {
                              final audioService = context
                                  .read<AppProvider>()
                                  .scheduleService
                                  .audioService;
                              var currentTrack = audioService.currentTrack;

                              // Используем currentPlaylist из внешнего scope
                              final downloaded = currentPlaylist != null
                                  ? provider.scheduleService
                                        .getPlaylistDownloadedCount(
                                          currentPlaylist.id,
                                        )
                                  : 0;
                              final total = currentPlaylist != null
                                  ? currentPlaylist
                                        .tracks
                                        .length // Используем реальное количество треков
                                  : 0;
                              final isCompleted =
                                  total > 0 && downloaded == total;

                              debugPrint(
                                '[PlayerScreen] currentPlaylist: ${currentPlaylist?.name}, downloaded: $downloaded, total: $total, isCompleted: $isCompleted',
                              );

                              // Если плейлист загружен, но currentTrack равен null, инициализируем аудиосервис
                              if (currentPlaylist != null &&
                                  isCompleted &&
                                  currentTrack == null) {
                                // Инициализируем аудиосервис с текущим плейлистом
                                WidgetsBinding.instance.addPostFrameCallback((
                                  _,
                                ) {
                                  if (currentPlaylist != null) {
                                    audioService.setPlaylist(currentPlaylist);
                                  }
                                });
                                // Берем первый трек из плейлиста для отображения
                                currentTrack = currentPlaylist.tracks.isNotEmpty
                                    ? currentPlaylist.tracks.first
                                    : null;
                              }

                              if (currentPlaylist == null) {
                                if (provider.playlists.isEmpty) {
                                  return Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24.0),
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          const Icon(
                                            Icons.library_music,
                                            size: 80,
                                            color: AppColors.textSecondary,
                                          ),
                                          const SizedBox(height: 24),
                                          Text(
                                            'Нет загруженных плейлистов',
                                            style: Theme.of(
                                              context,
                                            ).textTheme.headlineMedium,
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 16),
                                          Text(
                                            'Пожалуйста, подключитесь к интернету и авторизуйтесь, чтобы загрузить плейлисты.',
                                            style: Theme.of(
                                              context,
                                            ).textTheme.bodyMedium,
                                            textAlign: TextAlign.center,
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }
                                // Проверяем, есть ли активный по расписанию плейлист
                                final activeBySchedule = provider
                                    .scheduleService
                                    .getActivePlaylistForTime(DateTime.now());
                                if (activeBySchedule != null) {
                                  final downloaded = provider.scheduleService
                                      .getPlaylistDownloadedCount(
                                        activeBySchedule.id,
                                      );
                                  final total = activeBySchedule
                                      .tracks
                                      .length; // Используем реальное количество треков
                                  final isCompleted =
                                      total > 0 && downloaded == total;
                                  if (!isCompleted) {
                                    return PlaylistDownloadCard(
                                      playlist: activeBySchedule,
                                      downloaded: downloaded,
                                      total: total,
                                      scheduleService: provider.scheduleService,
                                    );
                                  }
                                }
                                return NoActivePlaylistWidget(
                                  nextPlaylist: provider.getNextPlaylist(),
                                );
                              }

                              // Показываем карточку плейлиста с прогресс-баром, если не загружен
                              if (!isCompleted && currentPlaylist != null) {
                                return PlaylistDownloadCard(
                                  playlist: currentPlaylist,
                                  downloaded: downloaded,
                                  total: total,
                                  scheduleService: provider.scheduleService,
                                );
                              }

                              // Если плейлист загружен — показываем плеер
                              return Padding(
                                padding: const EdgeInsets.all(24.0),
                                child: Column(
                                  children: [
                                    TrackCover(track: currentTrack),
                                    const SizedBox(height: 12),
                                    TrackInfo(track: currentTrack),
                                    const SizedBox(height: 8),
                                    StreamBuilder<Duration?>(
                                      stream: audioService.positionStream,
                                      initialData:
                                          audioService.position ??
                                          Duration.zero,
                                      builder: (context, snapshot) {
                                        final position =
                                            snapshot.data ?? Duration.zero;
                                        final duration =
                                            audioService.duration ??
                                            Duration.zero;
                                        return PlayerProgressBar(
                                          position: position,
                                          duration: duration,
                                          onSeek: (d) => audioService.seek(d),
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 8),
                                    PlayerControls(
                                      isPlaying: _playerState?.playing ?? false,
                                      isFullyDownloaded:
                                          true, // Если мы дошли до этого места, значит плейлист загружен
                                      isCompleted: isCompleted,
                                      onPlay: () => audioService.play(),
                                      onPause: () => audioService.pause(),
                                      onNext: () => audioService.next(),
                                      onPrevious: () => audioService.previous(),
                                      onShowLoadingMessage: _showLoadingMessage,
                                      processingState:
                                          _playerState?.processingState ??
                                          ProcessingState.idle,
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    if (provider.isLoading)
                      Container(
                        color: Colors.black.withOpacity(0.4),
                        child: const Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(),
                              SizedBox(height: 24),
                              Text(
                                'Обновление плейлистов... Пожалуйста, подождите',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }
}

// Заглушка для экрана плейлистов
class PlaylistsScreen extends StatelessWidget {
  const PlaylistsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.primaryBackground,
      appBar: AppBar(
        title: const Text('Плейлисты'),
        backgroundColor: AppColors.primaryBackground,
      ),
      body: FutureBuilder<List<Playlist>>(
        future: () async {
          final isOffline =
              await Connectivity().checkConnectivity() ==
              ConnectivityResult.none;
          if (isOffline) {
            return await context
                .read<AppProvider>()
                .getFullyDownloadedPlaylists();
          } else {
            return context.read<AppProvider>().playlists;
          }
        }(),
        builder: (context, snapshot) {
          final playlists = snapshot.data ?? [];
          if (playlists.isEmpty) {
            return const Center(
              child: Text(
                'Нет доступных плейлистов',
                style: TextStyle(color: AppColors.textSecondary),
              ),
            );
          }

          final currentPlaylist = context.read<AppProvider>().currentPlaylist;
          final activeBySchedule = context
              .read<AppProvider>()
              .scheduleService
              .getActivePlaylistForTime(DateTime.now());
          final isSame = currentPlaylist?.id == activeBySchedule?.id;
          final downloaded = activeBySchedule != null
              ? context
                    .read<AppProvider>()
                    .scheduleService
                    .getPlaylistDownloadedCount(activeBySchedule.id)
              : 0;
          final total = activeBySchedule != null
              ? context
                    .read<AppProvider>()
                    .scheduleService
                    .getPlaylistTotalCount(activeBySchedule.id)
              : 0;
          final isCompleted = total > 0 && downloaded == total;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (activeBySchedule != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Opacity(
                    opacity: isCompleted ? 1.0 : 0.5,
                    child: ListTile(
                      onTap: isCompleted && !isSame
                          ? () async {
                              await context
                                  .read<AppProvider>()
                                  .scheduleService
                                  .audioService
                                  .setPlaylist(activeBySchedule);
                              await context
                                  .read<AppProvider>()
                                  .scheduleService
                                  .audioService
                                  .play();
                              context.read<AppProvider>().updateCurrentPlaylist(
                                force: activeBySchedule,
                              );
                            }
                          : null,
                      title: Text(
                        'Плейлист по расписанию: ${activeBySchedule.name}',
                        style: Theme.of(
                          context,
                        ).textTheme.titleMedium?.copyWith(color: Colors.orange),
                      ),
                      subtitle: Text(
                        isCompleted
                            ? '${activeBySchedule.startTime} - ${activeBySchedule.endTime} • $downloaded/$total треков'
                            : '$downloaded/$total треков',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      trailing: isCompleted
                          ? const Icon(Icons.check_circle, color: Colors.green)
                          : const Icon(Icons.download, color: Colors.grey),
                    ),
                  ),
                ),

              const Divider(),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: playlists.length,
                  itemBuilder: (context, index) {
                    final playlist = playlists[index];
                    final isActive =
                        playlist == context.read<AppProvider>().currentPlaylist;

                    // Используем глобальный прогресс скачивания, если идет скачивание
                    final scheduleService = context
                        .read<AppProvider>()
                        .scheduleService;
                    final isCurrentlyDownloading =
                        scheduleService.isDownloading;

                    int downloaded;
                    int total;

                    if (isCurrentlyDownloading) {
                      // Проверяем, скачивается ли именно этот плейлист
                      final currentDownloadingPlaylist =
                          scheduleService.currentDownloadingPlaylist;
                      if (currentDownloadingPlaylist != null &&
                          currentDownloadingPlaylist.id == playlist.id) {
                        // Используем глобальный прогресс для текущего скачиваемого плейлиста
                        downloaded = scheduleService.downloadCurrent ?? 0;
                        total =
                            scheduleService.downloadTotal ??
                            playlist.tracks.length;
                      } else {
                        // Используем локальный прогресс для других плейлистов
                        downloaded = scheduleService.getPlaylistDownloadedCount(
                          playlist.id,
                        );
                        total = playlist.tracks.length;
                      }
                    } else {
                      // Используем локальный прогресс плейлиста
                      downloaded = scheduleService.getPlaylistDownloadedCount(
                        playlist.id,
                      );
                      total = playlist.tracks.length;
                    }

                    final isDownloading = total > 0 && downloaded < total;

                    // Отладочная информация
                    debugPrint(
                      '[PlayerScreen] ${playlist.name}: downloaded=$downloaded, total=$total, isDownloading=$isDownloading',
                    );
                    debugPrint('[PlayerScreen] Playlist ID: ${playlist.id}');
                    debugPrint('[PlayerScreen] Is Active: $isActive');
                    debugPrint(
                      '[PlayerScreen] Is Currently Downloading: $isCurrentlyDownloading',
                    );
                    debugPrint(
                      '[PlayerScreen] Current Downloading Playlist: ${scheduleService.currentDownloadingPlaylist?.name}',
                    );
                    debugPrint(
                      '[PlayerScreen] Will show progress: ${downloaded < total && downloaded > 0}',
                    );

                    return Opacity(
                      opacity: isDownloading ? 0.5 : 1.0,
                      child: Card(
                        margin: const EdgeInsets.only(bottom: 12),
                        color: isActive
                            ? AppColors.accent.withAlpha((0.2 * 255).toInt())
                            : AppColors.surface,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: isActive
                              ? BorderSide(color: AppColors.accent, width: 2)
                              : BorderSide.none,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ListTile(
                              onTap: !isDownloading
                                  ? () async {
                                      // Show fade effect overlay
                                      OverlayEntry? fadeOverlay;
                                      fadeOverlay = OverlayEntry(
                                        builder: (context) => Positioned.fill(
                                          child: AnimatedOpacity(
                                            opacity: 1.0,
                                            duration: const Duration(
                                              milliseconds: 250,
                                            ),
                                            child: Container(
                                              color: Colors.black.withOpacity(
                                                0.3,
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                      Overlay.of(context).insert(fadeOverlay);

                                      // Wait for fade effect
                                      await Future.delayed(
                                        const Duration(milliseconds: 250),
                                      );

                                      // Remove overlay
                                      fadeOverlay.remove();

                                      // Сначала обновляем текущий плейлист
                                      context
                                          .read<AppProvider>()
                                          .updateCurrentPlaylist(
                                            force: playlist,
                                          );

                                      // Затем устанавливаем плейлист и запускаем воспроизведение
                                      await context
                                          .read<AppProvider>()
                                          .scheduleService
                                          .audioService
                                          .setPlaylist(playlist);
                                      await context
                                          .read<AppProvider>()
                                          .scheduleService
                                          .audioService
                                          .play();
                                    }
                                  : null,
                              leading: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  isActive
                                      ? const Icon(
                                          Icons.play_arrow,
                                          color: AppColors.accent,
                                        )
                                      : const Icon(
                                          Icons.playlist_play,
                                          color: Colors.white,
                                        ),
                                  if (isDownloading)
                                    const Padding(
                                      padding: EdgeInsets.only(left: 4.0),
                                      child: Icon(
                                        Icons.warning,
                                        color: Colors.orange,
                                        size: 18,
                                      ),
                                    ),
                                ],
                              ),
                              title: Text(
                                playlist.name,
                                style: TextStyle(
                                  color: Theme.of(
                                    context,
                                  ).textTheme.labelLarge?.color,
                                ),
                              ),
                              subtitle: !isDownloading
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '${playlist.startTime} - ${playlist.endTime} • $downloaded/$total треков',
                                          style: TextStyle(
                                            color: Theme.of(
                                              context,
                                            ).textTheme.bodyMedium?.color,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        const Icon(
                                          Icons.check_circle,
                                          color: Colors.green,
                                          size: 16,
                                        ),
                                      ],
                                    )
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '$downloaded/$total треков',
                                          style: Theme.of(
                                            context,
                                          ).textTheme.bodyMedium,
                                        ),
                                        const SizedBox(width: 8),
                                        const Icon(
                                          Icons.download,
                                          color: Colors.orange,
                                          size: 16,
                                        ),
                                      ],
                                    ),
                            ),
                            if (isDownloading)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 4,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    LinearProgressIndicator(
                                      value: total > 0 ? downloaded / total : 0,
                                      backgroundColor: AppColors.divider,
                                      color: AppColors.accent,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      'Скачано: $downloaded из $total',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(color: AppColors.accent),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
