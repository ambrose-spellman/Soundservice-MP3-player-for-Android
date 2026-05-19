import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../constants/colors.dart';
import '../models/playlist.dart';
import '../providers/app_provider.dart';
import '../screens/player/play_pause_button.dart';
import '../screens/player/streaming_player_progress_bar.dart';
import '../screens/player/current_track_info.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/player/empty_playlists_widget.dart';
import '../screens/player/no_active_playlists_widget.dart';
import '../screens/player/playlist_downloading_widget.dart';
import '../screens/playlists_screen.dart';
import '../widgets/update_banner.dart';

class PlayerScreen extends StatelessWidget {
  final VoidCallback? onOpenMenu;
  const PlayerScreen({super.key, this.onOpenMenu});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        final isPlaylistSwitching = provider.isPlaylistSwitching;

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

        // Первый запуск: треки ещё не скачаны, плейлист активен — показываем
        // экран загрузки треков пока isLoadingFirstTracks = true.
        if (provider.isLoadingFirstTracks) {
          final downloaded = provider.firstTracksDownloaded;
          final required = provider.firstTracksTotal;
          final cache = provider.scheduleService.cacheService;
          final playlistName =
              provider.scheduleService.currentActivePlaylist?.name ??
              provider.currentPlaylist?.name ??
              'Плейлист';
          return Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black,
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
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              centerTitle: true,
              actions: _buildAppBarActions(context, provider),
            ),
            body: PlaylistDownloadingWidget(
              playlistName: playlistName,
              downloadedCount: downloaded.clamp(0, required),
              requiredCount: required,
              bytesReceived: cache.currentTrackDownloadReceived,
              bytesTotal: cache.currentTrackDownloadTotal,
            ),
          );
        }

        // Нет интернета при старте и нет кешированных треков
        if (provider.isOfflineNoTracks) {
          return Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black,
              elevation: 0,
              leading: Padding(
                padding: const EdgeInsets.all(8.0),
                child: Image.asset('assets/icon/app_icon.png', width: 32, height: 32),
              ),
              title: const Text(
                'Sound Service',
                style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
              ),
              centerTitle: true,
              actions: _buildAppBarActions(context, provider),
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(32.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.wifi_off, size: 72, color: Colors.grey[600]),
                    const SizedBox(height: 24),
                    const Text(
                      'Нет подключения к интернету',
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: Colors.white),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Треки ещё не загружены. Подключитесь к интернету и нажмите «Повторить».',
                      style: TextStyle(fontSize: 14, color: Colors.grey[400]),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 32),
                    provider.isRetryingSetup
                        ? const CircularProgressIndicator(color: Color(0xFF4CAF50))
                        : ElevatedButton.icon(
                            onPressed: () => provider.retryPlayerSetup(),
                            icon: const Icon(Icons.refresh),
                            label: const Text('Повторить'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF4CAF50),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
                              textStyle: const TextStyle(fontSize: 16),
                            ),
                          ),
                  ],
                ),
              ),
            ),
          );
        }

        // Показываем прогресс скачивания, если плейлист по расписанию ещё качается
        if (provider.hasNoActivePlaylists) {
          final now = provider.scheduleService.getNowSynced();
          final activePlaylists = provider.scheduleService.getAllActivePlaylists(now);
          // Ищем первый активный по расписанию плейлист, который ещё не готов к воспроизведению
          Playlist? downloadingPlaylist;
          for (final p in activePlaylists) {
            if (!provider.scheduleService.isPlaylistReadyToPlay(p.id)) {
              downloadingPlaylist = p;
              break;
            }
          }
          if (downloadingPlaylist != null) {
            final downloaded = provider.scheduleService.getPlaylistDownloadedCount(downloadingPlaylist.id);
            final required = provider.scheduleService.minTracksBeforePlay;
            final cache = provider.scheduleService.cacheService;
            return Scaffold(
              backgroundColor: Colors.black,
              appBar: AppBar(
                backgroundColor: Colors.black,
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
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                centerTitle: true,
                actions: _buildAppBarActions(context, provider),
              ),
              body: PlaylistDownloadingWidget(
                playlistName: downloadingPlaylist.name,
                downloadedCount: downloaded.clamp(0, required),
                requiredCount: required,
                bytesReceived: cache.currentTrackDownloadReceived,
                bytesTotal: cache.currentTrackDownloadTotal,
              ),
            );
          }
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
        final isDesktop = Platform.isWindows;
        final scaffold = Scaffold(
          backgroundColor: AppColors.primaryBackground,
          appBar: isDesktop
              ? AppBar(
                  backgroundColor: AppColors.primaryBackground,
                  elevation: 0,
                  automaticallyImplyLeading: false,
                  actions: _buildAppBarActions(context, provider),
                )
              : AppBar(
                  backgroundColor: AppColors.primaryBackground,
                  elevation: 0,
                  leading: onOpenMenu != null
                      ? IconButton(
                          icon: const Icon(Icons.menu, color: AppColors.textPrimary),
                          onPressed: onOpenMenu,
                          tooltip: 'Меню',
                        )
                      : Padding(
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
          body: isDesktop
              ? _buildDesktopBody(context, provider, audioService, isPlaylistSwitching)
              : _buildMobileBody(context, provider, audioService, isPlaylistSwitching),
        );

        // Floating update banner внизу экрана поверх плеера
        if (!provider.hasUpdate) return scaffold;
        return Stack(
          children: [
            scaffold,
            const Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: UpdateBanner(),
            ),
          ],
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

  // ── Desktop layout: fixed controls at bottom, cover fills remaining space ──

  Widget _buildDesktopBody(BuildContext context, AppProvider provider,
      dynamic audioService, bool isPlaylistSwitching) {
    return Column(
      children: [
        // Обложка и информация о треке — занимают всё свободное место
        const Expanded(child: CurrentTrackInfo()),

        // Фиксированная панель управления
        Container(
          color: AppColors.surface,
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!isPlaylistSwitching) ...[
                // Прогресс-бар
                StreamingPlayerProgressBar(
                  positionStream: audioService.positionStream,
                  durationStream: audioService.durationStream,
                  onSeek: (position) => audioService.seek(position),
                  onSeekStart: () => audioService.startSeeking(),
                  onSeekEnd: () => audioService.endSeeking(),
                ),
                const SizedBox(height: 12),

                // Кнопки по центру + кнопка громкости справа
                Stack(
                  alignment: Alignment.center,
                  children: [
                    // Центр: prev / play / blacklist
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          onPressed: () => audioService.previous(),
                          icon: const Icon(Icons.skip_previous),
                          iconSize: 32,
                          color: AppColors.textPrimary,
                          tooltip: 'Предыдущий трек',
                        ),
                        const SizedBox(width: 16),
                        PlayPauseButton(
                          audioService: audioService,
                          onPlay: () => audioService.play(),
                          onPause: () => audioService.pause(),
                          processingState: audioService.playerState.processingState,
                        ),
                        const SizedBox(width: 16),
                        _buildBlacklistButton(context, provider),
                      ],
                    ),

                    // Справа: кнопка громкости с hover-слайдером
                    Positioned(
                      right: 0,
                      child: _VolumeButton(audioService: audioService),
                    ),
                  ],
                ),
              ] else ...[
                const SizedBox(height: 16),
                const CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
                ),
                const SizedBox(height: 16),
              ],
            ],
          ),
        ),
      ],
    );
  }

  // ── Mobile layout: scrollable ─────────────────────────────────────────────

  Widget _buildMobileBody(BuildContext context, AppProvider provider,
      dynamic audioService, bool isPlaylistSwitching) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const CurrentTrackInfo(),
                  const SizedBox(height: 24),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!isPlaylistSwitching) ...[
                        StreamingPlayerProgressBar(
                          positionStream: audioService.positionStream,
                          durationStream: audioService.durationStream,
                          onSeek: (position) => audioService.seek(position),
                          onSeekStart: () => audioService.startSeeking(),
                          onSeekEnd: () => audioService.endSeeking(),
                        ),
                        const SizedBox(height: 24),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            IconButton(
                              onPressed: () => audioService.previous(),
                              icon: const Icon(Icons.skip_previous),
                              iconSize: 32,
                              color: AppColors.textPrimary,
                              tooltip: 'Предыдущий трек',
                            ),
                            PlayPauseButton(
                              audioService: audioService,
                              onPlay: () => audioService.play(),
                              onPause: () => audioService.pause(),
                              processingState:
                                  audioService.playerState.processingState,
                            ),
                            _buildBlacklistButton(context, provider),
                          ],
                        ),
                      ] else ...[
                        const SizedBox(height: 32),
                        const CircularProgressIndicator(
                          valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── Shared blacklist button ───────────────────────────────────────────────

  Widget _buildBlacklistButton(BuildContext context, AppProvider provider) {
    final canAdd = provider.canAddToBlacklist && !provider.isAddingToBlacklist;
    return IconButton(
      onPressed: () {
        if (canAdd) {
          _addToBlacklist(context);
        } else {
          final tracksCount = provider.megaPlaylistTracksCount;
          final message = tracksCount <= 15
              ? 'Недостаточно треков: для добавления в черный список необходимо больше 15 скачанных треков. Сейчас доступно $tracksCount.'
              : 'Кнопка недоступна';
          ScaffoldMessenger.of(context).showSnackBar(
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
                valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
              ),
            )
          : const Icon(Icons.block),
      iconSize: 32,
      color: provider.isAddingToBlacklist
          ? AppColors.accent
          : canAdd
          ? AppColors.textPrimary
          : AppColors.textSecondary.withValues(alpha: 0.5),
      tooltip: provider.isAddingToBlacklist
          ? 'Добавление в черный список...'
          : !provider.canAddToBlacklist
          ? 'Недостаточно треков (минимум 16 для добавления в черный список)'
          : 'Добавить в черный список',
    );
  }

  List<Widget> _buildAppBarActions(BuildContext context, AppProvider provider) {
    return [
      IconButton(
        icon: const Icon(Icons.history, color: AppColors.textPrimary),
        onPressed: () => _showHistorySheet(context, provider),
        tooltip: 'История',
      ),
       IconButton(
        icon: const Icon(Icons.library_music, color: AppColors.textPrimary),
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const PlaylistsScreen()),
        ),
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
          final provider = Provider.of<AppProvider>(context, listen: false);
          provider.logout();
        },
      ),
    );
  }
}

