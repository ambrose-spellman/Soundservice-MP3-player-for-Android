import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Прогресс-бар "Скачано · X из Y" (Figma node 1:1000/1:1115, "progress") —
/// используется и в попапе плейлиста (таб "Детали"), и на экране
/// "Подготовка плейлиста". Figma-ассет "Group 4" — статичный диагональный
/// штрих-паттерн поверх скачанной части; здесь он же, но анимированный
/// (едет по диагонали по кругу) — настоящий shimmer-эффект вместо
/// статичной картинки, чтобы бар явно читался как "идёт загрузка".
class ShimmerProgressBar extends StatefulWidget {
  const ShimmerProgressBar({
    super.key,
    required this.downloaded,
    required this.total,
    double? progress,
  }) : _progressOverride = progress;

  final int downloaded;
  final int total;

  /// Доля заполнения бара (0..1). Необязательный — по умолчанию считается
  /// как downloaded/total, но экран "Подготовка плейлиста" передаёт более
  /// точное значение, учитывающее байты текущего скачиваемого трека, а не
  /// только количество уже завершённых треков.
  final double? _progressOverride;

  @override
  State<ShimmerProgressBar> createState() => _ShimmerProgressBarState();
}

class _ShimmerProgressBarState extends State<ShimmerProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  double get _progress =>
      widget._progressOverride ??
      (widget.total <= 0
          ? 0.0
          : (widget.downloaded / widget.total).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    // width: double.infinity — без него Stack схлопывался бы до ширины
    // текста (единственного non-positioned child с реальным intrinsic
    // размером), и весь фон бара был бы невиден независимо от цветов.
    return SizedBox(
      height: 48,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: RRadius.mdBr,
            child: Container(
              color: RColors.border,
              child: FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: _progress == 0 ? 0.001 : _progress,
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, child) {
                    return CustomPaint(
                      painter: _ShimmerStripePainter(phase: _controller.value),
                    );
                  },
                ),
              ),
            ),
          ),
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Скачано', style: RText.timeLabel),
                const SizedBox(width: RSpacing.xs),
                const Text('·', style: RText.timeLabel),
                const SizedBox(width: RSpacing.xs),
                Text(
                  '${widget.downloaded} из ${widget.total}',
                  style: RText.timeLabel.copyWith(color: RColors.textPrimary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ShimmerStripePainter extends CustomPainter {
  const _ShimmerStripePainter({required this.phase});

  /// 0..1, зацикленное — сдвигает штрихи по диагонали для эффекта движения.
  final double phase;

  static const double _gap = 16;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.08)
      ..strokeWidth = 8;
    final offset = phase * _gap;
    // Полосы продолжаются за пределы родительской ленты. Видимая длина
    // получается после ClipRRect, поэтому диагонали доходят до обоих краёв
    // контейнера и не выглядят обрезанными по собственной высоте.
    const extension = 24.0;
    for (double x = -size.height - _gap; x < size.width + _gap; x += _gap) {
      final dx = x + offset;
      canvas.drawLine(
        Offset(dx - extension, size.height + extension),
        Offset(dx + size.height + extension, -extension),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ShimmerStripePainter oldDelegate) =>
      oldDelegate.phase != phase;
}
