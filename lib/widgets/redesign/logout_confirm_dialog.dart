import 'dart:ui';
import 'package:flutter/material.dart';
import '../../theme/redesign_tokens.dart';

/// Диалог подтверждения выхода из аккаунта (Figma node 1:1403) — та же
/// блюр-подложка, что и у попапа плейлиста (showGeneralDialog +
/// BackdropFilter), т.к. в макете это одинаковый паттерн модалки.
Future<void> showLogoutConfirmDialog(
  BuildContext context, {
  required VoidCallback onConfirm,
}) {
  return showGeneralDialog(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Закрыть',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 200),
    pageBuilder: (context, animation, secondaryAnimation) =>
        const SizedBox.shrink(),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final opacity = animation.value.clamp(0.0, 1.0);
      return BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 8 * opacity, sigmaY: 8 * opacity),
        child: GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          child: Container(
            color: const Color(0x7A09080F), // Main black @ 48%
            child: FadeTransition(
              opacity: animation,
              child: Center(
                child: GestureDetector(
                  onTap: () {},
                  child: _LogoutCard(onConfirm: onConfirm),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _LogoutCard extends StatelessWidget {
  const _LogoutCard({required this.onConfirm});

  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 636,
      padding: const EdgeInsets.symmetric(
        horizontal: RSpacing.lg,
        vertical: 64,
      ),
      decoration: BoxDecoration(
        color: RColors.navBackground,
        borderRadius: RRadius.lgBr,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: RSpacing.sm),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Выйти из аккаунта?',
                  style: RText.playlistTitle,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: RSpacing.md),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 334),
                  child: const Text(
                    'Вы уверены, что хотите выйти из аккаунта?',
                    style: RText.body,
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: RSpacing.xl),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _DialogButton(
                label: 'Отмена',
                background: RColors.border,
                textColor: RColors.textSecondary,
                onTap: () => Navigator.of(context).pop(),
              ),
              const SizedBox(width: RSpacing.sm),
              _DialogButton(
                label: 'Выйти',
                background: RColors.accent,
                textColor: RColors.textOnAccent,
                onTap: () {
                  Navigator.of(context).pop();
                  onConfirm();
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DialogButton extends StatelessWidget {
  const _DialogButton({
    required this.label,
    required this.background,
    required this.textColor,
    required this.onTap,
  });

  final String label;
  final Color background;
  final Color textColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: background,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        borderRadius: RRadius.mdBr,
        onTap: onTap,
        child: SizedBox(
          width: 100,
          height: 48,
          child: Center(
            child: Text(
              label,
              style: RText.button.copyWith(color: textColor),
            ),
          ),
        ),
      ),
    );
  }
}