// ── Виджет слайдера громкости ──────────────────────────────────────────────

// ── Кнопка громкости: иконка + вертикальный слайдер по hover ─────────────

class _VolumeButton extends StatefulWidget {
  final dynamic audioService;
  const _VolumeButton({required this.audioService});

  @override
  State<_VolumeButton> createState() => _VolumeButtonState();
}

class _VolumeButtonState extends State<_VolumeButton> {
  late double _volume;
  double _volumeBeforeMute = 1.0;
  bool _muted = false;
  bool _hoveringButton = false;
  bool _hoveringPopup = false;
  bool _sliderHovered = false;

  final OverlayPortalController _portal = OverlayPortalController();
  final LayerLink _layerLink = LayerLink();

  bool get _popupVisible => _hoveringButton || _hoveringPopup;

  @override
  void initState() {
    super.initState();
    _volume = (widget.audioService.volume as double).clamp(0.0, 1.0);
    _volumeBeforeMute = _volume > 0 ? _volume : 1.0;
  }

  void _toggleMute() {
    setState(() {
      if (_muted || _volume == 0) {
        _muted = false;
        _volume = _volumeBeforeMute;
      } else {
        _volumeBeforeMute = _volume;
        _muted = true;
        _volume = 0.0;
      }
    });
    widget.audioService.setVolume(_volume);
  }

