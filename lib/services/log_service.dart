import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';

/// Пишет все debugPrint-сообщения в ежедневные лог-файлы.
/// Файлы: `AppData\SoundService\logs\log_YYYY-MM-DD.txt`, при переполнении
/// части — продолжение в `log_YYYY-MM-DD_p02.txt`, `_p03` и т.д.
/// Flush каждые 500 мс.
///
/// ВАЖНО: раньше при достижении 5 МБ запись просто ПРЕКРАЩАЛАСЬ до
/// следующего дня — сохранялось самое старое, терялось самое новое. На
/// точке со слабым интернетом / свежей установкой (докачки, ретраи) лимит
/// выбирался к ~11:00, а зависание в 13:00 в лог уже не попадало. Теперь
/// запись не останавливается никогда: части ротируются, а при превышении
/// общего бюджета удаляются САМЫЕ СТАРЫЕ файлы — последние часы всегда на
/// диске. Плюс периодический шум режется фильтром (см. shouldWrite).
///
/// Хранение (selectLogsToDelete): логи старше 7 дней удаляются; последние
/// двое суток защищены — при нехватке места сначала уходят дни 3–7.
/// ВАЖНО: раньше удаление по возрасту шло только при запуске, а точки
/// работают неделями без перезапуска — теперь чистка идёт и при смене суток.
class AppLogger {
  AppLogger._();

  static const int _maxPartBytes = 4 * 1024 * 1024; // 4 МБ на часть
  /// Потолок на все логи вместе.
  static const int maxTotalBytes = 100 * 1024 * 1024;

  /// Потолок на защищённые последние сутки: зацикливание или массовые
  /// загрузки на свежей точке не должны забить диск TV-приставки.
  static const int maxRecentBytes = 60 * 1024 * 1024;

  /// Сегодня + 6 предыдущих дней.
  static const int keepDays = 7;

  /// Сегодня, вчера и позавчера: при любом времени суток это не меньше
  /// 48 часов истории.
  static const int protectedDays = 3;

  static String _logsDir = '';
  static File? _file;
  static final StringBuffer _buf = StringBuffer();
  static Timer? _flushTimer;
  static bool _initialized = false;
  static String _dayKey = '';
  static int _part = 1;

  // ── Фильтр шума ──────────────────────────────────────────────────────
  // Замер по реальному логу клиента (2.5 МБ за 19.5 ч): ~70% объёма —
  // одни и те же строки ежеминутных проверок. Их состояние теперь несёт
  // одна строка [HB] в минуту (ScheduleService._logHeartbeat).

  /// Не пишутся в файл вообще: чистые маркеры ежеминутного тика.
  static const List<String> _dropPrefixes = [
    '[ScheduleService] Updating playlists from server...',
    '[ScheduleService] ===== PERIODIC PLAYLIST CHECK COMPLETED',
    '[ScheduleService] song_is_random skipped',
    '[ScheduleService] initializeCommercialsIfReady() called',
    '[ScheduleService] Commercials already initialized, skip',
    '[ApiService] GET /schedule/playlists',
    '[CommercialService] ===== PERIODIC COMMERCIAL CHECK',
    '[CommercialService] Check time:',
    '[CommercialService] Synced time via',
    '[CommercialService] Auth code:',
    '[CommercialService] commercials fetch skipped',
  ];

  /// Пишутся только когда текст ИЗМЕНИЛСЯ относительно прошлого раза (или
  /// раз в [_repeatEvery]) — статусные строки, которые повторяются каждую
  /// минуту слово в слово. Сюда нельзя добавлять строки-события (старт
  /// воспроизведения, пауза, auto-start и т.п.): их повтор сам по себе
  /// диагностический сигнал.
  static const List<String> _onChangePrefixes = [
    '[ScheduleService] Server returned',
    '[ScheduleService] No changes in playlists',
    '[ScheduleService] Active playlists changed',
    '[ScheduleService] Player is playing, updating shuffled tracks directly',
    '[ScheduleService] Mega playlist updated after active playlists change',
    '[ScheduleService] MEGA-DEBUG',
    '[AudioService] Updated active playlists:',
    '[AudioService] - Active:',
    '[CommercialService] Total commercials in cache:',
    '[CommercialService] No commercials to play at this time',
    '[CommercialService] All commercial tracks local:',
    '[CommercialService] Player is paused — commercial check skipped',
  ];

