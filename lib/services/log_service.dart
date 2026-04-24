import 'dart:async';
import 'dart:io';
import '../utils/app_directories.dart';

/// Пишет все debugPrint-сообщения в ежедневные лог-файлы.
/// Файлы: <AppData>\SoundService\logs\log_YYYY-MM-DD.txt
/// Хранит последние 7 дней. Flush каждые 500 мс — файл всегда читаем.
class AppLogger {
  AppLogger._();

  static String _logsDir = '';
  static File? _file;
  static final StringBuffer _buf = StringBuffer();
  static Timer? _flushTimer;
  static bool _initialized = false;

  static Future<void> init() async {
    if (_initialized) return;
    try {
      final base = await getAppCacheDirectory();
      final dir = Directory('${base.path}${Platform.pathSeparator}logs');
      if (!await dir.exists()) await dir.create(recursive: true);
      _logsDir = dir.path;

      await _openTodayFile();
      _deleteOldLogs(); // в фоне, не ждём
      _initialized = true;
    } catch (_) {}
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
    // Если наступила новая дата — открываем новый файл
    final today = DateTime.now();
    final expectedName =
        'log_${_pad(today.year, 4)}-${_pad(today.month)}-${_pad(today.day)}.txt';
    if (!_file!.path.endsWith(expectedName)) {
      flush(); // сбрасываем буфер перед сменой файла
      _openTodayFile(); // не await — просто запускаем
    }

    final ts = '${_pad(today.hour)}:${_pad(today.minute)}:${_pad(today.second)}.${_pad(today.millisecond, 3)}';
    _buf.writeln('[$ts] $message');

    // Отложенный flush чтобы не дёргать диск на каждой строке
    _flushTimer ??= Timer(const Duration(milliseconds: 500), flush);
  }

  /// Принудительный flush (при pause / dispose приложения).
  static void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_buf.isEmpty || _file == null) return;
    final content = _buf.toString();
    _buf.clear();
    // Синхронная запись только если файл уже открыт; иначе async
    try {
      _file!.writeAsStringSync(content, mode: FileMode.append);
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
      final cutoff = DateTime.now().subtract(const Duration(days: 7));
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
