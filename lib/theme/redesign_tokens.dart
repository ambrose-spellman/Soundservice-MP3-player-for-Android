// Токены нового дизайна (Figma: Sound Service, QR5jOu09VR9JU28wMGA4U8,
// node 1:1189 "Player"). Значения сверены через get_design_context.
library;

import 'package:flutter/material.dart';

/// Цветовая палитра редизайна.
class RColors {
  RColors._();

  // Фон
  static const Color background = Color(0xFF201C26); // Player blur bg
  static const Color glowPurple = Color(0xFF6A3FA0);
  static const Color glowOrange = Color(0xFFB85C2E);

  // Поверхности / панели
  static const Color surface = Color(0xFF17151C);
  static const Color surfaceRaised = Color(0xFF1C1A22);
  static const Color border = Color(0x14FFFFFF); // white @ 8%
  static const Color overlayLight = Color(0x1FFFFFFF); // white @ 12%
  static const Color borderStrong = Color(0x7AFFFFFF); // white @ 48%

  // Акцент
  static const Color accent = Color(0xFFFAC114); // Main yellow
  static const Color accentPressed = Color(0xFFDBA309);
  static const Color accentDisabled = Color(0x33FAC114); // accent @ 20%

  // Текст
  static const Color textPrimary = Color(0xFFFFFFFF); // Main white
  static const Color textSecondary = Color(0xA3FFFFFF); // white @ 64%
  static const Color textTertiary = Color(0x66FFFFFF); // white @ 40%
  static const Color textOnAccent = Color(0xFF09080F); // Main black

  // Статусы / тосты
  static const Color errorSurface = Color(0x29FAC114); // yellow @ 16%
  static const Color errorBorder = Color(0x80FAC114); // accent @ 50%
  static const Color errorText = Color(0xA3FFFFFF); // white @ 64%
  // Настоящий красный (не жёлтый errorSurface/errorBorder выше) — только для
  // инлайн-текста валидации неверного кода под SegmentedCodeInput (Figma
  // node 74:934, text-[#fa1414]).
  static const Color validationError = Color(0xFFFA1414);

  // Навигация (сайдбар)
  static const Color navBackground = Color(0xFF09080F); // Main black
  static const Color navIconInactive = Color(0xFF89898C); // Gray
  static const Color navSelectedBg = Color(0x29FAC114); // yellow @ 16%

  // Списки (плейлисты и т.п.)
  static const Color rowHoverBg = Color(0x29FFFFFF); // white @ 16%

  // Плеер: круглые кнопки управления
  static const Color playerButtonBg = Color(0x14FFFFFF); // white @ 8%
  static const Color playerButtonBgHover = Color(0x14FAC114); // yellow @ 8%
  static const Color toastSurface = Color(0x29FAC114); // yellow @ 16%

  // Фокус с клавиатуры / пульта ТВ (D-pad). Flutter показывает focusColor
  // только в режиме навигации клавишами — на тач и мышь не влияет.
  static const Color focusOverlay = Color(0x3DFAC114); // yellow @ 24%
}

/// Растягивает круглый [RadialGradient] в эллипс относительно центра
/// заливаемого прямоугольника. Figma использует эллиптические радиальные
/// градиенты (напр. свечение активного пункта меню), а у Flutter'овского
/// [RadialGradient] `radius` — всегда доля меньшей стороны (окружность),
/// эллипс нужно получать отдельным преобразованием.
class REllipticalGradientTransform extends GradientTransform {
  const REllipticalGradientTransform(this.scaleX, this.scaleY);

  final double scaleX;
  final double scaleY;

  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) {
    final center = bounds.center;
    return Matrix4.identity()
      ..translateByDouble(center.dx, center.dy, 0, 1)
      ..scaleByDouble(scaleX, scaleY, 1, 1)
      ..translateByDouble(-center.dx, -center.dy, 0, 1);
  }
}

/// Радиальные градиенты редизайна (Figma node 62:825/62:833 "now playing"/
/// "playlists" — "Selected menu item bg" / "Default menu item bg").
/// Значения рассчитаны под пункт меню 240x59: центр сверху-по центру
/// (Alignment(0,-1)), эллипс/окружность заданы в пикселях этого бокса —
/// radius у RadialGradient берётся от меньшей стороны (59).
class RGradients {
  RGradients._();

  /// Активный пункт меню: жёлтый эллипс 272.5x111.6, opacity 0.4 поверх
  /// цвета rgba(250,193,20,0.88) → эффективный альфа 0x5A.
  static const RadialGradient navItemSelected = RadialGradient(
    center: Alignment(0, -1),
    radius: 111.57 / 59,
    colors: [Color(0x5AFAC114), Color(0x00FAC114)],
    transform: REllipticalGradientTransform(272.5 / 111.57, 1),
  );

