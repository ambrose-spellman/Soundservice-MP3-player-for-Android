import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart' as ja;
import '../../constants/colors.dart';
import '../../services/audio_service.dart';
import '../../providers/app_provider.dart';
import 'package:provider/provider.dart';

class PlayPauseButton extends StatelessWidget {
  final AudioPlayerService audioService;
  final VoidCallback onPlay;
  final VoidCallback onPause;
  final ja.ProcessingState processingState;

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
        return StreamBuilder<ja.PlayerState>(
          stream: audioService.playerStateStream as Stream<ja.PlayerState>?,
          initialData: audioService.playerState as ja.PlayerState?,
          builder: (context, snapshot) {
            final playerState = snapshot.data ?? audioService.playerState as ja.PlayerState;
            final isPlaying = playerState.playing;

            // Проверяем готовность активного плейлиста
            final currentPlaylist = provider.currentPlaylist;
            final audioPlaylist = audioService.currentPlaylist;
            
            // Для мега-плейлиста используем ID = -1, для обычных - ID плейлиста
            final playlistId = audioPlaylist?.id ?? currentPlaylist?.id ?? -1;
            
            final isPlaylistReady =
                (currentPlaylist != null || audioPlaylist != null) &&
                provider.scheduleService.isPlaylistReadyToPlay(playlistId);

            // Проверяем есть ли текущий трек
            final hasCurrentTrack = audioService.currentTrack != null;

            // Кнопка доступна только если плейлист готов и есть трек
            // Убрали проверку isLoading - скелетон показывает состояние загрузки
            final isButtonEnabled = isPlaylistReady && hasCurrentTrack;

            return Container(
              width: 80,
              height: 80,
              decoration: BoxDecoration(
                gradient: isButtonEnabled
                    ? AppColors.accentGradient
                    : LinearGradient(
                        colors: [
                          AppColors.surface,
                          AppColors.surface.withValues(alpha: 0.8),
                        ],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                borderRadius: BorderRadius.circular(40),
                boxShadow: [
                  BoxShadow(
                    color: isButtonEnabled
                        ? AppColors.accent.withAlpha((0.4 * 255).toInt())
                        : AppColors.surface.withAlpha((0.4 * 255).toInt()),
                    blurRadius: 15,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(40),
                  onTap: isButtonEnabled
                      ? (isPlaying ? onPause : onPlay)
                      : null, // Кнопка заблокирована если не готова
                  child: Tooltip(
                    message: isButtonEnabled
                        ? (isPlaying ? 'Пауза' : 'Воспроизведение')
                        : 'Ожидание загрузки трека',
                    child: Center(
                      child: Icon(
                        isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 40,
                      ),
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