  static const Duration _repeatEvery = Duration(minutes: 30);
  static final Map<String, String> _lastText = {};
  static final Map<String, DateTime> _lastWritten = {};
  static final RegExp _digits = RegExp(r'\d+');

  /// Решает, писать ли строку в файл. Чистая логика (кроме собственной
  /// памяти о прошлых строках) — вынесена для тестов.
  static bool shouldWrite(String message, DateTime now) {
    for (final p in _dropPrefixes) {
      if (message.startsWith(p)) return false;
    }
    for (final p in _onChangePrefixes) {
      if (!message.startsWith(p)) continue;
      // Ключ — текст без цифр: у каждого плейлиста/счётчика свой слот.
      final key = message.replaceAll(_digits, '#');
      final last = _lastWritten[key];
      if (_lastText[key] == message &&
          last != null &&
          !now.difference(last).isNegative &&
          now.difference(last) < _repeatEvery) {
        return false;
      }
      if (_lastText.length > 500) {
        _lastText.clear();
        _lastWritten.clear();
      }
      _lastText[key] = message;
      _lastWritten[key] = now;
      return true;
    }
    return true;
  }

  /// Сбрасывает память фильтра (для тестов).
  static void resetFilter() {
    _lastText.clear();
    _lastWritten.clear();
  }

  /// Имя файла части: 1 → log_DATE.txt, 2+ → log_DATE_pNN.txt. Лексическая
  /// сортировка имён совпадает с хронологией ('.' < '_').
  static String partFileName(String dayKey, int part) =>
      part <= 1 ? 'log_$dayKey.txt' : 'log_${dayKey}_p${_pad(part)}.txt';

  /// Причина, по которой init() не смог завести логирование ни в одной из
  /// директорий — null, если либо всё получилось, либо init() ещё не
  /// вызывался. Раньше любая ошибка (в т.ч. недоступная для записи
  /// %LOCALAPPDATA%\SoundService\logs — например на киоске с урезанными
  /// правами профиля) тихо проглатывалась пустым catch(_){} — пользователь
  /// находил ПУСТУЮ папку логов без единой подсказки почему, и жаловался
  /// "папка с логами пустая" без возможности её диагностировать. Показывается
  /// в SaveLogButton, когда файлов не нашлось.
  static String? lastInitError;

