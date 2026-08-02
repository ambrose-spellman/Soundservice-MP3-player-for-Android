import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// Возвращает корневую директорию для хранения кэша приложения.
///
/// Windows: C:\Users\<user>\AppData\Local\SoundService (скрыто от пользователя)
/// Остальные платформы: стандартная ApplicationSupport директория
Future<Directory> getAppCacheDirectory() async {
  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      final dir = Directory('$localAppData\\SoundService');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    }
  }
  final dir = await getApplicationSupportDirectory();
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}
