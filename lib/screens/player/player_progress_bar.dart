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
    return Column(
      children: [
        Slider(
          value: duration.inMilliseconds > 0
              ? position.inMilliseconds.toDouble()
              : 0.0,
          max: duration.inMilliseconds.toDouble(),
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
