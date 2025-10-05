import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'providers/app_provider.dart';
import 'constants/colors.dart';
import 'screens/auth_screen.dart';
import 'screens/navigation_panel.dart';
import 'widgets/splash_screen.dart';
import 'widgets/loading_skeleton.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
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

        // Загрузка после авторизации - показываем скелетон плеера
        if (provider.isPlaylistLoading || provider.isSkeletonLoading) {
          return const LoadingSkeleton(
            isLoading: true,
            child: NavigationPanel(),
          );
        }

        // Переключение плейлистов - показываем скелетон плеера
        if (provider.isPlaylistSwitching) {
          return const LoadingSkeleton(
            isLoading: true,
            child: NavigationPanel(),
          );
        }

        // Обычная загрузка - показываем простой лоадер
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
          return const NavigationPanel();
        }

        return const AuthScreen();
      },
    );
  }
}
