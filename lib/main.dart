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
        // Используем централизованное состояние приложения из AppProvider
        // Это упрощает логику и устраняет дублирование кода
        switch (provider.currentState) {
          case AppState.initializing:
            return const SplashScreen();

          case AppState.downloadingInitialTracks:
            // Во время загрузки первых треков показываем NavigationPanel
            // с прогресс-баром (обрабатывается внутри NavigationPanel)
            return const NavigationPanel();

          case AppState.loadingSkeleton:
            return const LoadingSkeleton(
              isLoading: true,
              child: NavigationPanel(),
            );

          case AppState.ready:
            return const NavigationPanel();

          case AppState.unauthorized:
            return const AuthScreen();
        }
      },
    );
  }
}
