// Токены нового дизайна (Figma: Sound Service, QR5jOu09VR9JU28wMGA4U8).
//
// Цвета сняты приблизительно со скриншотов Figma-фреймов, т.к. на момент
// написания MCP-коннектор к Figma был недоступен — при следующем подключении
// стоит сверить hex-коды через get_design_context и поправить здесь же,
// одним файлом, без правок по экранам.
library;

import 'package:flutter/material.dart';

/// Цветовая палитра редизайна.
class RColors {
  RColors._();

  // Фон
  static const Color background = Color(0xFF0F0D13);
  static const Color glowPurple = Color(0xFF6A3FA0);
  static const Color glowOrange = Color(0xFFB85C2E);

  // Поверхности / панели
  static const Color surface = Color(0xFF17151C);
  static const Color surfaceRaised = Color(0xFF1C1A22);
  static const Color border = Color(0x33FFFFFF); // white @ 20%
  static const Color borderStrong = Color(0x33FFFFFF); // white @ 20%

  // Акцент
  static const Color accent = Color(0xFFF6B90A);
  static const Color accentPressed = Color(0xFFDBA309);
  static const Color accentDisabled = Color(0x33F6B90A); // accent @ 20%

  // Текст
  static const Color textPrimary = Color(0xFFFFFFFF);
  static const Color textSecondary = Color(0xB3FFFFFF); // white @ 70%
  static const Color textTertiary = Color(0x66FFFFFF); // white @ 40%
  static const Color textOnAccent = Color(0xFF1A1300);

  // Статусы / тосты
  static const Color errorSurface = Color(0xFF3A2A12);
  static const Color errorBorder = Color(0x59F6B90A); // accent @ 35%
  static const Color errorText = Color(0xFFF3D9A6);

  static const RadialGradient backgroundGlow = RadialGradient(
    center: Alignment(-0.6, -0.7),
    radius: 1.2,
    colors: [Color(0x666A3FA0), Color(0x006A3FA0)],
  );

  static const RadialGradient backgroundGlowSecondary = RadialGradient(
    center: Alignment(0.9, 0.9),
    radius: 1.1,
    colors: [Color(0x59B85C2E), Color(0x00B85C2E)],
  );
}

/// Шкала отступов — использовать вместо «магических» чисел в паддингах/gap-ах.
class RSpacing {
  RSpacing._();

  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
  static const double xxxl = 48;
}

/// Радиусы скругления.
class RRadius {
  RRadius._();

  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;

  static BorderRadius get smBr => BorderRadius.circular(sm);
  static BorderRadius get mdBr => BorderRadius.circular(md);
  static BorderRadius get lgBr => BorderRadius.circular(lg);
  static BorderRadius get xlBr => BorderRadius.circular(xl);
}

/// Типографика.
class RText {
  RText._();

  static const TextStyle screenTitle = TextStyle(
    fontSize: 24,
    fontWeight: FontWeight.w700,
    color: RColors.textPrimary,
    height: 1.3,
  );

  static const TextStyle body = TextStyle(
    fontSize: 15,
    fontWeight: FontWeight.w400,
    color: RColors.textSecondary,
    height: 1.4,
  );

  static const TextStyle caption = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w400,
    color: RColors.textTertiary,
  );

  static const TextStyle button = TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w600,
    color: RColors.textOnAccent,
    letterSpacing: 0.2,
  );

  static const TextStyle codeDigit = TextStyle(
    fontSize: 22,
    fontWeight: FontWeight.w600,
    color: RColors.textPrimary,
  );

  static const TextStyle logoWordmark = TextStyle(
    fontSize: 15,
    fontWeight: FontWeight.w800,
    color: RColors.textPrimary,
    height: 1.15,
    letterSpacing: 0.5,
  );
}
