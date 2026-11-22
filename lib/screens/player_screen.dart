import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../screens/player/logout_dialog.dart';
import '../screens/player/empty_playlists_widget.dart';
import '../screens/player/no_active_playlists_widget.dart';
import '../screens/player/offline_no_tracks_widget.dart';
import '../screens/player/playlist_downloading_widget.dart';
import '../screens/playlists_screen.dart';
import '../widgets/redesign/player/now_playing_card.dart';

class PlayerScreen extends StatelessWidget {
  const PlayerScreen({super.key});

  /// hasNoActivePlaylists — шумный флаг, мигающий true на каждую фоновую
  /// пересборку расписания даже когда трек уже играет из мега-плейлиста.
  /// Полноэкранный NoActivePlaylistsWidget должен показываться только когда
  /// реально нечего играть, а не при любом миге флага (иначе он блокирует
  /// уже работающий плеер, включая кнопку паузы).
  @visibleForTesting
  static bool shouldShowNoActivePlaylistsWidget({
    required bool hasNoActivePlaylists,
    required bool hasCurrentTrack,
  }) => hasNoActivePlaylists && !hasCurrentTrack;

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;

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
                'Music Player',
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
          return PlaylistDownloadingWidget(
            downloadedCount: downloaded.clamp(0, required),
            requiredCount: required,
            bytesReceived: cache.currentTrackDownloadReceived,
            bytesTotal: cache.currentTrackDownloadTotal,
          );
        }

        // Нет интернета при старте и нет кешированных треков
        if (provider.isOfflineNoTracks) {
          return OfflineNoTracksWidget(
            isRetrying: provider.isRetryingSetup,
            onRetry: () => provider.retryPlayerSetup(),
            clockSkewDetected: provider.scheduleService.clockSkewDetected,
          );
        }

        // Показываем виджет отсутствия активных плейлистов — но только если
        // реально нечего играть. hasNoActivePlaylists — шумный флаг, который
        // мигает true на каждую фоновую пересборку расписания даже когда
        // трек уже играет из мега-плейлиста; полноэкранная замена в такие
        // моменты блокировала бы уже работающий плеер (в т.ч. кнопку паузы).
        if (shouldShowNoActivePlaylistsWidget(
          hasNoActivePlaylists: provider.hasNoActivePlaylists,
          hasCurrentTrack: audioService.currentTrack != null,
        )) {
          // NoActivePlaylistsWidget несёт свой собственный Scaffold +
          // GlowBackground (новый дизайн) — оборачивать в старый
          // AppBar/Scaffold больше не нужно.
          return const NoActivePlaylistsWidget();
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
                'Music Player',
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

        // Обычный интерфейс плеера. Всегда рисуется внутри NavigationPanel
        // (сайдбар или нижняя навигация) на прозрачном фоне — просвечивает
        // GlowBackground; уведомления/плашка обновления тоже там.
        return const Scaffold(
          backgroundColor: Colors.transparent,
          body: NowPlayingCard(),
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
      IconButton(
        icon: const Icon(Icons.history, color: AppColors.textPrimary),
        onPressed: () => _showHistorySheet(context, provider),
        tooltip: 'История',
      ),
      IconButton(
        icon: const Icon(Icons.library_music, color: AppColors.textPrimary),
        onPressed: () => Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (_) => const PlaylistsScreen())),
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
