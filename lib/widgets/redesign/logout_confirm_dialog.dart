import 'package:flutter/material.dart';
import '../../theme/breakpoints.dart';
import '../../theme/redesign_tokens.dart';
import 'r_modal.dart';

/// Диалог подтверждения выхода из аккаунта (Figma node 1:1403). На телефоне
/// открывается снизу листом, кнопки растягиваются на всю ширину.
Future<void> showLogoutConfirmDialog(
  BuildContext context, {
  required VoidCallback onConfirm,
}) {
  return showRModal<void>(
    context,
    builder: (context) => _LogoutCard(onConfirm: onConfirm),
  );
}

class _LogoutCard extends StatelessWidget {
  const _LogoutCard({required this.onConfirm});

  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final isCompact = context.isCompact;

    // Фокус по умолчанию — на «Отмена»: случайное нажатие OK на пульте не
    // должно разлогинивать точку.
    final cancel = RDialogButton(
      label: 'Отмена',
      autofocus: true,
      onTap: () => Navigator.of(context).pop(),
    );
    final confirm = RDialogButton(
      label: 'Выйти',
      accent: true,
      onTap: () {
        Navigator.of(context).pop();
        onConfirm();
      },
    );

    return RModalCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const RDialogHeader(
            title: 'Выйти из аккаунта?',
            body: 'Вы уверены, что хотите выйти из аккаунта?',
            bodyMaxWidth: 334,
          ),
          const SizedBox(height: RSpacing.xl),
          if (isCompact)
            Row(
              children: [
                Expanded(child: cancel),
                const SizedBox(width: RSpacing.sm),
                Expanded(child: confirm),
              ],
            )
          else
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                cancel,
                const SizedBox(width: RSpacing.sm),
                confirm,
              ],
            ),
        ],
      ),
    );
  }
}
