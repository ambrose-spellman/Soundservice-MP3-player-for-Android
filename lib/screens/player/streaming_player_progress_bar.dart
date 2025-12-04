import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import 'player_utils.dart';

class StreamingPlayerProgressBar extends StatefulWidget {
  final Stream<Duration> positionStream;
  final Stream<Duration?> durationStream;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onSeekStart;
  final VoidCallback? onSeekEnd;

  const StreamingPlayerProgressBar({
    super.key,
    required this.positionStream,
    required this.durationStream,
    required this.onSeek,
    this.onSeekStart,
    this.onSeekEnd,
  });

  @override
  State<StreamingPlayerProgressBar> createState() =>
      _StreamingPlayerProgressBarState();
}

class _StreamingPlayerProgressBarState
    extends State<StreamingPlayerProgressBar> {
  double? _dragValue;
  bool _isDragging = false;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: widget.positionStream,
      builder: (context, positionSnapshot) {
        return StreamBuilder<Duration?>(
          stream: widget.durationStream,
          builder: (context, durationSnapshot) {
            final position = positionSnapshot.data ?? Duration.zero;
            final duration = durationSnapshot.data ?? Duration.zero;

            // Ограничиваем значение position чтобы оно не превышало duration
            final safePosition =
                position.inMilliseconds > duration.inMilliseconds
                ? duration
                : position;

            // Используем значение перетаскивания если активно, иначе текущую позицию
            final positionValue = _isDragging && _dragValue != null
                ? _dragValue!
                : (duration.inMilliseconds > 0
                    ? safePosition.inMilliseconds.toDouble()
                    : 0.0);

            final maxValue = duration.inMilliseconds.toDouble();

            return Column(
              children: [
                Slider(
                  value: positionValue.clamp(0.0, maxValue > 0 ? maxValue : 1.0),
                  max: maxValue > 0
                      ? maxValue
                      : 1.0, // Минимум 1.0 чтобы избежать деления на ноль
                  onChangeStart: (value) {
                    setState(() {
                      _isDragging = true;
                      _dragValue = value;
                    });
                    // Уведомляем о начале перетаскивания
                    widget.onSeekStart?.call();
                    debugPrint(
                      '[StreamingPlayerProgressBar] User started dragging at ${value.toInt()}ms',
                    );
                  },
                  onChangeEnd: (value) {
                    setState(() {
                      _isDragging = false;
                      _dragValue = null;
                    });
                    // Выполняем seek только когда пользователь отпустил слайдер
                    final seekPosition = Duration(milliseconds: value.toInt());
                    widget.onSeek(seekPosition);
                    // Уведомляем о завершении перетаскивания
                    widget.onSeekEnd?.call();
                    debugPrint(
                      '[StreamingPlayerProgressBar] User finished dragging, seeking to ${value.toInt()}ms',
                    );
                  },
                  onChanged: (value) {
                    // Обновляем визуальное значение во время перетаскивания
                    // но не вызываем seek до тех пор, пока пользователь не отпустит
                    if (_isDragging) {
                      setState(() {
                        _dragValue = value;
                      });
                    }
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
                        formatDuration(
                          _isDragging && _dragValue != null
                              ? Duration(milliseconds: _dragValue!.toInt())
                              : position,
                        ),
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
