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

        if (currentTrack == null || currentPlaylist == null) {
          return const SizedBox.shrink();
        }

        return Column(
          children: [
            // Название плейлиста
            GestureDetector(
              onTap: () =>
                  _showPlaylistTracks(context, currentPlaylist, currentTrack),
              child: Container(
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

            // Обложка трека - используем TrackCover компонент
            TrackCover(track: currentTrack, size: 200),
            const SizedBox(height: 24),

            // Информация о треке - добавляем overflow protection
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
        );
      },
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
