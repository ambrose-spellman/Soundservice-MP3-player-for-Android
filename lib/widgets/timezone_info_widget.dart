import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../services/timezone_service.dart';

class TimezoneInfoWidget extends StatelessWidget {
  const TimezoneInfoWidget({super.key});

  @override
  Widget build(BuildContext context) {
    final info = TimezoneService.getTimezoneInfo();

    return Card(
      margin: const EdgeInsets.all(16),
      color: AppColors.cardBackground,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.access_time, color: AppColors.accent),
                const SizedBox(width: 8),
                Text(
                  'Информация о времени',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: AppColors.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // Локальное время
            _buildInfoRow('Локальное время:', info['localTime'].toString()),

            // Серверное время
            _buildInfoRow('Серверное время:', info['serverTime'].toString()),

            // Разность часовых поясов
            _buildInfoRow(
              'Разность часовых поясов:',
              '${info['difference']} часов',
            ),

            // UTC смещение устройства
            _buildInfoRow(
              'UTC смещение устройства:',
              '${info['deviceUtcOffset']} часов',
            ),

            // UTC смещение сервера
            _buildInfoRow(
              'UTC смещение сервера:',
              '${info['serverUtcOffset']} часов',
            ),

            // Статус
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: info['isServerTimeAhead']
                    ? Colors.green.withOpacity(0.1)
                    : Colors.blue.withOpacity(0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    info['isServerTimeAhead']
                        ? Icons.arrow_upward
                        : Icons.arrow_downward,
                    color: info['isServerTimeAhead']
                        ? Colors.green
                        : Colors.blue,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    info['isServerTimeAhead']
                        ? 'Серверное время впереди'
                        : 'Серверное время позади',
                    style: TextStyle(
                      fontSize: 12,
                      color: info['isServerTimeAhead']
                          ? Colors.green
                          : Colors.blue,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textPrimary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
