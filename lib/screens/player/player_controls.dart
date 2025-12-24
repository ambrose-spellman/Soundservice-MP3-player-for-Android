import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import '../../constants/colors.dart';

class PlayerControls extends StatelessWidget {
  final bool isPlaying;
  final bool isFullyDownloaded;
  final bool isCompleted;
  final VoidCallback onPlay;
  final VoidCallback onPause;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final VoidCallback onShowLoadingMessage;
  final ProcessingState processingState;

  const PlayerControls({
    super.key,
    required this.isPlaying,
    required this.isFullyDownloaded,
    required this.isCompleted,
    required this.onPlay,
    required this.onPause,
    required this.onNext,
    required this.onPrevious,
    required this.onShowLoadingMessage,
    required this.processingState,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        IconButton(
          onPressed: isCompleted ? onPrevious : onShowLoadingMessage,
          icon: const Icon(Icons.skip_previous_rounded),
          iconSize: 40,
          color: AppColors.textPrimary,
          tooltip: isCompleted ? 'Предыдущий трек' : 'Ожидание загрузки',
        ),
        Container(
          width: 80,
          height: 80,
          decoration: BoxDecoration(
            gradient: AppColors.accentGradient,
            borderRadius: BorderRadius.circular(40),
            boxShadow: [
              BoxShadow(
                color: AppColors.accent.withAlpha((0.4 * 255).toInt()),
                blurRadius: 15,
                spreadRadius: 2,
              ),
            ],
          ),
          child: IconButton(
            onPressed: isCompleted
                ? () {
                    if (isPlaying) {
                      onPause();
                    } else {
                      onPlay();
                    }
                  }
                : onShowLoadingMessage,
            icon: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: 50,
              color: Colors.white,
            ),
            tooltip: isCompleted
                ? (isPlaying ? 'Пауза' : 'Воспроизведение')
                : 'Ожидание загрузки трека',
          ),
        ),
        IconButton(
          onPressed: isCompleted ? onNext : onShowLoadingMessage,
          icon: const Icon(Icons.skip_next_rounded),
          iconSize: 40,
          color: AppColors.textPrimary,
          tooltip: isCompleted ? 'Следующий трек' : 'Ожидание загрузки',
        ),
      ],
    );
  }
}