  static Future<void> init() async {
    if (_initialized) return;
    // ВАЖНО: пробуем несколько директорий по очереди вместо одной жёстко
    // заданной. Если основная (AppData/внешнее хранилище) недоступна для
    // записи — например ограниченный профиль пользователя в Task Scheduler-
    // автозапуске — логирование раньше просто не работало весь сеанс.
    final candidates = <Future<Directory> Function()>[
      _logsBaseDir,
      () async => getApplicationSupportDirectory(),
      () async => Directory.systemTemp,
    ];

    final errors = <String>[];
    for (final getBase in candidates) {
      try {
        final base = await getBase();
        final dir = Directory('${base.path}${Platform.pathSeparator}logs');
        if (!await dir.exists()) await dir.create(recursive: true);
        _logsDir = dir.path;

        await _openTodayFile();
        _cleanupLogs();
        _initialized = true;
        lastInitError = null;
        return;
      } catch (e) {
        errors.add(e.toString());
      }
    }
    lastInitError = errors.join(' | ');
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

  static String _dayKeyOf(DateTime d) =>
      '${_pad(d.year, 4)}-${_pad(d.month)}-${_pad(d.day)}';

  static Future<void> _openTodayFile() async {
    final now = DateTime.now();
    _dayKey = _dayKeyOf(now);
    // Перезапуск в тот же день — продолжаем последнюю существующую часть.
    _part = 1;
    try {
      while (File(
        '$_logsDir${Platform.pathSeparator}${partFileName(_dayKey, _part + 1)}',
      ).existsSync()) {
        _part++;
      }
    } catch (_) {}
    _file = File(
      '$_logsDir${Platform.pathSeparator}${partFileName(_dayKey, _part)}',
    );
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
    final today = DateTime.now();
    // Если наступила новая дата — открываем новый файл
    if (_dayKeyOf(today) != _dayKey) {
      flush();
      _openTodayFile().then((_) => _cleanupLogs());
    }

    if (!shouldWrite(message, today)) return;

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
      // Часть заполнена — НЕ останавливаемся, а продолжаем в следующей.
      if (_file!.lengthSync() >= _maxPartBytes) {
        _rotatePart();
      }
    } catch (_) {
      _file!
          .writeAsString(content, mode: FileMode.append)
          .catchError((Object _) => _file!);
    }
  }

  static void _rotatePart() {
    final next = _part + 1;
    final nextName = partFileName(_dayKey, next);
    _file!.writeAsStringSync(
      '\n[log continues in $nextName]\n',
      mode: FileMode.append,
    );
    _part = next;
    _file = File('$_logsDir${Platform.pathSeparator}$nextName');
    _file!.writeAsStringSync(
      '[continued from ${partFileName(_dayKey, next - 1)}]\n',
      mode: FileMode.append,
    );
    _cleanupLogs();
  }

