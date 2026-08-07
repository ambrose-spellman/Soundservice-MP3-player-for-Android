import 'dart:ui';
import 'package:flutter/material.dart';
import '../../providers/app_provider.dart';
import '../../theme/redesign_tokens.dart';

/// Диалог первого запуска — выбор лимита кэша до начала закачки плейлистов.
/// Показывается один раз (AppProvider.shouldShowCacheLimitPrompt), тем же
/// визуальным паттерном, что и showLogoutConfirmDialog (blur-подложка +
/// центрированная карточка), но НЕ закрывается тапом по фону — лимит нужно
/// выбрать осознанно (или явно нажать "Без ограничений").
Future<void> showCacheLimitPromptDialog(
  BuildContext context, {
  required void Function(int gb) onSelected,
}) {
  return showGeneralDialog(
    context: context,
    barrierDismissible: false,
    barrierLabel: 'Выбор лимита кэша',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 200),
    pageBuilder: (context, animation, secondaryAnimation) =>
        const SizedBox.shrink(),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final opacity = animation.value.clamp(0.0, 1.0);
      return BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 8 * opacity, sigmaY: 8 * opacity),
        child: Container(
          color: const Color(0x7A09080F), // Main black @ 48%
          child: FadeTransition(
            opacity: animation,
            child: Center(
              child: _CacheLimitPromptCard(onSelected: onSelected),
            ),
          ),
        ),
      );
    },
  );
}

class _CacheLimitPromptCard extends StatelessWidget {
  const _CacheLimitPromptCard({required this.onSelected});

  final void Function(int gb) onSelected;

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
                  'Ограничить объём кэша?',
                  style: RText.playlistTitle,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: RSpacing.md),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: const Text(
                    'Плеер может скачивать музыку без ограничений или в '
                    'пределах выбранного объёма диска. Это можно изменить '
                    'позже в Настройках.',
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
              _PromptButton(
                label: 'Без ограничений',
                accent: false,
                onTap: () {
                  Navigator.of(context).pop();
                  onSelected(0);
                },
              ),
              for (final gb in AppProvider.cacheLimitGbOptions) ...[
                const SizedBox(width: RSpacing.sm),
                _PromptButton(
                  label: '$gb ГБ',
                  accent: false,
                  onTap: () {
                    Navigator.of(context).pop();
                    onSelected(gb);
                  },
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _PromptButton extends StatelessWidget {
  const _PromptButton({
    required this.label,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final bool accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: accent ? RColors.accent : RColors.border,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        borderRadius: RRadius.mdBr,
        onTap: onTap,
        child: SizedBox(
          height: 48,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: RSpacing.md),
            child: Center(
              child: Text(
                label,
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
