import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Основная жёлтая кнопка редизайна (pill, состояния pressed/disabled/loading).
///
/// Ширина кнопки не меняется при переходе в состояние загрузки: текст остаётся
/// в layout (просто становится невидимым), а лоадер накладывается поверх через
/// Stack — вместо замены ребёнка кнопки, которая схлопывала бы ширину до
/// размера спиннера.
class PrimaryButton extends StatelessWidget {
  const PrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.isLoading = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool isLoading;

  @override
  Widget build(BuildContext context) {
    final effectiveOnPressed = (onPressed != null && !isLoading)
        ? onPressed
        : null;

    return SizedBox(
      height: 48,
      child: ElevatedButton(
        onPressed: effectiveOnPressed,
        style: ButtonStyle(
          elevation: const WidgetStatePropertyAll(0),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: RSpacing.xxl),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: RRadius.mdBr),
          ),
          foregroundColor: const WidgetStatePropertyAll(RColors.textOnAccent),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return RColors.accentDisabled;
            }
            if (states.contains(WidgetState.pressed)) {
              return RColors.accentPressed;
            }
            return RColors.accent;
          }),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Opacity(
              opacity: isLoading ? 0 : 1,
              child: Text(label, style: RText.button),
            ),
            if (isLoading)
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    RColors.textOnAccent,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
