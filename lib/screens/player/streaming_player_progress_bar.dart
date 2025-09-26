import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import 'player_utils.dart';

class StreamingPlayerProgressBar extends StatelessWidget {
  final Stream<Duration> positionStream;
  final Stream<Duration?> durationStream;
  final ValueChanged<Duration> onSeek;

  const StreamingPlayerProgressBar({
    super.key,
    required this.positionStream,
    required this.durationStream,
    required this.onSeek,
  });

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: positionStream,
      builder: (context, positionSnapshot) {
        return StreamBuilder<Duration?>(
          stream: durationStream,
          builder: (context, durationSnapshot) {
            final position = positionSnapshot.data ?? Duration.zero;
            final duration = durationSnapshot.data ?? Duration.zero;

            // Ограничиваем значение position чтобы оно не превышало duration
            final safePosition =
                position.inMilliseconds > duration.inMilliseconds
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
          },
        );
      },
    );
  }
}
