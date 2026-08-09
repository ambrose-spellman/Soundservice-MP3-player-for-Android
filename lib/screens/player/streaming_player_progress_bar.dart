import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import 'player_utils.dart';

/// Material Slider по умолчанию отступает трек от краёв виджета на радиус
/// thumb'а с каждой стороны (чтобы сам thumb не вылезал за границы при
/// движении к 0%/100%) — из-за этого трек визуально короче и не доходит до
/// строки времени под ним, которая растянута на всю ширину без отступов
/// (Figma: track и time — оба ровно 604px, единая ширина). Этот trackShape
/// убирает боковой inset — трек всегда на всю ширину родителя.
class _FullWidthTrackShape extends RoundedRectSliderTrackShape {
  const _FullWidthTrackShape();

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) {
    final trackHeight = sliderTheme.trackHeight ?? 4;
    final trackTop = offset.dy + (parentBox.size.height - trackHeight) / 2;
    return Rect.fromLTWH(offset.dx, trackTop, parentBox.size.width, trackHeight);
  }
}

class StreamingPlayerProgressBar extends StatefulWidget {
  final Stream<Duration> positionStream;
  final Stream<Duration?> durationStream;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onSeekStart;
  final VoidCallback? onSeekEnd;
  final Color activeColor;
  final Color inactiveColor;
  final double trackHeight;
  final double thumbRadius;
  final TextStyle? timeTextStyle;
  final EdgeInsetsGeometry timeLabelPadding;
  final double? sliderHeight;

  const StreamingPlayerProgressBar({
    super.key,
    required this.positionStream,
    required this.durationStream,
    required this.onSeek,
    this.onSeekStart,
    this.onSeekEnd,
    this.activeColor = AppColors.accent,
    this.inactiveColor = AppColors.divider,
    this.trackHeight = 4,
    this.thumbRadius = 10, // Flutter default (RoundSliderThumbShape)
    this.timeTextStyle,
    this.timeLabelPadding = const EdgeInsets.symmetric(horizontal: 16),
    // По умолчанию null -> используется собственная высота Slider-а (как
    // раньше). Material Slider резервирует ~48px под touch-таргет, даже если
    // визуальный трек тоньше — задать sliderHeight, чтобы сжать этот отступ.
    this.sliderHeight,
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
                SizedBox(
                  height: widget.sliderHeight,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: widget.trackHeight,
                      trackShape: const _FullWidthTrackShape(),
                      thumbShape: RoundSliderThumbShape(
                        enabledThumbRadius: widget.thumbRadius,
                      ),
                    ),
                    child: Slider(
                      value: positionValue.clamp(
                        0.0,
                        maxValue > 0 ? maxValue : 1.0,
                      ),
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
                        final seekPosition = Duration(
                          milliseconds: value.toInt(),
                        );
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
                      activeColor: widget.activeColor,
                      inactiveColor: widget.inactiveColor,
                    ),
                  ),
                ),
                Padding(
                  padding: widget.timeLabelPadding,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        formatDuration(
                          _isDragging && _dragValue != null
                              ? Duration(milliseconds: _dragValue!.toInt())
                              : position,
                        ),
                        style:
                            widget.timeTextStyle ??
                            Theme.of(context).textTheme.bodyMedium,
                      ),
                      Text(
                        formatDuration(duration),
                        style:
                            widget.timeTextStyle ??
                            Theme.of(context).textTheme.bodyMedium,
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
