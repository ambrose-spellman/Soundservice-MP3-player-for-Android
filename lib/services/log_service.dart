import 'dart:async';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';

/// Пишет все debugPrint-сообщения в ежедневные лог-файлы.
/// Файлы: <AppData>\SoundService\logs\log_YYYY-MM-DD.txt
/// Хранит последние 2 дня. Лимит 5 МБ на файл. Flush каждые 500 мс.
class AppLogger {
  AppLogger._();

  static const int _maxFileSizeBytes = 5 * 1024 * 1024; // 5 МБ
  static const int _keepDays = 2;

  static String _logsDir = '';
  static File? _file;
  static final StringBuffer _buf = StringBuffer();
  static Timer? _flushTimer;
  static bool _initialized = false;
  static bool _fileSizeLimitReached = false;

  static Future<void> init() async {
    if (_initialized) return;
    try {
      final base = await _logsBaseDir();
      final dir = Directory('${base.path}${Platform.pathSeparator}logs');
      if (!await dir.exists()) await dir.create(recursive: true);
      _logsDir = dir.path;

      await _openTodayFile();
      _deleteOldLogs(); // в фоне, не ждём
      _initialized = true;
    } catch (_) {}
  }

  /// Базовая директория для логов.
  /// Android: внешняя app-specific директория (/sdcard/Android/data/<pkg>/files)
  /// — доступна через adb pull / файловый менеджер без рут-прав и без разрешений,
  /// чтобы логи с приставок можно было достать. Иначе — общий кэш приложения.
  static Future<Directory> _logsBaseDir() async {
    if (Platform.isAndroid) {
      try {
        final ext = await getExternalStorageDirectory();
        if (ext != null) return ext;
      } catch (_) {}
    }
    return getAppCacheDirectory();
  }

  static Future<void> _openTodayFile() async {
    final now = DateTime.now();
    final name = 'log_${_pad(now.year, 4)}-${_pad(now.month)}-${_pad(now.day)}.txt';
    _file = File('$_logsDir${Platform.pathSeparator}$name');
    // Маркер новой сессии
    final sep = '=' * 60;
    await _file!.writeAsString(
      '$sep\nSession started: $now\n$sep\n',
      mode: FileMode.append,
    );
  }

  /// Вызывается из переопределённого debugPrint в main.dart.
  static void log(String message) {
    if (!_initialized || _file == null) return;
    // Если наступила новая дата — открываем новый файл и сбрасываем лимит
    final today = DateTime.now();
    final expectedName =
        'log_${_pad(today.year, 4)}-${_pad(today.month)}-${_pad(today.day)}.txt';
    if (!_file!.path.endsWith(expectedName)) {
      flush();
      _fileSizeLimitReached = false;
      _openTodayFile();
    }

    // Не пишем если файл превысил лимит
    if (_fileSizeLimitReached) return;

    final ts = '${_pad(today.hour)}:${_pad(today.minute)}:${_pad(today.second)}.${_pad(today.millisecond, 3)}';
    _buf.writeln('[$ts] $message');

    _flushTimer ??= Timer(const Duration(milliseconds: 500), flush);
  }

  /// Принудительный flush (при pause / dispose приложения).
  static void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_buf.isEmpty || _file == null) return;
    final content = _buf.toString();
    _buf.clear();
    try {
      _file!.writeAsStringSync(content, mode: FileMode.append);
      // Проверяем размер после записи
      final size = _file!.lengthSync();
      if (size >= _maxFileSizeBytes && !_fileSizeLimitReached) {
        _fileSizeLimitReached = true;
        _file!.writeAsStringSync(
          '\n[LOG SIZE LIMIT REACHED: ${size ~/ 1024} KB — logging stopped until next day]\n',
          mode: FileMode.append,
        );
      }
    } catch (_) {
      _file!
          .writeAsString(content, mode: FileMode.append)
          .catchError((Object _) => _file!);
    }
  }

  /// Путь к папке логов — показываем в UI.
  static String get logsPath => _logsDir;

  /// Список лог-файлов для отображения (новые сверху).
  static Future<List<File>> listLogFiles() async {
    if (_logsDir.isEmpty) return [];
    final dir = Directory(_logsDir);
    if (!await dir.exists()) return [];
    final files = await dir
        .list()
        .where((e) => e is File && e.path.contains('log_'))
        .map((e) => e as File)
        .toList();
    files.sort((a, b) => b.path.compareTo(a.path));
    return files;
  }

  static void _deleteOldLogs() async {
    try {
      final cutoff = DateTime.now().subtract(Duration(days: _keepDays));
      final dir = Directory(_logsDir);
      await for (final entity in dir.list()) {
        if (entity is File) {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete().catchError((Object _) => entity);
          }
        }
      }
    } catch (_) {}
  }

  static String _pad(int v, [int width = 2]) => v.toString().padLeft(width, '0');
}
