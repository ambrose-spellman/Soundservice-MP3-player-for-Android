import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import 'player_utils.dart';

class PlayerProgressBar extends StatelessWidget {
  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onSeek;

  const PlayerProgressBar({
    super.key,
    required this.position,
    required this.duration,
    required this.onSeek,
  });

  @override
  Widget build(BuildContext context) {
    // Ограничиваем значение position чтобы оно не превышало duration
    final safePosition = position.inMilliseconds > duration.inMilliseconds
        ? duration
        : position;

    final positionValue = duration.inMilliseconds > 0
        ? safePosition.inMilliseconds.toDouble()
        : 0.0;

    final maxValue = duration.inMilliseconds.toDouble();

    return Column(
      children: [
        Slider(
          value: positionValue,
          max: maxValue > 0
              ? maxValue
              : 1.0, // Минимум 1.0 чтобы избежать деления на ноль
          onChanged: (value) {
            onSeek(Duration(milliseconds: value.toInt()));
          },
          activeColor: AppColors.accent,
          inactiveColor: AppColors.divider,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                formatDuration(position),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              Text(
                formatDuration(duration),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
