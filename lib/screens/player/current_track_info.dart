import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:just_audio/just_audio.dart';
import '../../providers/app_provider.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import 'track_info.dart';

class CurrentTrackInfo extends StatefulWidget {
  const CurrentTrackInfo({super.key});

  @override
  State<CurrentTrackInfo> createState() => _CurrentTrackInfoState();
}

class _CurrentTrackInfoState extends State<CurrentTrackInfo> {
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

        // Проверяем готовность трека
        final playerState = audioService.playerState;
        final isTrackReady = currentTrack != null &&
            (playerState.processingState == ProcessingState.ready ||
                playerState.processingState == ProcessingState.completed ||
                playerState.processingState == ProcessingState.buffering);

        return Flexible(
          child: SingleChildScrollView(
            child: Column(
              children: [
                // Обложка и информация о треке (объединены в TrackInfo)
                TrackInfo(
                  track: currentTrack,
                  coverSize: 200,
                  isPlayingCommercial: isPlayingCommercial,
                  playlistName: provider.scheduleService
                      .getPlaylistNameForTrack(currentTrack.id),
                  processingState: playerState.processingState,
                  isTrackReady: isTrackReady,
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
}
