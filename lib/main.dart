import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path_provider/path_provider.dart';
import 'providers/app_provider.dart';
import 'constants/colors.dart';
import 'screens/auth_screen.dart';
import 'screens/navigation_panel.dart';
import 'widgets/splash_screen.dart';
import 'widgets/loading_skeleton.dart';
import 'services/log_service.dart';
import 'services/cache_service.dart';
import 'services/api_service.dart';
import 'package:package_info_plus/package_info_plus.dart';

void main() {
  // ВАЖНО: Без этого перехвата необработанное исключение (в build() виджета
  // или в асинхронном коде вне explicit try/catch) улетало в никуда — ни
  // строчки в логе, а экран оставался пустым/белым без единой зацепки для
  // диагностики (баг 76 — "белый экран, после рестарта не помогло, лоадер
  // не появился"). Теперь любая такая ошибка гарантированно попадает в
  // лог-файл до того, как экран замрёт, и ErrorWidget.builder ниже рисует
  // видимое сообщение вместо пустого прямоугольника Flutter release-режима.
  FlutterError.onError = (FlutterErrorDetails details) {
    AppLogger.log(
      '[main] FlutterError: ${details.exceptionAsString()}\n${details.stack}',
    );
    AppLogger.flush(); // на случай, если процесс не переживёт эту ошибку
    FlutterError.presentError(details);
  };
  ErrorWidget.builder = (FlutterErrorDetails details) {
    AppLogger.log(
      '[main] ErrorWidget shown: ${details.exceptionAsString()}',
    );
    AppLogger.flush();
    return Container(
      color: AppColors.primaryBackground,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: const Text(
        'Произошла ошибка. Приложение скоро перезапустится.',
        style: TextStyle(color: Colors.white70, fontSize: 16),
        textAlign: TextAlign.center,
      ),
    );
  };

  runZonedGuarded(_runApp, (error, stack) {
    AppLogger.log('[main] UNCAUGHT ZONE ERROR: $error\n$stack');
    AppLogger.flush();
  });
}

Future<void> _runApp() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Инициализация sqflite для десктопных платформ (Windows, Linux, macOS)
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  // Инициализируем лог-сервис до перехвата debugPrint.
  // Android включён, чтобы с приставок можно было собрать файловые логи для
  // диагностики (раньше логи писались только на Windows).
  if (Platform.isWindows || Platform.isAndroid) {
    await AppLogger.init();

    // Перехватываем глобальный debugPrint — все сообщения из любого сервиса
    // автоматически попадают в лог-файл. Пользователи могут прислать файл.
    final origPrint = foundation.debugPrint;
    foundation.debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null && message.isNotEmpty) {
        AppLogger.log(message);
      }
      origPrint(message, wrapWidth: wrapWidth);
    };
  }

  // Версия плеера уходит на сервер в каждом запросе (ApiService.appVersion).
  try {
    ApiService.appVersion = (await PackageInfo.fromPlatform()).version;
  } catch (e) {
    AppLogger.log('[main] PackageInfo error: $e');
  }
  AppLogger.log('[main] Player version ${ApiService.appVersion}');

  // Pre-warm SharedPreferences — на FORESEE SSD / eMMC первый вызов может
  // занимать секунды (path_provider → SHGetKnownFolderPath → файл на диске).
  // На Celeron N4020 + медленный eMMC + Windows 10 LTSC 1809 чтение файла может
  // занимать 30–60 с. Храним результат и передаём в AppProvider, чтобы вторичный
  // вызов getInstance() не блокировал initialize() (тот же pending Completer).
  AppLogger.log('[main] SharedPreferences pre-warm start');
  SharedPreferences? prewarmedPrefs;
  try {
    prewarmedPrefs = await SharedPreferences.getInstance().timeout(
      const Duration(seconds: 60), // 6× больше: покрывает медленные eMMC
    );
    AppLogger.log('[main] SharedPreferences pre-warm done');
  } catch (e) {
    AppLogger.log('[main] SharedPreferences pre-warm timeout/error: $e');
    // Если файл настроек испорчен (FormatException) — удаляем и пересоздаём.
    // Иначе AppProvider зависнет на втором getInstance() с бесконечным сплешем.
    if (e is FormatException) {
      try {
        final dir = await getApplicationSupportDirectory();
        final file = File('${dir.path}${Platform.pathSeparator}shared_preferences.json');
        if (await file.exists()) {
          await file.delete();
          AppLogger.log('[main] Deleted corrupt shared_preferences.json');
        }
        prewarmedPrefs = await SharedPreferences.getInstance().timeout(
          const Duration(seconds: 10),
        );
        AppLogger.log('[main] SharedPreferences re-created after corruption');
      } catch (e2) {
        AppLogger.log('[main] SharedPreferences recovery failed: $e2');
      }
    }
  }
  // Передаём предзагруженный экземпляр в AppProvider, чтобы он не вызывал
  // getInstance() повторно и не ждал того же зависшего Completer.
  if (prewarmedPrefs != null) {
    AppProvider.setPrewarmedPrefs(prewarmedPrefs);
  }

  // Pre-warm SQLite — openDatabase() на FORESEE SSD занимает 2-5с при первом
  // обращении. Открываем заранее чтобы в ScheduleService.initialize() был кеш.
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    AppLogger.log('[main] SQLite pre-warm start');
    try {
      await CacheService().database.timeout(
        const Duration(seconds: 10),
      );
    } catch (_) {}
    AppLogger.log('[main] SQLite pre-warm done');
  }

  runApp(const MusicPlayerApp());
}

class MusicPlayerApp extends StatelessWidget {
  const MusicPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (context) {
        return AppProvider()..initialize();
      },
      child: MaterialApp(
        title: 'Music Player',
        theme: AppColors.darkTheme,
        home: const AppRouter(),
        debugShowCheckedModeBanner: false,
        // Включаем прокрутку мышью на десктопе (Windows/Linux/macOS)
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          dragDevices: {
            PointerDeviceKind.mouse,
            PointerDeviceKind.touch,
            PointerDeviceKind.stylus,
            PointerDeviceKind.trackpad,
          },
        ),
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
        // Переключение плейлистов поверх плеера — показываем скелетон
        if (provider.currentScreen == AppScreen.player &&
            provider.isPlaylistSwitching) {
          return const LoadingSkeleton(
            isLoading: true,
            child: NavigationPanel(),
          );
        }

        switch (provider.currentScreen) {
          case AppScreen.splash:
            return const SplashScreen();
          case AppScreen.auth:
            return const AuthScreen();
          case AppScreen.player:
            return const NavigationPanel();
        }
      },
    );
  }
}
