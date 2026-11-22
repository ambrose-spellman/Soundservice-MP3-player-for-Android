import 'package:flutter/material.dart';
import '../../providers/app_provider.dart';
import '../../theme/breakpoints.dart';
import '../../theme/redesign_tokens.dart';
import 'r_modal.dart';

/// Диалог первого запуска — выбор лимита кэша до начала закачки плейлистов.
/// Показывается один раз (AppProvider.shouldShowCacheLimitPrompt), тем же
/// визуальным паттерном, что и showLogoutConfirmDialog, но НЕ закрывается
/// тапом по фону — лимит нужно выбрать осознанно (или явно нажать
/// "Без ограничений").
Future<void> showCacheLimitPromptDialog(
  BuildContext context, {
  required void Function(int gb) onSelected,
}) {
  return showRModal<void>(
    context,
    dismissible: false,
    barrierLabel: 'Выбор лимита кэша',
    builder: (context) => _CacheLimitPromptCard(onSelected: onSelected),
  );
}

class _CacheLimitPromptCard extends StatelessWidget {
  const _CacheLimitPromptCard({required this.onSelected});

  final void Function(int gb) onSelected;

  void _select(BuildContext context, int gb) {
    Navigator.of(context).pop();
    onSelected(gb);
  }

  @override
  Widget build(BuildContext context) {
    final isCompact = context.isCompact;

    final unlimited = RDialogButton(
      label: 'Без ограничений',
      autofocus: true,
      onTap: () => _select(context, 0),
    );
    final gbButtons = [
      for (final gb in AppProvider.cacheLimitGbOptions)
        RDialogButton(
          label: '$gb ГБ',
          minWidth: 0,
          onTap: () => _select(context, gb),
        ),
    ];

    return RModalCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const RDialogHeader(
            title: 'Ограничить объём кэша?',
            body:
                'Плеер может скачивать музыку без ограничений или в '
                'пределах выбранного объёма диска. Это можно изменить '
                'позже в Настройках.',
          ),
          const SizedBox(height: RSpacing.xl),
          // Пять кнопок в ряд (~460px) в телефон не влезают: на compact —
          // «Без ограничений» отдельной строкой, ГБ — равными долями под ней.
          if (isCompact) ...[
            unlimited,
            const SizedBox(height: RSpacing.sm),
            Row(
              children: [
                for (var i = 0; i < gbButtons.length; i++) ...[
                  if (i > 0) const SizedBox(width: RSpacing.sm),
                  Expanded(child: gbButtons[i]),
                ],
              ],
            ),
          ] else
            // Wrap: на узком окне / при крупном системном шрифте кнопки
            // переносятся на вторую строку, а не вылезают за карточку.
            Wrap(
              alignment: WrapAlignment.center,
              spacing: RSpacing.sm,
              runSpacing: RSpacing.sm,
              children: [unlimited, ...gbButtons],
            ),
        ],
      ),
    );
  }
}