  /// Удаляет файлы, которые выбрал [selectLogsToDelete]. Текущий файл не
  /// трогает никогда.
  static void _cleanupLogs() {
    try {
      final files = Directory(_logsDir)
          .listSync()
          .whereType<File>()
          .where((f) => _fileDateRe.hasMatch(f.path))
          .toList();
      final sizes = {for (final f in files) f.path: f.lengthSync()};
      final doomed = selectLogsToDelete(
        sizes: sizes,
        now: DateTime.now(),
        currentPath: _file?.path,
      );
      for (final path in doomed) {
        try {
          File(path).deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Какие лог-файлы удалить. Чистая логика — вынесена для тестов.
  /// [sizes] — путь → размер; файлы с чужими именами не трогаются.
  ///
  /// 1. Старше [keepDays] дней — удаляются всегда.
  /// 2. Пока всё вместе больше [maxTotalBytes] — удаляются самые старые из
  ///    НЕзащищённых дней (последние [protectedDays] суток не трогаются).
  /// 3. Если сами защищённые сутки больше [maxRecentBytes] — удаляются их
  ///    самые старые части, кроме текущего файла.
  static List<String> selectLogsToDelete({
    required Map<String, int> sizes,
    required DateTime now,
    String? currentPath,
    int keepDays = AppLogger.keepDays,
    int protectedDays = AppLogger.protectedDays,
    int maxTotalBytes = AppLogger.maxTotalBytes,
    int maxRecentBytes = AppLogger.maxRecentBytes,
  }) {
    final today = DateTime(now.year, now.month, now.day);
    final keepFrom = today.subtract(Duration(days: keepDays - 1));
    final protectFrom = today.subtract(Duration(days: protectedDays - 1));

    final doomed = <String>[];
    final older = <String>[];
    final recent = <String>[];
    // Лексическая сортировка имён = хронология (см. partFileName).
    final paths = sizes.keys.where((p) => _fileDateRe.hasMatch(p)).toList()
      ..sort((a, b) => _baseName(a).compareTo(_baseName(b)));
    for (final path in paths) {
      final m = _fileDateRe.firstMatch(path)!;
      final date = DateTime(int.parse(m.group(1)!), int.parse(m.group(2)!),
          int.parse(m.group(3)!));
      if (path == currentPath) {
        recent.add(path);
      } else if (date.isBefore(keepFrom)) {
        doomed.add(path);
      } else if (date.isBefore(protectFrom)) {
        older.add(path);
      } else {
        recent.add(path);
      }
    }

    int sum(List<String> l) => l.fold(0, (s, p) => s + sizes[p]!);
    var recentTotal = sum(recent);
    var total = recentTotal + sum(older);
    for (final p in older) {
      if (total <= maxTotalBytes) break;
      doomed.add(p);
      total -= sizes[p]!;
    }
    for (final p in recent) {
      if (recentTotal <= maxRecentBytes) break;
      if (p == currentPath) continue;
      doomed.add(p);
      recentTotal -= sizes[p]!;
    }
    return doomed;
  }

  static String _baseName(String path) =>
      path.substring(path.lastIndexOf(RegExp(r'[\\/]')) + 1);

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

  /// Собирает лог за последние [hours] часов от текущего момента — обычно
  /// затрагивает и вчерашний, и сегодняшний файл (ротация по календарным
  /// суткам, см. класс-комментарий), а не просто "сегодняшний файл целиком".
  /// Строки внутри файла хранят только время (без даты, см. log()), поэтому
  /// дата берётся из имени файла — session-разделители/маркеры без временной
  /// метки в начале строки оставляем как есть (это контекст, не шум).
  static final RegExp _fileDateRe =
      RegExp(r'log_(\d{4})-(\d{2})-(\d{2})(?:_p\d+)?\.txt$');

  static Future<String> exportLastHours(int hours) async {
    flush(); // подтягиваем то, что ещё сидит в буфере и не долетело до диска
    final files = await listLogFiles();
    if (files.isEmpty) return '';

    final cutoff = DateTime.now().subtract(Duration(hours: hours));

    // listLogFiles() отдаёт новые сверху — для чтения по порядку разворачиваем.
    final sorted = files.reversed.toList();
    final buf = StringBuffer();

    for (final file in sorted) {
      final match = _fileDateRe.firstMatch(file.path);
      if (match == null) continue;
      final fileDate = DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
      );

      String content;
      try {
        content = await file.readAsString();
      } catch (_) {
        continue;
      }

      buf.write(filterLinesSince(content, fileDate, cutoff));
    }

    return buf.toString();
  }

  /// Чистая логика фильтрации одного файла по времени — вынесена отдельно
  /// от exportLastHours(), чтобы её можно было протестировать без реального
  /// файла на диске (AppLogger читает файлы через приватное статическое
  /// состояние, инициализируемое init(), которое не переопределить в тестах
  /// без platform-канала path_provider).
  ///
  /// [fileDate] — календарная дата файла (из имени log_YYYY-MM-DD.txt);
  /// строки внутри хранят только время (см. log()), поэтому дата
  /// накладывается отдельно. Строки без метки времени в начале (разделители
  /// сессии, маркер лимита размера) оставляем как есть — это контекст, не шум.
  static String filterLinesSince(
    String content,
    DateTime fileDate,
    DateTime cutoff,
  ) {
    final lineRe = RegExp(r'^\[(\d{2}):(\d{2}):(\d{2})\.(\d{3})\]');
    final buf = StringBuffer();
    for (final line in const LineSplitter().convert(content)) {
      final lm = lineRe.firstMatch(line);
      if (lm == null) {
        buf.writeln(line);
        continue;
      }
      final ts = DateTime(
        fileDate.year, fileDate.month, fileDate.day,
        int.parse(lm.group(1)!), int.parse(lm.group(2)!),
        int.parse(lm.group(3)!), int.parse(lm.group(4)!),
      );
      if (!ts.isBefore(cutoff)) {
        buf.writeln(line);
      }
    }
    return buf.toString();
  }

  static String _pad(int v, [int width = 2]) => v.toString().padLeft(width, '0');
}
