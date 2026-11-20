// Адаптивность редизайна: раскладка выбирается по ширине окна, а не по
// платформе. Одно и то же приложение работает на телефоне (compact),
// планшете / ТВ-приставке (medium/expanded) и Windows (expanded).
library;

import 'dart:io';

import 'package:flutter/widgets.dart';

/// Класс ширины окна (Material 3 window size classes, упрощённо).
enum RWindowSize {
  /// Телефон в портрете: < 600dp.
  compact,

  /// Телефон в ландшафте, небольшой планшет: 600–1023dp.
  medium,

  /// Десктоп, большой планшет, ТВ (1080p ТВ ≈ 960dp — попадает в medium,
  /// 4K-приставки с density 2.0 — в expanded).
  expanded,
}

class RBreakpoints {
  RBreakpoints._();

  static const double compactMax = 600;
  static const double mediumMax = 1024;

  static RWindowSize forWidth(double width) {
    if (width < compactMax) return RWindowSize.compact;
    if (width < mediumMax) return RWindowSize.medium;
    return RWindowSize.expanded;
  }

  /// Есть ли у устройства курсор с наведением. На тач-экранах и ТВ (пульт)
  /// hover-only UI (всплывающий слайдер громкости и т.п.) недоступен —
  /// нужен вариант с открытием по тапу / нажатию OK.
  static bool get hasHover =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;
}

extension RWindowSizeContext on BuildContext {
  RWindowSize get windowSize =>
      RBreakpoints.forWidth(MediaQuery.sizeOf(this).width);

  bool get isCompact => windowSize == RWindowSize.compact;
}
