import 'package:flutter/material.dart';
import '../../constants/colors.dart';

class LogoutDialog extends StatelessWidget {
  final VoidCallback onLogout;

  const LogoutDialog({super.key, required this.onLogout});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.cardBackground,
      title: const Text(
        'Выйти из аккаунта',
        style: TextStyle(color: AppColors.textPrimary),
      ),
      content: const Text(
        'Вы уверены, что хотите выйти из аккаунта?',
        style: TextStyle(color: AppColors.textSecondary),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(
            'Отмена',
            style: TextStyle(color: AppColors.textSecondary),
          ),
        ),
        TextButton(
          onPressed: () {
            Navigator.of(context).pop();
            onLogout();
          },
          child: const Text('Выйти', style: TextStyle(color: AppColors.accent)),
        ),
      ],
    );
  }
}
