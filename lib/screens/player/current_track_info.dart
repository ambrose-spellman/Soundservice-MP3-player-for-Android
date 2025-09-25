import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/app_provider.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import 'playlist_tracks_modal.dart';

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

            // Обложка трека
            Container(
              width: 200,
              height: 200,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.3),
                    blurRadius: 20,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: _buildTrackCover(currentTrack),
              ),
            ),
            const SizedBox(height: 24),

            // Информация о треке
            Text(
              currentTrack.title,
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 20,
                fontWeight: FontWeight.bold,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              currentTrack.artist,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 16,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        );
      },
    );
  }

  Widget _buildTrackCover(Track track) {
    // Проверяем, есть ли URL обложки
    if (track.coverUrl != null && track.coverUrl!.isNotEmpty) {
      return Image.network(
        track.coverUrl!,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) {
          return _buildDefaultCover();
        },
      );
    } else {
      return _buildDefaultCover();
    }
  }

  Widget _buildDefaultCover() {
    return Container(
      color: AppColors.surface,
      child: const Icon(
        Icons.music_note,
        size: 80,
        color: AppColors.textSecondary,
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
