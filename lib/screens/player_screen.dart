import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../screens/player/play_pause_button.dart';
import '../screens/player/streaming_player_progress_bar.dart'; // Используем потоковый прогресс-бар
import '../screens/player/current_track_info.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/player/empty_playlists_widget.dart';
import '../screens/player/no_active_playlists_widget.dart';
import '../screens/playlists_screen.dart';
import '../widgets/loading_skeleton.dart';

class PlayerScreen extends StatelessWidget {
  const PlayerScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        final isPlaylistSwitching = provider.isPlaylistSwitching;
        final isPreviousLoading = provider.isPreviousButtonLoading;

        // Показываем виджет пустых плейлистов, если нет плейлистов
        if (provider.hasEmptyPlaylists) {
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
              actions: _buildAppBarActions(context, provider),
            ),
            body: const EmptyPlaylistsWidget(),
          );
        }

        // Показываем виджет отсутствия активных плейлистов
        if (provider.hasNoActivePlaylists) {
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
              actions: _buildAppBarActions(context, provider),
            ),
            body: const NoActivePlaylistsWidget(),
          );
        }

        // Показываем экраны онбординга в зависимости от этапа
        if (provider.isInitialLoading == LoadingStage.checkingPlaylists) {
          return Scaffold(
            backgroundColor: AppColors.primaryBackground,
            body: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 32),
                  const Text(
                    'Смотрим какие плейлисты активны',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          );
        }

        // Показываем прогресс загрузки первых треков
        if (provider.isInitialLoading &&
            (provider.currentLoadingStage == LoadingStage.downloadingTracks ||
                provider.isLoadingFirstTracks)) {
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
              child: Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const CircularProgressIndicator(),
                    const SizedBox(height: 24),
                    LinearProgressIndicator(
                      value: provider.firstTracksTotal > 0
                          ? provider.firstTracksDownloaded /
                                provider.firstTracksTotal
                          : 0,
                      backgroundColor: AppColors.divider,
                      color: AppColors.accent,
                      minHeight: 8,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Загрузка первых треков: ${provider.firstTracksDownloaded} из ${provider.firstTracksTotal}',
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 16,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        // Показываем скелетон при загрузке плейлиста (если не идет загрузка первых треков)
        if (provider.isSkeletonLoading) {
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
            body: const LoadingSkeleton(
              isLoading: true,
              child: PlayerSkeleton(),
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
            actions: _buildAppBarActions(context, provider),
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
                          onSeekStart: () => audioService.startSeeking(),
                          onSeekEnd: () => audioService.endSeeking(),
                        ),
                        const SizedBox(height: 32),
                      ],

                      // Кнопки управления - показываем только если не переключаемся
                      if (!isPlaylistSwitching) ...[
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            // Кнопка предыдущий трек
                            SizedBox(
                              width: 48,
                              height: 48,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  IconButton(
                                    onPressed: isPreviousLoading
                                        ? null
                                        : () {
                                            debugPrint(
                                              '[PlayerScreen] Previous button pressed - starting 5 second delay',
                                            );
                                            // Запускаем лоадер с задержкой в 5 секунд перед вызовом previous()
                                            provider.triggerPreviousButtonLoader(
                                              () {
                                                debugPrint(
                                                  '[PlayerScreen] 5 second delay completed - calling previous()',
                                                );
                                                audioService.previous();
                                              },
                                            );
                                          },
                                    icon: const Icon(Icons.skip_previous),
                                    iconSize: 32,
                                    color: isPreviousLoading
                                        ? AppColors.textSecondary
                                        : AppColors.textPrimary,
                                    tooltip: isPreviousLoading
                                        ? 'Ожидание переключения...'
                                        : 'Предыдущий трек',
                                  ),
                                  if (isPreviousLoading)
                                    Positioned.fill(
                                      child: Center(
                                        child: SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  AppColors.accent,
                                                ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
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
                                final canAdd =
                                    provider.canAddToBlacklist &&
                                    !provider.isAddingToBlacklist;
                                return IconButton(
                                  onPressed: () {
                                    if (canAdd) {
                                      _addToBlacklist(context);
                                    } else {
                                      // Показываем сообщение, почему кнопка недоступна
                                      final tracksCount =
                                          provider.megaPlaylistTracksCount;
                                      final limitMessage =
                                          provider.blacklistLimitMessage;

                                      String message;
                                      if (limitMessage != null) {
                                        // Лимит превышен
                                        message = limitMessage;
                                      } else if (tracksCount <= 15) {
                                        // Недостаточно треков
                                        message =
                                            'Недостаточно треков: для добавления в черный список необходимо больше 15 скачанных треков. Сейчас доступно $tracksCount.';
                                      } else {
                                        message = 'Кнопка недоступна';
                                      }

                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(message),
                                          backgroundColor: Colors.orange,
                                          duration: const Duration(seconds: 4),
                                        ),
                                      );
                                    }
                                  },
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
                                      : canAdd
                                      ? AppColors.textPrimary
                                      : AppColors.textSecondary.withValues(
                                          alpha: 0.5,
                                        ),
                                  tooltip: provider.isAddingToBlacklist
                                      ? 'Добавление в черный список...'
                                      : provider.blacklistLimitMessage != null
                                      ? provider.blacklistLimitMessage!
                                      : !provider.canAddToBlacklist
                                      ? 'Недостаточно треков (минимум 16 для добавления в черный список)'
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

  void _showMegaPlaylistSheet(BuildContext context, AppProvider provider) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return ChangeNotifierProvider.value(
          value: provider,
          child: Consumer<AppProvider>(
            builder: (context, appProvider, child) {
              final megaTracks = appProvider.megaPlaylistTracks;
              final currentTrackId = appProvider.currentTrack?.id;
              final isRefreshing = appProvider.isMegaPlaylistRefreshing;

              return DraggableScrollableSheet(
                expand: false,
                initialChildSize: 0.85,
                minChildSize: 0.5,
                maxChildSize: 0.95,
                builder: (context, scrollController) {
                  return SafeArea(
                    top: false,
                    child: Container(
                      decoration: const BoxDecoration(
                        color: AppColors.surface,
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(24),
                        ),
                      ),
                      child: Column(
                        children: [
                          const SizedBox(height: 12),
                          Container(
                            width: 40,
                            height: 4,
                            decoration: BoxDecoration(
                              color: AppColors.textSecondary.withValues(
                                alpha: 0.4,
                              ),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(24, 20, 8, 12),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'Мега-плейлист',
                                        style: TextStyle(
                                          color: AppColors.textPrimary,
                                          fontSize: 18,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        'Всего треков: ${megaTracks.length}',
                                        style: const TextStyle(
                                          color: AppColors.textSecondary,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (isRefreshing)
                                  const SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: Padding(
                                      padding: EdgeInsets.all(4.0),
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  )
                                else
                                  IconButton(
                                    onPressed: () async {
                                      await appProvider.refreshMegaPlaylist();
                                    },
                                    tooltip: 'Обновить мега-плейлист',
                                    icon: const Icon(
                                      Icons.refresh,
                                      color: AppColors.textSecondary,
                                    ),
                                  ),
                                IconButton(
                                  onPressed: () => Navigator.of(context).pop(),
                                  icon: const Icon(
                                    Icons.close,
                                    color: AppColors.textSecondary,
                                  ),
                                  tooltip: 'Закрыть',
                                ),
                              ],
                            ),
                          ),
                          const Divider(height: 1, color: AppColors.divider),
                          Expanded(
                            child: megaTracks.isEmpty
                                ? const Center(
                                    child: Padding(
                                      padding: EdgeInsets.all(24.0),
                                      child: Text(
                                        'Мега-плейлист пока пуст. Как только треки загрузятся, они появятся здесь.',
                                        style: TextStyle(
                                          color: AppColors.textSecondary,
                                          fontSize: 14,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    controller: scrollController,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 12,
                                      horizontal: 16,
                                    ),
                                    itemCount: megaTracks.length,
                                    separatorBuilder: (context, index) =>
                                        const SizedBox(height: 8),
                                    itemBuilder: (context, index) {
                                      final track = megaTracks[index];
                                      final isCurrent =
                                          track.id == currentTrackId;
                                      final artist = track.artist.trim();

                                      return Container(
                                        decoration: BoxDecoration(
                                          color: isCurrent
                                              ? AppColors.accent.withValues(
                                                  alpha: 0.08,
                                                )
                                              : AppColors.surface,
                                          borderRadius: BorderRadius.circular(
                                            14,
                                          ),
                                          border: Border.all(
                                            color: isCurrent
                                                ? AppColors.accent
                                                : AppColors.divider,
                                          ),
                                        ),
                                        child: ListTile(
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                                horizontal: 16,
                                                vertical: 6,
                                              ),
                                          leading: Text(
                                            '${index + 1}',
                                            style: TextStyle(
                                              color: isCurrent
                                                  ? AppColors.accent
                                                  : AppColors.textSecondary,
                                              fontWeight: FontWeight.w600,
                                              fontSize: 16,
                                            ),
                                          ),
                                          title: Text(
                                            track.title,
                                            style: TextStyle(
                                              color: AppColors.textPrimary,
                                              fontSize: 16,
                                              fontWeight: isCurrent
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                          subtitle: artist.isNotEmpty
                                              ? Text(
                                                  artist,
                                                  style: const TextStyle(
                                                    color:
                                                        AppColors.textSecondary,
                                                    fontSize: 13,
                                                  ),
                                                )
                                              : null,
                                          trailing: isCurrent
                                              ? const Icon(
                                                  Icons.play_arrow,
                                                  color: AppColors.accent,
                                                )
                                              : null,
                                        ),
                                      );
                                    },
                                  ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    'Обновлено: ${DateTime.now().toLocal().toString().substring(0, 19)}',
                                    style: const TextStyle(
                                      color: AppColors.textSecondary,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: isRefreshing
                                      ? null
                                      : () async {
                                          await appProvider
                                              .refreshMegaPlaylist();
                                        },
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.refresh,
                                        size: 18,
                                        color: isRefreshing
                                            ? AppColors.textSecondary
                                            : AppColors.accent,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        'Обновить',
                                        style: TextStyle(
                                          color: isRefreshing
                                              ? AppColors.textSecondary
                                              : AppColors.accent,
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              );
            },
          ),
        );
      },
    );
  }

  List<Widget> _buildAppBarActions(BuildContext context, AppProvider provider) {
    return [
      // Кнопка "История" - скрыта
      // IconButton(
      //   icon: const Icon(Icons.history, color: AppColors.textPrimary),
      //   onPressed: () => _showHistorySheet(context, provider),
      //   tooltip: 'История',
      // ),
      // Кнопка "Мега-плейлист" - скрыта
      // IconButton(
      //   icon: const Icon(Icons.queue_music, color: AppColors.textPrimary),
      //   onPressed: () => _showMegaPlaylistSheet(context, provider),
      //   tooltip: 'Мега-плейлист',
      // ),
      IconButton(
        icon: const Icon(Icons.library_music, color: AppColors.textPrimary),
        onPressed: () {
          Navigator.of(context).push(
            MaterialPageRoute(builder: (context) => const PlaylistsScreen()),
          );
        },
        tooltip: 'Плейлисты',
      ),
      IconButton(
        icon: const Icon(Icons.logout, color: AppColors.textPrimary),
        onPressed: () => _showLogoutDialog(context),
        tooltip: 'Выйти',
      ),
    ];
  }

  void _showHistorySheet(BuildContext context, AppProvider provider) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return ChangeNotifierProvider.value(
          value: provider,
          child: Consumer<AppProvider>(
            builder: (context, appProvider, child) {
              final history = appProvider.playbackHistory;
              final currentTrackId = appProvider.currentTrack?.id;

              return DraggableScrollableSheet(
                expand: false,
                initialChildSize: 0.8,
                minChildSize: 0.5,
                maxChildSize: 0.95,
                builder: (context, scrollController) {
                  return SafeArea(
                    top: false,
                    child: Container(
                      decoration: const BoxDecoration(
                        color: AppColors.surface,
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(24),
                        ),
                      ),
                      child: Column(
                        children: [
                          const SizedBox(height: 12),
                          Container(
                            width: 40,
                            height: 4,
                            decoration: BoxDecoration(
                              color: AppColors.textSecondary.withValues(
                                alpha: 0.4,
                              ),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(24, 20, 8, 12),
                            child: Row(
                              children: [
                                const Expanded(
                                  child: Text(
                                    'История',
                                    style: TextStyle(
                                      color: AppColors.textPrimary,
                                      fontSize: 18,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  onPressed: () => Navigator.of(context).pop(),
                                  icon: const Icon(
                                    Icons.close,
                                    color: AppColors.textSecondary,
                                  ),
                                  tooltip: 'Закрыть',
                                ),
                              ],
                            ),
                          ),
                          const Divider(height: 1, color: AppColors.divider),
                          Expanded(
                            child: history.isEmpty
                                ? const Center(
                                    child: Padding(
                                      padding: EdgeInsets.all(24.0),
                                      child: Text(
                                        'История пока пуста. Слушайте музыку, и она появится здесь.',
                                        style: TextStyle(
                                          color: AppColors.textSecondary,
                                          fontSize: 14,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  )
                                : ListView.builder(
                                    controller: scrollController,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 8,
                                    ),
                                    itemCount: history.length,
                                    itemBuilder: (context, index) {
                                      final track = history[index];
                                      final isCurrent =
                                          track.id == currentTrackId;
                                      final artist = track.artist.trim().isEmpty
                                          ? 'Неизвестный исполнитель'
                                          : track.artist;
                                      final playlistName = appProvider
                                          .scheduleService
                                          .getPlaylistNameForTrack(track.id);
                                      final subtitleParts = <String>[artist];
                                      if (playlistName != null &&
                                          playlistName.isNotEmpty) {
                                        subtitleParts.add(playlistName);
                                      }

                                      return Container(
                                        decoration: BoxDecoration(
                                          color: isCurrent
                                              ? AppColors.accent.withValues(
                                                  alpha: 0.12,
                                                )
                                              : Colors.transparent,
                                        ),
                                        child: ListTile(
                                          title: Text(
                                            track.title,
                                            style: TextStyle(
                                              color: isCurrent
                                                  ? AppColors.accent
                                                  : AppColors.textPrimary,
                                              fontWeight: isCurrent
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                          subtitle: Text(
                                            subtitleParts.join(' · '),
                                            style: TextStyle(
                                              color: isCurrent
                                                  ? AppColors.accent.withValues(
                                                      alpha: 0.8,
                                                    )
                                                  : AppColors.textSecondary,
                                              fontSize: 12,
                                            ),
                                          ),
                                          trailing: isCurrent
                                              ? const Icon(
                                                  Icons.volume_up,
                                                  color: AppColors.accent,
                                                )
                                              : null,
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                                horizontal: 24,
                                                vertical: 4,
                                              ),
                                        ),
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _addToBlacklist(BuildContext context) async {
    final provider = Provider.of<AppProvider>(context, listen: false);

    // ВАЖНО: Проверяем офлайн режим - в офлайне нельзя добавлять в черный список
    final connectivity = await Connectivity().checkConnectivity();
    final isOffline = connectivity.contains(ConnectivityResult.none);

    if (isOffline) {
      // Показываем уведомление о том, что в офлайн режиме невозможно добавить в черный список
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'В офлайн режиме невозможно добавить трек в черный список. Пожалуйста, подключитесь к интернету.',
          ),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 4),
        ),
      );
      return;
    }

    // Добавляем трек в черный список (это автоматически переключит на следующий трек)
    final success = await provider.addCurrentTrackToBlacklist();

    if (!context.mounted) return;

    if (success) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Трек добавлен в черный список'),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 2),
        ),
      );
    } else if (provider.blacklistError != null) {
      // Показываем сообщение об ошибке (лимит превышен)
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(provider.blacklistError!),
          backgroundColor: Colors.orange,
          duration: const Duration(seconds: 4),
        ),
      );
      provider.clearBlacklistError();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Не удалось добавить трек в черный список'),
          backgroundColor: Colors.red,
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
