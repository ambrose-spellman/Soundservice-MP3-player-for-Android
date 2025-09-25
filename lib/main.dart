import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'providers/app_provider.dart';
import 'constants/colors.dart';
import 'screens/auth_screen.dart';
import 'screens/player_screen.dart';
import 'widgets/splash_screen.dart';
import 'widgets/loading_skeleton.dart';

void main() {
  runApp(const MusicPlayerApp());
}

class MusicPlayerApp extends StatelessWidget {
  const MusicPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (context) => AppProvider()..initialize(),
      child: MaterialApp(
        title: 'Sound Service',
        theme: AppColors.darkTheme,
        home: const AppRouter(),
        debugShowCheckedModeBanner: false,
      ),
    );
  }
}

class AppRouter extends StatelessWidget {
  const AppRouter({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        // Первоначальная загрузка - показываем splash screen
        if (provider.isInitialLoading) {
          return const SplashScreen();
        }

        // Загрузка с API - показываем скелетон
        if (provider.isApiLoading) {
          return const LoadingSkeleton(
            isLoading: true,
            child: Scaffold(
              backgroundColor: AppColors.primaryBackground,
              body: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    CircularProgressIndicator(
                      valueColor: AlwaysStoppedAnimation<Color>(
                        AppColors.accent,
                      ),
                    ),
                    SizedBox(height: 16),
                    Text(
                      'Загрузка плейлистов...',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 16,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        // Переключение плейлистов - показываем скелетон плеера
        if (provider.isPlaylistSwitching) {
          return const LoadingSkeleton(isLoading: true, child: PlayerScreen());
        }

        // Загрузка первых треков плейлиста - показываем скелетон плеера
        if (provider.isPlaylistLoading) {
          return const LoadingSkeleton(isLoading: true, child: PlayerScreen());
        }

        // Обычная загрузка
        if (provider.isLoading) {
          return const Scaffold(
            backgroundColor: AppColors.primaryBackground,
            body: Center(
              child: CircularProgressIndicator(
                valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
              ),
            ),
          );
        }

        if (provider.isAuthenticated) {
          return const PlayerScreen();
        }

        return const AuthScreen();
      },
    );
  }
}
