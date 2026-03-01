import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../models/loading_stage.dart';
import '../constants/colors.dart';

/// Единый экран загрузки после авторизации.
/// Показывает этапы: проверка плейлистов → скачивание треков → готово.
class OnboardingLoadingScreen extends StatelessWidget {
  const OnboardingLoadingScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final stage = provider.currentLoadingStage;
        final downloaded = provider.firstTracksDownloaded;
        final total = provider.firstTracksTotal;

        return Container(
          decoration: const BoxDecoration(gradient: AppColors.accentGradient),
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(32.0),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // Логотип
                      SizedBox(
                        width: 100,
                        height: 100,
                        child: Image.asset(
                          'assets/icon/main_logo.png',
                          fit: BoxFit.contain,
                        ),
                      ),

                      const SizedBox(height: 48),

                      // Текст этапа
                      Text(
                        _stageText(stage),
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w500,
                          color: Colors.white,
                        ),
                        textAlign: TextAlign.center,
                      ),

                      const SizedBox(height: 32),

                      // Прогресс-бар для скачивания треков
                      if (stage == LoadingStage.downloadingTracks &&
                          total > 0) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: downloaded / total,
                            backgroundColor: Colors.white.withOpacity(0.3),
                            color: Colors.white,
                            minHeight: 6,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          '$downloaded / $total',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 14,
                          ),
                        ),
                      ] else ...[
                        const SizedBox(
                          width: 32,
                          height: 32,
                          child: CircularProgressIndicator(
                            valueColor:
                                AlwaysStoppedAnimation<Color>(Colors.white),
                            strokeWidth: 2.5,
                          ),
                        ),
                      ],

                      // Ошибка, если есть
                      if (provider.errorMessage != null) ...[
                        const SizedBox(height: 24),
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.2),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            provider.errorMessage!,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  String _stageText(LoadingStage stage) {
    switch (stage) {
      case LoadingStage.checkingPlaylists:
        return 'Проверяем плейлисты...';
      case LoadingStage.downloadingTracks:
        return 'Скачиваем первые треки...';
      case LoadingStage.mixingTracks:
        return 'Подготавливаем плеер...';
      case LoadingStage.ready:
        return 'Готово!';
      case LoadingStage.none:
        return 'Загрузка...';
    }
  }
}
