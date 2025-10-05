import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/app_provider.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import 'playlist_tracks_modal.dart';
import 'track_cover.dart';

class CurrentTrackInfo extends StatelessWidget {
  const CurrentTrackInfo({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        final currentTrack = audioService.currentTrack;
        final currentPlaylist = provider.currentPlaylist;
        final isPlaylistSwitching = provider.isPlaylistSwitching;
        final isPlayingCommercial = audioService.isPlayingCommercial;

        // Если переключаемся между плейлистами, показываем fallback
        if (isPlaylistSwitching) {
          return _buildSwitchingState(currentPlaylist);
        }

        if (currentTrack == null || currentPlaylist == null) {
          return const SizedBox.shrink();
        }

        return Flexible(
          child: SingleChildScrollView(
            child: Column(
              children: [
                // Название плейлиста по центру и иконка рекламы рядом
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // Индикатор рекламы (если играет реклама) - слева от названия
                      if (isPlayingCommercial) ...[
                        Container(
                          margin: const EdgeInsets.only(right: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.orange.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: Colors.orange, width: 1),
                          ),
                          child: Icon(
                            Icons.campaign,
                            color: Colors.orange,
                            size: 16,
                          ),
                        ),
                      ],

                      // Название плейлиста по центру
                      GestureDetector(
                        onTap: () => _showPlaylistTracks(
                          context,
                          currentPlaylist,
                          currentTrack,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.accent.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Text(
                            currentPlaylist.name,
                            style: const TextStyle(
                              color: AppColors.accent,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                          ),
                        ),
                      ),

                      // Индикатор рекламы (если играет реклама) - справа от названия (дублируем для симметрии)
                      if (isPlayingCommercial) ...[
                        Container(
                          margin: const EdgeInsets.only(left: 8),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.orange.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: Colors.orange, width: 1),
                          ),
                          child: Icon(
                            Icons.campaign,
                            color: Colors.orange,
                            size: 16,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                // Обложка трека
                TrackCover(track: currentTrack, size: 200),
                const SizedBox(height: 24),

                // Информация о треке (название и артист)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    children: [
                      Text(
                        currentTrack.title,
                        style: const TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 2,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        currentTrack.artist,
                        style: const TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: 16,
                        ),
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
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
  }

  Widget _buildSwitchingState(Playlist? currentPlaylist) {
    return Flexible(
      child: SingleChildScrollView(
        child: Column(
          children: [
            // Название плейлиста (если есть)
            if (currentPlaylist != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: AppColors.accent.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  currentPlaylist.name,
                  style: const TextStyle(
                    color: AppColors.accent,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              const SizedBox(height: 16),

              // Время расписания
              Text(
                '${currentPlaylist.startTime} - ${currentPlaylist.endTime}',
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 24),
            ],

            // Fallback обложка
            _buildFallbackCover(),
            const SizedBox(height: 24),

            // Fallback информация о треке
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  Text(
                    'Загрузка плейлиста...',
                    style: const TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  // Показываем только индикатор загрузки
                  const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        AppColors.accent,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFallbackCover() {
    return Center(
      child: Container(
        width: 200,
        height: 200,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          color: AppColors.surface,
          boxShadow: [
            BoxShadow(
              color: AppColors.accent.withAlpha((0.3 * 255).toInt()),
              blurRadius: 20,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: const Icon(
          Icons.music_note,
          size: 80,
          color: AppColors.textSecondary,
        ),
      ),
    );
  }

  void _showPlaylistTracks(
    BuildContext context,
    Playlist playlist,
    Track currentTrack,
  ) {
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.cardBackground,
      isScrollControlled: true,
      builder: (context) =>
          PlaylistTracksModal(playlist: playlist, currentTrack: currentTrack),
    );
  }
}
