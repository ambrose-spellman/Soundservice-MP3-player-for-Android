import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// Возвращает корневую директорию для хранения кэша приложения.
///
/// Windows: папка рядом с exe (удобно — всё в одном месте, легко найти и удалить)
/// Остальные платформы: стандартная ApplicationDocuments директория
Future<Directory> getAppCacheDirectory() async {
  if (Platform.isWindows) {
    // Папка рядом с исполняемым файлом: Debug\ или Release\
    final exeDir = File(Platform.resolvedExecutable).parent;
    return exeDir;
  }
  return getApplicationDocumentsDirectory();
}