  void _setVolume(double v) {
    setState(() {
      _volume = v;
      if (v > 0) _muted = false;
    });
    widget.audioService.setVolume(v);
  }

  void _syncPopup() {
    if (_popupVisible) {
      if (!_portal.isShowing) _portal.show();
    } else {
      if (_portal.isShowing) _portal.hide();
    }
  }

  IconData get _icon {
    if (_muted || _volume == 0) return Icons.volume_off;
    if (_volume < 0.5) return Icons.volume_down;
    return Icons.volume_up;
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _layerLink,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (ctx) => Align(
          alignment: Alignment.topLeft,
          child: CompositedTransformFollower(
            link: _layerLink,
            targetAnchor: Alignment.topCenter,
            followerAnchor: Alignment.bottomCenter,
            offset: const Offset(0, -8),
            showWhenUnlinked: false,
            child: MouseRegion(
              onEnter: (_) => setState(() {
                _hoveringPopup = true;
                _syncPopup();
              }),
              onExit: (_) => setState(() {
                _hoveringPopup = false;
                Future.delayed(const Duration(milliseconds: 80), _syncPopup);
              }),
              child: _buildPopup(),
            ),
          ),
        ),
        child: MouseRegion(
          onEnter: (_) => setState(() {
            _hoveringButton = true;
            _syncPopup();
          }),
          onExit: (_) => setState(() {
            _hoveringButton = false;
            Future.delayed(const Duration(milliseconds: 80), _syncPopup);
          }),
          child: GestureDetector(
            onTap: _toggleMute,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Icon(_icon, color: AppColors.textSecondary, size: 22),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopup() {
    return Container(
      width: 44,
      height: 160,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 12),
        ],
      ),
      child: MouseRegion(
        onEnter: (_) => setState(() => _sliderHovered = true),
        onExit: (_) => setState(() => _sliderHovered = false),
        child: RotatedBox(
          quarterTurns: -1,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              activeTrackColor: _sliderHovered
                  ? AppColors.accent
                  : Colors.grey.shade600,
              inactiveTrackColor: Colors.grey.shade700,
              thumbColor: _sliderHovered ? AppColors.accent : Colors.grey.shade400,
              overlayColor: AppColors.accent.withValues(alpha: 0.15),
            ),
            child: Slider(
              value: _volume,
              min: 0.0,
              max: 1.0,
              onChanged: _setVolume,
            ),
          ),
        ),
      ),
    );
  }
}
