import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../utils/app_directories.dart';

/// Резервная копия auth_code/auth_token — независимая от SharedPreferences.
///
/// ВАЖНО: SharedPreferences на Windows хранит ВСЕ настройки одним JSON-файлом
/// (shared_preferences.json), который перезаписывается целиком при КАЖДОМ
/// prefs.setString(). Если процесс прерывается (аварийное завершение,
/// перезагрузка ПК, kill) ровно в момент записи — файл остаётся
/// truncated/битым ("FormatException: Unexpected character (at character 1)"
/// — реальный случай из лога клиента, воспроизведено на двух точках). main.dart
/// уже умеет такое восстанавливать (удаляет и пересоздаёт пустой файл), но
/// вместе с файлом теряются ВСЕ настройки, включая код авторизации —
/// пользователю приходится заново вводить код на физическом устройстве
/// (баг: "код безопасности выкидывает", на самом деле не серверный логаут
/// — в логе нет ни одного 401/Unauthorized).
///
/// Храним code/token ДОПОЛНИТЕЛЬНО в отдельном маленьком файле через
/// temp+rename — та же атомарная запись, что уже используется в проекте для
/// скачивания треков (CacheService.downloadAndCacheTrackWithCover). Даже
/// если shared_preferences.json будет потерян, код восстанавливается отсюда
/// без участия пользователя.
class AuthBackup {
  const AuthBackup({required this.code, this.token});
  final String code;
  final String? token;
}

class AuthBackupService {
  AuthBackupService._();

  static const _fileName = 'auth_backup.json';

  static Future<File> _file({Directory? cacheDir}) async {
    final dir = cacheDir ?? await getAppCacheDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_fileName');
  }

  static Future<void> save({
    required String code,
    String? token,
    Directory? cacheDir,
  }) async {
    try {
      final file = await _file(cacheDir: cacheDir);
      final tempFile = File('${file.path}.tmp');
      final json = jsonEncode({'auth_code': code, 'auth_token': token});
      await tempFile.writeAsString(json, flush: true);
      await tempFile.rename(file.path);
    } catch (e) {
      debugPrint('[AuthBackupService] save error: $e');
    }
  }

  static Future<AuthBackup?> load({Directory? cacheDir}) async {
    try {
      final file = await _file(cacheDir: cacheDir);
      if (!await file.exists()) return null;
      final content = await file.readAsString();
      final data = jsonDecode(content) as Map<String, dynamic>;
      final code = data['auth_code'] as String?;
      if (code == null || code.isEmpty) return null;
      return AuthBackup(code: code, token: data['auth_token'] as String?);
    } catch (e) {
      debugPrint('[AuthBackupService] load error: $e');
      return null;
    }
  }

  static Future<void> clear({Directory? cacheDir}) async {
    try {
      final file = await _file(cacheDir: cacheDir);
      if (await file.exists()) await file.delete();
      final tempFile = File('${file.path}.tmp');
      if (await tempFile.exists()) await tempFile.delete();
    } catch (e) {
      debugPrint('[AuthBackupService] clear error: $e');
    }
  }
}