  /// Неактивный пункт меню (Figma var "Default-menu-item-bg"): CSS
  /// `radial-gradient(269.49% 66.25% at 50% 0%, rgba(255,255,255,.08) 0%,
  /// rgba(255,255,255,0) 100%)` — широкий плоский эллипс, а не узкая
  /// окружность (радиусы в CSS radial-gradient — доли % от своей стороны
  /// бокса, отсюда radius=0.6625 напрямую и scaleX по ширине 240x59).
  static const RadialGradient navItemDefault = RadialGradient(
    center: Alignment(0, -1),
    radius: 0.6625,
    colors: [Color(0x14FFFFFF), Color(0x00FFFFFF)],
    transform: REllipticalGradientTransform(2.6949 * 240 / (0.6625 * 59), 1),
  );

  /// Карточка плейлиста в списке "Плейлисты" (Figma node 1:493) — активный
  /// плейлист: жёлтый эллипс, та же формула что navItemSelected, но под
  /// бокс карточки 604x72 (эллипс шире и площе — соотношение сторон карточки
  /// заметно более вытянутое, чем у пункта меню).
  static const RadialGradient playlistCardSelected = RadialGradient(
    center: Alignment(0, -1),
    radius: 136.16 / 72,
    colors: [Color(0x5AFAC114), Color(0x00FAC114)],
    transform: REllipticalGradientTransform(685.79 / 136.16, 1),
  );

  /// Карточка плейлиста — неактивная: белый эллипс, слабее активной, но
  /// (в отличие от пункта меню) тоже эллипс, а не окружность — под бокс
  /// карточки 604x72.
  static const RadialGradient playlistCardDefault = RadialGradient(
    center: Alignment(0, -1),
    radius: 194.03 / 72,
    colors: [Color(0x14FFFFFF), Color(0x00FFFFFF)],
    transform: REllipticalGradientTransform(400.15 / 194.03, 1),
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

/// Типографика. Шрифт — Manrope (assets/fonts/Manrope-Variable.ttf).
///
/// Каждый стиль явно задаёт `decoration: TextDecoration.none` — у TextStyle
/// неуказанные поля наследуются от ближайшего `DefaultTextStyle` в дереве
/// (его выставляют Scaffold/Dialog/Material и т.п.), и если где-то по цепочке
/// придёт decoration: underline, оно бы протекло во все токены без явного
/// сброса.
class RText {
  RText._();

  static const String fontFamily = 'Manrope';

  static const TextStyle screenTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 20,
    fontWeight: FontWeight.w500,
    color: RColors.textPrimary,
    height: 1.3,
    decoration: TextDecoration.none,
  );

  static const TextStyle body = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    height: 1.5,
    decoration: TextDecoration.none,
  );

  static const TextStyle caption = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w400,
    color: RColors.textTertiary,
    decoration: TextDecoration.none,
  );

  static const TextStyle button = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w500,
    color: RColors.textOnAccent,
    decoration: TextDecoration.none,
  );

  static const TextStyle codeDigit = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.textPrimary,
    decoration: TextDecoration.none,
  );

  static const TextStyle codeSeparator = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    decoration: TextDecoration.none,
  );

  static const TextStyle navItem = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w500,
    color: RColors.textPrimary,
    decoration: TextDecoration.none,
  );

  static const TextStyle navVenueName = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    decoration: TextDecoration.none,
  );

  static const TextStyle navAddress = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    decoration: TextDecoration.none,
  );

  static const TextStyle sectionLabel = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    // Figma: line-height 100% — без явного height Flutter берёт увеличенный
    // built-in line-height шрифта (Manrope), из-за чего текст визуально
    // выглядит мельче/просторнее, чем в макете (баг 67).
    height: 1.0,
    decoration: TextDecoration.none,
  );

  static const TextStyle trackTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w500,
    color: RColors.textPrimary,
    decoration: TextDecoration.none,
  );

  static const TextStyle trackSubtitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    decoration: TextDecoration.none,
  );

  static const TextStyle timeLabel = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    decoration: TextDecoration.none,
  );

  static const TextStyle toastText = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    color: RColors.accent,
    decoration: TextDecoration.none,
  );

  static const TextStyle playlistTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 24,
    fontWeight: FontWeight.w500,
    color: RColors.textPrimary,
    height: 1.2,
    decoration: TextDecoration.none,
  );

  static const TextStyle infoBanner = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w500,
    color: RColors.textSecondary,
    height: 20 / 14,
    decoration: TextDecoration.none,
  );
}
