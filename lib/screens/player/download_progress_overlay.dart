import 'package:flutter/material.dart';
import '../../constants/colors.dart';

class DownloadProgressOverlay extends StatelessWidget {
  final int current;
  final int total;
  final String text;

  const DownloadProgressOverlay({
    super.key,
    required this.current,
    required this.total,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black.withOpacity(0.7),
      child: Center(
        child: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(
                value: total > 0 ? current / total : 0,
                backgroundColor: AppColors.divider,
                color: AppColors.accent,
                minHeight: 8,
              ),
              const SizedBox(height: 16),
              Text(
                '$text: $current из $total',
                style: const TextStyle(color: Colors.white, fontSize: 18),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
