import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// QA-сборки этой ветки собираются с `--dart-define=MIGRATION_QA=true`
/// (см. installer.migration.iss), чтобы данные (кэш треков, SQLite, логи,
/// SharedPreferences-токен) не пересекались с прод-инсталляцией на том же
/// компьютере — без этого обе версии тихо делили бы один и тот же
/// %LOCALAPPDATA%\SoundService, несмотря на разные каталоги установки.
const bool _isMigrationQaBuild = bool.fromEnvironment('MIGRATION_QA');

/// Возвращает корневую директорию для хранения кэша приложения.
///
/// Windows: C:\Users\<user>\AppData\Local\SoundService (скрыто от пользователя)
/// Остальные платформы: стандартная ApplicationSupport директория
Future<Directory> getAppCacheDirectory() async {
  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      final folderName = _isMigrationQaBuild
          ? 'SoundServiceMigration'
          : 'SoundService';
      final dir = Directory('$localAppData\\$folderName');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    }
  }
  final dir = await getApplicationSupportDirectory();
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}
