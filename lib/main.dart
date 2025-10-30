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
  print('🚀 MAIN FUNCTION CALLED - APP STARTING');
  runApp(const MusicPlayerApp());
}

class MusicPlayerApp extends StatelessWidget {
  const MusicPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    print('🏗️ MusicPlayerApp BUILD CALLED');
    return ChangeNotifierProvider(
      create: (context) {
        print('🏗️ Creating AppProvider...');
        return AppProvider()..initialize();
      },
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
        // Ожидание ответа от сервера - показываем splash screen (ВЫСШИЙ ПРИОРИТЕТ)
        if (provider.isWaitingForServerResponse) {
          return const SplashScreen();
        }

        // Скелетон плеера - показываем во время загрузки треков
        if (provider.isSkeletonLoading) {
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

        if (provider.isAuthorized) {
          return const NavigationPanel();
        }

        return const AuthScreen();
      },
    );
  }
}
