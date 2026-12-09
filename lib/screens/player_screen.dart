import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../screens/player/empty_playlists_widget.dart';
import '../screens/player/no_active_playlists_widget.dart';
import '../screens/player/offline_no_tracks_widget.dart';
import '../screens/player/playlist_downloading_widget.dart';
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

        // Нет ни одного плейлиста на аккаунте — рисуется внутри
        // NavigationPanel (навигация остаётся: Настройки, выход).
        if (provider.hasEmptyPlaylists) {
          return const EmptyPlaylistsWidget();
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

        // Активный плейлист есть, но треков в нём нет — это не офлайн.
        // Рисуется внутри навигации (как EmptyPlaylistsWidget выше).
        if (provider.hasEmptyActivePlaylists &&
            audioService.currentTrack == null) {
          return const EmptyPlaylistsWidget.emptyTracks();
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
}
