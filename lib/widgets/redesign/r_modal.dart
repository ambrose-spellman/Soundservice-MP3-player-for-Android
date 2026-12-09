import 'dart:ui';

import 'package:flutter/material.dart';

import '../../theme/breakpoints.dart';
import '../../theme/redesign_tokens.dart';

/// Общая модалка редизайна (Figma: блюр-подложка Main black @ 48% +
/// карточка navBackground). Раньше этот showGeneralDialog был скопирован в
/// три диалога, а карточки — фиксированной ширины 636px, что не влезает в
/// телефон.
///
/// Раскладка:
///  * compact (телефон) — bottom sheet: прибита к низу, во всю ширину,
///    скругление только сверху, выезжает снизу;
///  * medium/expanded — центрированная карточка как в макете (fade).
///
/// Внутри [builder] используйте [RModalCard] — она сама подстраивает ширину,
/// скругления и нижний safe-area под текущую раскладку.
Future<T?> showRModal<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool dismissible = true,
  String barrierLabel = 'Закрыть',
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: dismissible,
    barrierLabel: barrierLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (context, animation, secondaryAnimation) => builder(context),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final opacity = animation.value.clamp(0.0, 1.0);
      final isSheet = context.isCompact;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );

      // Тап по самой карточке не должен закрывать модалку.
      final card = GestureDetector(onTap: () {}, child: child);

      return BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 8 * opacity, sigmaY: 8 * opacity),
        child: GestureDetector(
          // Блюр-контейнер закрывает весь экран и перехватывает тапы до
          // barrierDismissible-барьера под ним — закрываем явно сами.
          onTap: dismissible ? () => Navigator.of(context).pop() : null,
          child: Container(
            color: Color.fromRGBO(9, 8, 15, 0.48 * opacity),
            child: isSheet
                ? Align(
                    alignment: Alignment.bottomCenter,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 1),
                        end: Offset.zero,
                      ).animate(curved),
                      child: card,
                    ),
                  )
                : FadeTransition(
                    opacity: animation,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(RSpacing.lg),
                        child: card,
                      ),
                    ),
                  ),
          ),
        ),
      );
    },
  );
}

/// Поверхность модалки. На широком экране — карточка [width]x[height] со
/// скруглением со всех сторон (как в Figma); на телефоне — лист во всю
/// ширину, высота ограничена [compactHeightFactor] от высоты экрана.
class RModalCard extends StatelessWidget {
  const RModalCard({
    super.key,
    required this.child,
    this.width = 636,
    this.height,
    this.compactHeightFactor = 0.9,
    this.padding = const EdgeInsets.symmetric(
      horizontal: RSpacing.lg,
      vertical: 64,
    ),
    this.compactPadding = const EdgeInsets.fromLTRB(
      RSpacing.lg,
      RSpacing.xl,
      RSpacing.lg,
      RSpacing.xl,
    ),
    this.background,
  });

  final Widget child;
  final double width;

  /// Фиксированная высота (для попапа со списком). null — по контенту.
  final double? height;

  /// Доля высоты экрана для листа на телефоне, если задан [height].
  final double compactHeightFactor;

  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry compactPadding;

  /// Слой под контентом поверх navBackground (напр. glow-картинка попапа).
  final Widget? background;

  /// [value], ужатое до [available], но не меньше 0.
  ///
  /// ВАЖНО: num.clamp(0, max) бросает ArgumentError, когда max < 0. При
  /// свёрнутом окне Windows Flutter сообщает размер 0x0, "экран минус
  /// отступы" становится отрицательным — и открытый попап падал красным
  /// экраном ошибки.
  @visibleForTesting
  static double clampToAvailable(double value, double available) =>
      value.clamp(0.0, available < 0 ? 0.0 : available);

  @override
  Widget build(BuildContext context) {
    final isSheet = context.isCompact;
    final screen = MediaQuery.sizeOf(context);
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    final radius = isSheet
        ? const BorderRadius.vertical(top: Radius.circular(RRadius.xl))
        : RRadius.lgBr;

    double? effectiveHeight;
    if (height != null) {
      effectiveHeight = isSheet
          ? screen.height * compactHeightFactor
          // Окно десктопа может быть ниже макетных 476px.
          : clampToAvailable(height!, screen.height - RSpacing.xxl * 2);
    }

    final resolvedPadding = (isSheet ? compactPadding : padding).add(
      EdgeInsets.only(bottom: isSheet ? bottomInset : 0),
    );

    Widget content = Padding(padding: resolvedPadding, child: child);
    if (height == null) {
      // Контент по высоте, но не выше экрана — иначе прокрутка.
      content = ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: screen.height * (isSheet ? compactHeightFactor : 0.9),
        ),
        child: SingleChildScrollView(child: content),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: SizedBox(
        // Окно уже макетной карточки (600–670px) — сжимаем, а не обрезаем.
        width: isSheet
            ? screen.width
            : clampToAvailable(width, screen.width - RSpacing.lg * 2),
        height: effectiveHeight,
        child: ClipRRect(
          borderRadius: radius,
          child: Stack(
            fit: height == null ? StackFit.loose : StackFit.expand,
            children: [
              const Positioned.fill(
                child: ColoredBox(color: RColors.navBackground),
              ),
              if (background != null) Positioned.fill(child: background!),
              content,
            ],
          ),
        ),
      ),
    );
  }
}

/// Кнопка диалога (Figma: "Отмена"/"Выйти", 48px, rounded12). Раньше было
/// два одинаковых приватных виджета в logout/cache-диалогах.
class RDialogButton extends StatelessWidget {
  const RDialogButton({
    super.key,
    required this.label,
    required this.onTap,
    this.accent = false,
    this.minWidth = 100,
    this.autofocus = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool accent;
  final double minWidth;

  /// На ТВ без начального фокуса пульт «не знает», с чего начать.
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: accent ? RColors.accent : RColors.border,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        borderRadius: RRadius.mdBr,
        autofocus: autofocus,
        focusColor: accent ? RColors.accentPressed : RColors.focusOverlay,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: minWidth, minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: RSpacing.md),
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                textAlign: TextAlign.center,
                style: RText.button.copyWith(
                  color: accent ? RColors.textOnAccent : RColors.textSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Заголовок + описание диалога (Figma node 1:1403).
class RDialogHeader extends StatelessWidget {
  const RDialogHeader({
    super.key,
    required this.title,
    required this.body,
    this.bodyMaxWidth = 420,
  });

  final String title;
  final String body;
  final double bodyMaxWidth;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: RSpacing.sm),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title, style: RText.playlistTitle, textAlign: TextAlign.center),
          const SizedBox(height: RSpacing.md),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: bodyMaxWidth),
            child: Text(body, style: RText.body, textAlign: TextAlign.center),
          ),
        ],
      ),
    );
  }
}
