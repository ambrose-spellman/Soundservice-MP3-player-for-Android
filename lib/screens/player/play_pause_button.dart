import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import '../../constants/colors.dart';
import '../../services/audio_service.dart';
import '../../providers/app_provider.dart';
import 'package:provider/provider.dart';

class PlayPauseButton extends StatelessWidget {
  final AudioPlayerService audioService;
  final VoidCallback onPlay;
  final VoidCallback onPause;
  final ProcessingState processingState;

  const PlayPauseButton({
    super.key,
    required this.audioService,
    required this.onPlay,
    required this.onPause,
    required this.processingState,
  });

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return StreamBuilder<PlayerState>(
          stream: audioService.playerStateStream,
          initialData: audioService.playerState,
          builder: (context, snapshot) {
            final playerState = snapshot.data ?? audioService.playerState;
            final isPlaying = playerState.playing;
            final isLoading =
                playerState.processingState == ProcessingState.loading ||
                playerState.processingState == ProcessingState.buffering;

            // Проверяем готовность активного плейлиста
            final currentPlaylist = provider.currentPlaylist;
            final isPlaylistReady =
                currentPlaylist != null &&
                provider.scheduleService.isPlaylistReadyToPlay(
                  currentPlaylist.id,
                );

            // Проверяем есть ли текущий трек
            final hasCurrentTrack = audioService.currentTrack != null;

            // Показываем прелоадер если плейлист не готов, нет трека или идет загрузка
            final shouldShowLoader =
                !isPlaylistReady || !hasCurrentTrack || isLoading;

            return Container(
              width: 80,
              height: 80,
              decoration: BoxDecoration(
                gradient: shouldShowLoader
                    ? LinearGradient(
                        colors: [
                          AppColors.surface,
                          AppColors.surface.withValues(alpha: 0.8),
                        ],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      )
                    : AppColors.accentGradient,
                borderRadius: BorderRadius.circular(40),
                boxShadow: [
                  BoxShadow(
                    color: shouldShowLoader
                        ? AppColors.surface.withAlpha((0.4 * 255).toInt())
                        : AppColors.accent.withAlpha((0.4 * 255).toInt()),
                    blurRadius: 15,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(40),
                  onTap: shouldShowLoader
                      ? null
                      : (isPlaying ? onPause : onPlay),
                  child: Center(
                    child: shouldShowLoader
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                AppColors.accent,
                              ),
                            ),
                          )
                        : Icon(
                            isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 40,
                          ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
