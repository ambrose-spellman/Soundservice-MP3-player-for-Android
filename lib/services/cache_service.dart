import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';
import 'package:sqflite/sqflite.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' as foundation; // Добавляем этот импорт
import '../models/playlist.dart';
import '../models/cached_track.dart';

const bool _cacheServiceLogsEnabled = false;

void debugPrint(String? message, {int? wrapWidth}) {
  if (_cacheServiceLogsEnabled) {
    foundation.debugPrint(message, wrapWidth: wrapWidth);
  }
}

class CacheService {
  static Database? _database;
  static const String _tableName = 'playlists';

  // Map для отслеживания текущих скачиваний треков
  final Map<int, bool> _downloadingTracks = {}; // trackId -> isDownloading

  // Stream для уведомления об изменении статуса скачивания
  final StreamController<Map<int, bool>> _downloadStatusController =
      StreamController<Map<int, bool>>.broadcast();

  Stream<Map<int, bool>> get downloadStatusStream =>
      _downloadStatusController.stream;

  // Очередь для фоновой докачки треков
  final List<_DownloadTask> _backgroundDownloadQueue = [];
  bool _isBackgroundDownloading = false;

  // Токен отмены для всех in-flight Dio загрузок.
  // Вызывается в cancelAllDownloads() перед clearCache() чтобы освободить
  // file handles — без этого Directory.delete(recursive:true) падает на Windows
  // потому что OS блокирует файл открытый процессом Dio.
  CancelToken _downloadCancelToken = CancelToken();

  // Измерение скорости последнего скачивания (байт/сек)
  int _lastDownloadSpeedBytesPerSecond = 0;
  int get downloadSpeedBytesPerSecond => _lastDownloadSpeedBytesPerSecond;

  // Прогресс скачивания текущего трека в байтах (для UI прогресс-бара)
  int _currentTrackDownloadReceived = 0;
  int _currentTrackDownloadTotal = 0;
  int get currentTrackDownloadReceived => _currentTrackDownloadReceived;
  int get currentTrackDownloadTotal => _currentTrackDownloadTotal;

  // Счётчик попыток скачивания каждого trackId за сессию.
  // Здоровое значение = 1. Если > 1 — что-то заставляет нас качать тот же
  // трек повторно (orphan dir, race condition, дефект в guard'е). Это прямой
  // сигнал о лишнем трафике на сервер.
  // STATIC: CacheService инстанциируется в разных местах (ScheduleService,
  // main.dart, track_info.dart) — нужен глобальный счётчик за процесс.
  // Логируется WARN при count >= 2, summary дампится по запросу.
  static final Map<int, int> _downloadAttemptsBySession = {};
  static Map<int, int> get downloadAttemptsBySession =>
      Map.unmodifiable(_downloadAttemptsBySession);

  /// Возвращает строку с топ-N треков по числу повторных скачиваний за сессию.
  /// Используется для сохранения в лог-файл (кнопка "сохранить лог" в UI).
  static String dumpDownloadAttemptsSummary({int topN = 20}) {
    if (_downloadAttemptsBySession.isEmpty) {
      return '[CacheService] download attempts: empty (no downloads this session)';
    }
    final repeated = _downloadAttemptsBySession.entries
        .where((e) => e.value >= 2)
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = _downloadAttemptsBySession.values
        .fold<int>(0, (s, v) => s + v);
    final unique = _downloadAttemptsBySession.length;
    final buf = StringBuffer()
      ..writeln('[CacheService] download attempts summary:')
      ..writeln('  total attempts: $total')
      ..writeln('  unique tracks: $unique')
      ..writeln('  tracks downloaded >1×: ${repeated.length}');
    for (final e in repeated.take(topN)) {
      buf.writeln('  trackId=${e.key}: ${e.value}× attempts');
    }
    return buf.toString();
  }

  /// Сбрасывает счётчик. Вызывается при logout — новая сессия = новый счёт.
  static void resetDownloadAttemptCounts() {
    _downloadAttemptsBySession.clear();
  }

  // ===== ЛИМИТ ОБЪЁМА КЭША =====
  //
  // STATIC по той же причине, что и _downloadAttemptsBySession выше:
  // CacheService создаётся в разных местах (main.dart, song_item_row.dart,
  // track_info.dart) как одноразовый инстанс для разовых вызовов, но
  // реальную загрузку треков ведёт только один долгоживущий инстанс внутри
  // ScheduleService. Лимит и счётчик размера должны быть одни на процесс,
  // а не по инстансу.

  /// null = без ограничений (режим по умолчанию). Иначе — жёсткий лимит в
  /// байтах, выставляется из AppProvider.setCacheLimitGb().
  static int? cacheLimitBytes;

  /// ID трека, который сейчас реально играет — если задан, автоматическая
  /// LRU-эвикция ниже (см. isOverCacheLimit gate в downloadAndCacheTrackWithCover)
  /// никогда не удалит именно его, даже если он самый "давний" по LRU.
  /// Выставляется один раз из ScheduleService.
  static int? Function()? currentlyPlayingTrackIdProvider;

  /// Текущий известный размер кэша в байтах — считается один раз через
  /// полный обход диска (ensureCacheSizeInitialized), затем обновляется
  /// инкрементально на каждой закачке/удалении, чтобы не гонять
  /// getCacheSizeBytes() (полный обход файловой системы) перед каждым треком.
  static int _cachedTotalBytes = 0;
  static bool _cacheSizeInitialized = false;

  /// Считает реальный размер кэша с диска один раз за процесс (или когда
  /// [force] — например, после ручной операции в обход этого класса).
  /// Дальше размер поддерживается инкрементально.
  Future<void> ensureCacheSizeInitialized({bool force = false}) async {
    if (_cacheSizeInitialized && !force) return;
    _cachedTotalBytes = await getCacheSizeBytes();
    _cacheSizeInitialized = true;
    foundation.debugPrint(
      '[CacheService] Cache size initialized: '
      '${(_cachedTotalBytes / 1024 / 1024).toStringAsFixed(1)} MB',
    );
  }

  int get cachedTotalBytes => _cachedTotalBytes;

  bool get isOverCacheLimit =>
      cacheLimitBytes != null && _cachedTotalBytes >= cacheLimitBytes!;

  /// Консервативный нижний порог размера аудиофайла для его заявленной
  /// длительности (в секундах) — ~64 Кбит/с (8000 байт/с), ниже которого
  /// реальный MP3-микс практически никогда не бывает. Используется как
  /// минимум при приёмке скачанного файла — особенно важно, когда сервер не
  /// прислал Content-Length и единственная другая проверка размера (точное
  /// совпадение с expectedSize) пропускается целиком. См. комментарий на
  /// месте использования в downloadAndCacheTrackWithCover().
  @foundation.visibleForTesting
  static int minExpectedAudioBytes(int durationSeconds) {
    const minBytesPerSecond = 8000; // ~64 Кбит/с
    const flatFloor = 10240; // старый фиксированный минимум — защита от пустых/нулевых ответов
    if (durationSeconds <= 0) return flatFloor;
    final byDuration = durationSeconds * minBytesPerSecond;
    return byDuration > flatFloor ? byDuration : flatFloor;
  }

  /// Записывает момент, когда трек реально начал играть — источник данных
  /// для LRU-вытеснения (evictLruUntilUnderLimit). Fire-and-forget, тихо
  /// игнорирует отсутствие метаданных (трек мог не быть кеширован).
  Future<void> markTrackPlayed(int trackId) async {
    try {
      final dir = await getAppCacheDirectory();
      final metadataPath = join(dir.path, 'track_cache', '$trackId', 'metadata.json');
      final existing = await CachedTrack.loadMetadata(metadataPath);
      if (existing == null) return;
      final updated = existing.copyWith(lastPlayedAt: DateTime.now());
      await updated.saveMetadata(metadataPath);
    } catch (e) {
      debugPrint('[CacheService] markTrackPlayed($trackId) error: $e');
    }
  }

  /// Удаляет аудиофайл (и метаданные) трека из кеша, не трогая сам трек в
  /// плейлисте — используется когда уже скачанный файл оказался битым
  /// (например обрезан на медленном канале мимо проверки размера при
  /// скачивании — см. minExpectedAudioBytes/AudioPlayerService.
  /// isDurationSuspiciouslyShort). После удаления isTrackCached() для этого
  /// трека снова вернёт false, и трек естественным образом попадёт в
  /// следующий проход циклов докачки — отдельно форсировать передокачку
  /// здесь не нужно. Папка трека (track_cache/<id>/) не удаляется целиком,
  /// чтобы не трогать уже скачанную обложку, если она валидна.
  Future<void> deleteCorruptTrackFile(int trackId, {Directory? cacheDir}) async {
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackDir = join(dir.path, 'track_cache', '$trackId');
      final audioFile = File(join(trackDir, 'audio.mp3'));
      if (await audioFile.exists()) {
        await audioFile.delete();
        debugPrint('[CacheService] Deleted corrupt audio file for track $trackId');
      }
      final metadataFile = File(join(trackDir, 'metadata.json'));
      if (await metadataFile.exists()) {
        await metadataFile.delete();
      }
    } catch (e) {
      debugPrint('[CacheService] deleteCorruptTrackFile($trackId) error: $e');
    }
  }

  /// Регистрирует попытку скачивания трека и логирует если повторная.
  /// Вызывается из ВСЕХ точек, где реально стартует HTTP-загрузка.
  void _logDownloadAttempt(int trackId, String source) {
    final count = (_downloadAttemptsBySession[trackId] ?? 0) + 1;
    _downloadAttemptsBySession[trackId] = count;
    if (count == 1) {
      foundation.debugPrint(
        '[CacheService] DOWNLOAD trackId=$trackId source=$source',
      );
    } else {
      foundation.debugPrint(
        '[CacheService] ⚠️ REPEAT DOWNLOAD trackId=$trackId source=$source '
        'attempt#$count — investigate (orphan dir? guard miss?)',
      );
    }
  }

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDatabase();
    return _database!;
  }

  Future<Database> _initDatabase() async {
    final cacheDir = await getAppCacheDirectory();
    String path = join(cacheDir.path, 'music_player.db');
    return await openDatabase(
      path,
      version: 1,
      onCreate: (Database db, int version) async {
        await db.execute('''
          CREATE TABLE $_tableName (
            id INTEGER PRIMARY KEY,
            name TEXT,
            start_time TEXT,
            end_time TEXT,
            days TEXT,
            start_date TEXT,
            end_date TEXT,
            tracks TEXT
          )
        ''');
      },
    );
  }

  Future<void> cachePlaylists(List<Playlist> playlists) async {
    final db = await database;
    await db.transaction((txn) async {
      // Очищаем старые данные
      await txn.delete(_tableName);

      // Сохраняем новые плейлисты
      for (Playlist playlist in playlists) {
        await txn.insert(_tableName, {
          'id': playlist.id,
          'name': playlist.name,
          'start_time': playlist.startTime,
          'end_time': playlist.endTime,
          'days': jsonEncode(playlist.days),
          'start_date': playlist.startDate,
          'end_date': playlist.endDate,
          'tracks': _tracksToJson(playlist.tracks),
        });
      }
    });
  }

  Future<List<Playlist>> getCachedPlaylists() async {
    try {
      final db = await database;
      debugPrint('[CacheService] Querying database for cached playlists...');
      final List<Map<String, dynamic>> maps = await db.query(_tableName);
      debugPrint('[CacheService] Found ${maps.length} playlists in database');

      final playlists = maps.map((map) {
        return Playlist(
          id: map['id'],
          name: map['name'],
          startTime: map['start_time'],
          endTime: map['end_time'],
          days: map['days'] != null
              ? List<int>.from(jsonDecode(map['days']))
              : <int>[],
          startDate: map['start_date'] ?? '01.01.1970',
          endDate: map['end_date'] ?? '31.12.2099',
          tracks: _tracksFromJson(map['tracks']),
        );
      }).toList();

      debugPrint(
        '[CacheService] Successfully loaded ${playlists.length} playlists from cache',
      );
      return playlists;
    } catch (e) {
      debugPrint('[CacheService] Error loading cached playlists: $e');
      return [];
    }
  }

  /// Отменяет все in-flight Dio загрузки и сбрасывает токен.
  /// Вызывать ДО clearCache() при logout — иначе Windows блокирует директорию.
  void cancelAllDownloads() {
    _downloadCancelToken.cancel('logout');
    _downloadCancelToken = CancelToken();
    _downloadingTracks.clear();
    _currentTrackDownloadReceived = 0;
    _currentTrackDownloadTotal = 0;
    // Сбрасываем счётчик попыток — после logout новая сессия с нуля.
    resetDownloadAttemptCounts();
    debugPrint('[CacheService] All downloads cancelled');
  }

  Future<void> clearCache() async {
    // Очищаем базу данных
    final db = await database;
    await db.delete(_tableName);
    
    // ВАЖНО: Удаляем все физические файлы треков из кеша
    try {
      final dir = await getAppCacheDirectory();
      
      // Удаляем новую структуру кеша (track_cache)
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (await trackCacheDir.exists()) {
        await trackCacheDir.delete(recursive: true);
        debugPrint('[CacheService] Track cache directory deleted');
      }
      
      // Удаляем старую структуру кеша (audio_cache) для совместимости
      final audioCacheDir = Directory(join(dir.path, 'audio_cache'));
      if (await audioCacheDir.exists()) {
        await audioCacheDir.delete(recursive: true);
        debugPrint('[CacheService] Audio cache directory deleted');
      }
      
      debugPrint('[CacheService] All cached files deleted successfully');
    } catch (e) {
      debugPrint('[CacheService] Error deleting cached files: $e');
    }
    _cachedTotalBytes = 0;
    _cacheSizeInitialized = true;
  }

  String _tracksToJson(List<Track> tracks) {
    return jsonEncode(tracks.map((track) => track.toJson()).toList());
  }

  List<Track> _tracksFromJson(String tracksJson) {
    try {
      final List<dynamic> tracksList = jsonDecode(tracksJson);
      return tracksList.map((track) => Track.fromJson(track)).toList();
    } catch (e) {
      return [];
    }
  }

  /// Скачивает аудиофайл по url, если его нет локально, и возвращает путь к файлу
  /// ОБНОВЛЕНО: Использует новую структуру кеша, но сохраняет совместимость
  Future<String?> downloadAndCacheAudio(
    String url,
    int trackId, {
    int maxRetries = 5, // Увеличиваем количество попыток
    bool forceRedownload = false,
  }) async {
    // Сначала проверяем новую структуру кеша
    final cachedTrack = await loadCachedTrack(trackId);
    if (cachedTrack != null && await cachedTrack.hasAudio()) {
      if (!forceRedownload) {
        debugPrint(
          '[CacheService] Аудио уже существует в новой структуре: ${cachedTrack.audioPath}',
        );
        return cachedTrack.audioPath;
      } else {
        debugPrint(
          '[CacheService] Принудительная перезагрузка, удаляем старый файл',
        );
        final oldFile = File(cachedTrack.audioPath);
        if (await oldFile.exists()) {
          await oldFile.delete();
        }
      }
    }

    // Fallback к старой структуре для совместимости
    final dir = await getAppCacheDirectory();
    final filePath = join(dir.path, 'audio_cache', '$trackId.mp3');
    final file = File(filePath);

    // Если файл существует и не требуется принудительная перезагрузка
    if (!forceRedownload && await file.exists()) {
      // Проверяем, что файл не поврежден (размер > 0)
      final fileSize = await file.length();
      if (fileSize > 0) {
        debugPrint(
          '[CacheService] Файл уже существует: $filePath (размер: $fileSize байт)',
        );
        return filePath;
      } else {
        debugPrint(
          '[CacheService] Файл поврежден (размер: 0), перезагружаем...',
        );
        await file.delete(); // Удаляем поврежденный файл
      }
    }

    // Помечаем трек как скачиваемый
    _downloadingTracks[trackId] = true;
    _downloadStatusController.add(Map.from(_downloadingTracks));

    // Логируем попытку — если это не 1-я в сессии, значит что-то заставляет
    // нас качать тот же трек повторно (см. dumpDownloadAttemptsSummary).
    _logDownloadAttempt(trackId, 'downloadAndCacheAudio');

    // Создаём новую структуру кеша
    final trackDir = join(dir.path, 'track_cache', '$trackId');
    final trackDirFile = Directory(trackDir);
    await trackDirFile.create(recursive: true);

    for (int attempt = 1; attempt <= maxRetries; attempt++) {
      try {
        debugPrint(
          '[CacheService] Попытка $attempt/$maxRetries скачивания трека $trackId',
        );

        final newAudioPath = join(trackDir, 'audio.mp3');
        final tempAudioPath = join(trackDir, 'audio.mp3.tmp');
        final tempAudioFile = File(tempAudioPath);

        // Удаляем временный файл от предыдущей неудачной попытки
        if (await tempAudioFile.exists()) {
          await tempAudioFile.delete();
        }

        // Скачиваем файл с увеличенными таймаутами
        final dio = Dio();
        dio.options.connectTimeout = const Duration(
          seconds: 45,
        ); // Увеличиваем таймауты
        dio.options.receiveTimeout = const Duration(seconds: 120);
        dio.options.sendTimeout = const Duration(seconds: 45);

        // Добавляем обработчик прогресса и получаем ожидаемый размер
        int? expectedSize;
        await dio.download(
          url,
          tempAudioPath,
          cancelToken: _downloadCancelToken,
          onReceiveProgress: (received, total) {
            if (total != -1) {
              expectedSize =
                  total; // Сохраняем ожидаемый размер из Content-Length
              // Прогресс скачивания скрыт для уменьшения логов
              // final progress = (received / total * 100).toStringAsFixed(1);
              // debugPrint('[CacheService] Прогресс скачивания $trackId: $progress%');
            }
          },
        );

        // Проверяем, что файл скачался корректно
        if (await tempAudioFile.exists()) {
          final fileSize = await tempAudioFile.length();

          // Проверка 1: Файл не пустой
          if (fileSize == 0) {
            throw Exception('Файл скачался, но размер равен 0');
          }

          // Проверка 2: Если известен ожидаемый размер - проверяем полноту скачивания
          if (expectedSize != null && fileSize != expectedSize) {
            debugPrint(
              '[CacheService] ВНИМАНИЕ: Размер файла ($fileSize байт) не совпадает с ожидаемым ($expectedSize байт)',
            );
            throw Exception(
              'Файл скачался не полностью: получено $fileSize из $expectedSize байт',
            );
          }

          // Проверка 3: Файл должен быть минимум 10 KB (защита от пустых ответов)
          if (fileSize < 10240) {
            debugPrint(
              '[CacheService] ВНИМАНИЕ: Файл слишком маленький ($fileSize байт), возможно поврежден',
            );
            throw Exception('Файл слишком маленький: $fileSize байт');
          }

          // Все проверки пройдены — атомарно переименовываем temp → final
          await tempAudioFile.rename(newAudioPath);
          debugPrint(
            '[CacheService] Трек $trackId успешно скачан в новую структуру (размер: $fileSize байт)',
          );

          // Создаем базовые метаданные с сохранением ожидаемого размера
          final metadataPath = join(trackDir, 'metadata.json');
          final basicCachedTrack = CachedTrack(
            id: trackId,
            title: 'Unknown',
            artist: 'Unknown',
            url: url,
            duration: 0,
            audioPath: newAudioPath,
            cachedAt: DateTime.now(),
            expectedAudioSize:
                fileSize, // Сохраняем фактический размер как ожидаемый
          );

          await basicCachedTrack.saveMetadata(metadataPath);

          // Убираем трек из списка скачиваемых
          _downloadingTracks.remove(trackId);
          _downloadStatusController.add(Map.from(_downloadingTracks));
          return newAudioPath;
        } else {
          throw Exception('Файл не был создан');
        }
      } catch (e) {
        debugPrint(
          '[CacheService] Ошибка попытки $attempt скачивания трека $trackId: $e',
        );

        // Удаляем временный файл (если остался после неудачной попытки)
        final tmpPath = join(trackDir, 'audio.mp3.tmp');
        final tmpFile = File(tmpPath);
        if (await tmpFile.exists()) {
          await tmpFile.delete();
        }

        if (attempt == maxRetries) {
          debugPrint(
            '[CacheService] Не удалось скачать трек $trackId после $maxRetries попыток',
          );
          // Убираем трек из списка скачиваемых
          _downloadingTracks.remove(trackId);
          _downloadStatusController.add(Map.from(_downloadingTracks));
          return null;
        }

        // Экспоненциальная задержка между попытками
        final delaySeconds = attempt * 3; // 3, 6, 9, 12 секунд
        debugPrint(
          '[CacheService] Ждем $delaySeconds секунд перед следующей попыткой...',
        );
        await Future.delayed(Duration(seconds: delaySeconds));
      }
    }

    // Убираем трек из списка скачиваемых
    _downloadingTracks.remove(trackId);
    _downloadStatusController.add(Map.from(_downloadingTracks));
    return null;
  }

  /// Скачивает трек с обложкой в единую папку
  Future<CachedTrack?> downloadAndCacheTrackWithCover({
    required int trackId,
    required String title,
    required String artist,
    required String audioUrl,
    String? coverUrl,
    required int duration,
  }) async {
    if (_downloadingTracks[trackId] == true) {
      debugPrint('[CacheService] Track $trackId already downloading, skipping duplicate');
      return null;
    }
    try {
      final dir = await getAppCacheDirectory();
      final trackDir = join(dir.path, 'track_cache', '$trackId');
      final trackDirFile = Directory(trackDir);

      // Создаём папку для трека
      await trackDirFile.create(recursive: true);

      final audioPath = join(trackDir, 'audio.mp3');
      final tempAudioPath = join(trackDir, 'audio.mp3.tmp');
      final coverPath = coverUrl != null ? join(trackDir, 'cover.jpg') : null;
      final metadataPath = join(trackDir, 'metadata.json');

      // Скачиваем аудио с валидацией
      final audioFile = File(audioPath);
      int? expectedSize;
      var audioWasNewlyDownloaded = false;

      if (!await audioFile.exists()) {
        // Гейт лимита кэша — только для НОВЫХ закачек, не для уже
        // скачанных файлов (та ветка ниже просто читает существующий
        // размер, места на диске не прибавляет).
        await ensureCacheSizeInitialized();
        if (isOverCacheLimit) {
          // ВАЖНО: раньше это было тупиковым — лимит выставляется один раз
          // из AppProvider._loadCacheLimitGb() при каждом старте приложения,
          // но LRU-эвикция (evictLruUntilUnderLimit) запускалась ТОЛЬКО из
          // интерактивного тапа по 1/3/6 ГБ в настройках. Как только кэш
          // естественным образом достигал лимита в фоне (без участия
          // пользователя), ВСЕ новые закачки блокировались навсегда — даже
          // для плейлиста, который вот-вот станет активным по расписанию.
          // Utром плейлист активировался, но у него не было ни одного
          // скачанного трека и взяться им было неоткуда — плеер не мог
          // ни автостартовать (canAutoStart ждёт хоть один играбельный
          // трек), ни завестись по ручному Play. Теперь при упоре в лимит
          // сначала пробуем вытеснить по LRU (не трогая трек, который
          // играет прямо сейчас) и только если места всё равно не
          // хватило — пропускаем закачку, как раньше.
          debugPrint(
            '[CacheService] Cache limit reached '
            '(${(_cachedTotalBytes / 1024 / 1024).toStringAsFixed(0)} MB / '
            '${(cacheLimitBytes! / 1024 / 1024).toStringAsFixed(0)} MB) — '
            'attempting LRU eviction to make room for track $trackId',
          );
          await evictLruUntilUnderLimit(
            cacheLimitBytes!,
            protectedTrackId: currentlyPlayingTrackIdProvider?.call(),
          );
          if (isOverCacheLimit) {
            debugPrint(
              '[CacheService] Still over cache limit after LRU eviction — '
              'skipping download of track $trackId',
            );
            return null;
          }
        }
        _downloadingTracks[trackId] = true;
        _downloadStatusController.add(Map.from(_downloadingTracks));
        // Логируем попытку — WARN если уже была за эту сессию (orphan dir?
        // miss-guard? crossfade ретриггерится?). См. dumpDownloadAttemptsSummary.
        _logDownloadAttempt(trackId, 'downloadAndCacheTrackWithCover');
        try {
          debugPrint('[CacheService] Скачиваем аудио для трека $trackId');
          final dio = Dio();
          dio.options.connectTimeout = const Duration(seconds: 45);
          dio.options.receiveTimeout = const Duration(seconds: 120);
          dio.options.sendTimeout = const Duration(seconds: 45);

          final downloadStartMs = DateTime.now().millisecondsSinceEpoch;
          final tempFile = File(tempAudioPath);
          if (await tempFile.exists()) await tempFile.delete();

          _currentTrackDownloadReceived = 0;
          _currentTrackDownloadTotal = 0;

          await dio.download(
            audioUrl,
            tempAudioPath,
            cancelToken: _downloadCancelToken,
            onReceiveProgress: (received, total) {
              _currentTrackDownloadReceived = received;
              if (total != -1) {
                expectedSize = total;
                _currentTrackDownloadTotal = total;
              }
            },
          );

          _currentTrackDownloadReceived = 0;
          _currentTrackDownloadTotal = 0;

          // ВАЛИДАЦИЯ: Проверяем размер скачанного файла
          if (await tempFile.exists()) {
            final fileSize = await tempFile.length();

            // Измеряем скорость скачивания
            final elapsedMs = DateTime.now().millisecondsSinceEpoch - downloadStartMs;
            if (elapsedMs > 0 && fileSize > 0) {
              _lastDownloadSpeedBytesPerSecond = (fileSize * 1000 ~/ elapsedMs);
              debugPrint(
                '[CacheService] Скорость скачивания: ${(_lastDownloadSpeedBytesPerSecond / 1024).toStringAsFixed(1)} KB/s (трек $trackId, ${fileSize ~/ 1024} KB за ${elapsedMs}ms)',
              );
            }

            if (fileSize == 0) {
              throw Exception('Аудио файл пустой (размер 0 байт)');
            }

            if (expectedSize != null && fileSize != expectedSize) {
              debugPrint(
                '[CacheService] ВНИМАНИЕ: Размер аудио ($fileSize байт) не совпадает с ожидаемым ($expectedSize байт)',
              );
              throw Exception(
                'Аудио скачалось не полностью: получено $fileSize из $expectedSize байт',
              );
            }

            // ВАЖНО: раньше здесь был фиксированный порог 10 КБ — но он
            // работает только как подстраховка ПОСЛЕ проверки expectedSize
            // выше (628), а та проверка целиком пропускается, если сервер не
            // прислал Content-Length (expectedSize остаётся null — total==-1
            // в onReceiveProgress). В этом случае обрыв докачки на медленном
            // канале (соединение не упало с ошибкой, просто сервер отдал
            // меньше, чем нужно) проходил мимо ОБЕИХ проверок — файл в 10+ КБ
            // от 38-минутного микса (ожидаемо ~90 МБ) тихо принимался как
            // готовый и переименовывался из .tmp в финальный. Результат —
            // обрезанный на недокачанном MP3-фрейме файл, который на
            // воспроизведении даёт не чистую остановку, а шум/щелчок (баг:
            // "шум в длинных миксах", слабый интернет при запуске нового
            // расписания с несколькими параллельными докачками). Порог
            // теперь считается от заявленной длительности трека (~64 Кбит/с
            // — ниже этого реальный микс почти никогда не бывает), а не от
            // фиксированных 10 КБ.
            final minBytes = minExpectedAudioBytes(duration);
            if (fileSize < minBytes) {
              debugPrint(
                '[CacheService] ВНИМАНИЕ: Аудио файл слишком маленький для длительности ${duration}с '
                '($fileSize байт, ожидался минимум $minBytes байт)',
              );
              throw Exception(
                'Аудио файл слишком маленький для длительности ${duration}с: $fileSize байт',
              );
            }

            // Атомарно переименовываем temp → final
            await tempFile.rename(audioPath);
            expectedSize = fileSize;
            audioWasNewlyDownloaded = true;
            debugPrint(
              '[CacheService] Аудио скачано и проверено: $audioPath (размер: $fileSize байт)',
            );
          } else {
            throw Exception('Аудио файл не был создан');
          }
        } catch (e) {
          try {
            final tempFile = File(tempAudioPath);
            if (await tempFile.exists()) await tempFile.delete();
          } catch (_) {}
          _downloadingTracks.remove(trackId);
          _downloadStatusController.add(Map.from(_downloadingTracks));
          rethrow;
        }
        _downloadingTracks.remove(trackId);
        _downloadStatusController.add(Map.from(_downloadingTracks));
      } else {
        // Файл уже существует - получаем его размер для метаданных
        expectedSize = await audioFile.length();
      }

      // Скачиваем обложку, если есть URL
      String? finalCoverPath;
      var coverWasNewlyDownloaded = false;
      if (coverUrl != null && coverPath != null) {
        final coverFile = File(coverPath);
        if (await coverFile.exists() && await coverFile.length() > 0) {
          finalCoverPath = coverPath;
        } else {
          // ВАЖНО: Раньше обложка качалась сразу в финальный путь без
          // валидации — при обрыве соединения на диске оставался битый/пустой
          // файл, а coverFile.exists() считал его валидным навсегда. Трек
          // корректно проигрывался, но обложка не открывалась в UI (баг 66 —
          // "обложки не прогружаются, хотя есть"). Как и с аудио выше, качаем
          // во временный файл и переименовываем только после проверки размера.
          //
          // Ошибка скачивания обложки не должна ронять кеширование трека
          // целиком: обложка необязательна для воспроизведения, UI и так
          // умеет откатываться на coverUrl (сетевая загрузка) или заглушку.
          final tempCoverPath = '$coverPath.tmp';
          final tempCoverFile = File(tempCoverPath);
          try {
            if (await tempCoverFile.exists()) await tempCoverFile.delete();
            if (await coverFile.exists()) await coverFile.delete();

            debugPrint('[CacheService] Скачиваем обложку для трека $trackId');
            final dio = Dio();
            int? coverExpectedSize;
            await dio.download(
              coverUrl,
              tempCoverPath,
              cancelToken: _downloadCancelToken,
              onReceiveProgress: (received, total) {
                if (total != -1) coverExpectedSize = total;
              },
            );

            final size = await tempCoverFile.length();
            final sizeOk = size > 0 &&
                (coverExpectedSize == null || size == coverExpectedSize);
            if (!sizeOk) {
              throw Exception(
                'Обложка скачалась не полностью: $size из ${coverExpectedSize ?? "?"} байт',
              );
            }

            await tempCoverFile.rename(coverPath);
            finalCoverPath = coverPath;
            coverWasNewlyDownloaded = true;
            debugPrint('[CacheService] Обложка скачана и проверена: $coverPath ($size байт)');
          } catch (e) {
            debugPrint(
              '[CacheService] Не удалось скачать обложку для трека $trackId: $e',
            );
            try {
              if (await tempCoverFile.exists()) await tempCoverFile.delete();
            } catch (_) {}
          }
        }
      }

      // Создаём объект кешированного трека с ожидаемым размером
      final cachedTrack = CachedTrack(
        id: trackId,
        title: title,
        artist: artist,
        url: audioUrl,
        coverUrl: coverUrl,
        duration: duration,
        audioPath: audioPath,
        coverPath: finalCoverPath,
        cachedAt: DateTime.now(),
        expectedAudioSize: expectedSize, // Сохраняем ожидаемый размер файла
      );

      // Сохраняем метаданные
      await cachedTrack.saveMetadata(metadataPath);

      // Инкрементально учитываем новые байты — только то, что реально
      // легло на диск в этом вызове (не пере-регистрацию уже скачанного).
      if (audioWasNewlyDownloaded || coverWasNewlyDownloaded) {
        var addedBytes = 0;
        if (audioWasNewlyDownloaded) addedBytes += expectedSize ?? 0;
        if (coverWasNewlyDownloaded && finalCoverPath != null) {
          try {
            addedBytes += await File(finalCoverPath).length();
          } catch (_) {}
        }
        _cachedTotalBytes += addedBytes;
      }

      debugPrint('[CacheService] Трек $trackId полностью кеширован');
      return cachedTrack;
    } catch (e) {
      debugPrint('[CacheService] Ошибка кеширования трека $trackId: $e');
      return null;
    }
  }

  /// Загружает кешированный трек по ID
  Future<CachedTrack?> loadCachedTrack(int trackId) async {
    try {
      final dir = await getAppCacheDirectory();
      final trackDir = join(dir.path, 'track_cache', '$trackId');
      final metadataPath = join(trackDir, 'metadata.json');

      // debugPrint(
      //   '[CacheService] Looking for cached track $trackId in: $trackDir',
      // );
      // debugPrint('[CacheService] Metadata path: $metadataPath');

      final trackDirFile = Directory(trackDir);
      if (!await trackDirFile.exists()) {
        // debugPrint('[CacheService] Track directory does not exist: $trackDir');
        return null;
      }

      final metadataFile = File(metadataPath);
      if (!await metadataFile.exists()) {
        debugPrint(
          '[CacheService] Metadata file does not exist: $metadataPath',
        );
        return null;
      }

      final cachedTrack = await CachedTrack.loadMetadata(metadataPath);
      debugPrint('[CacheService] Loaded cached track: ${cachedTrack?.title}');
      debugPrint(
        '[CacheService] Cached track cover path: ${cachedTrack?.coverPath}',
      );

      return cachedTrack;
    } catch (e) {
      debugPrint(
        '[CacheService] Ошибка загрузки кешированного трека $trackId: $e',
      );
      return null;
    }
  }

  /// Получает все кешированные треки
  Future<List<CachedTrack>> getAllCachedTracks() async {
    try {
      final dir = await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));

      if (!await trackCacheDir.exists()) {
        return [];
      }

      final List<CachedTrack> cachedTracks = [];
      final subdirs = await trackCacheDir.list().toList();

      for (final subdir in subdirs) {
        if (subdir is Directory) {
          final metadataPath = join(subdir.path, 'metadata.json');
          final cachedTrack = await CachedTrack.loadMetadata(metadataPath);
          if (cachedTrack != null) {
            cachedTracks.add(cachedTrack);
          }
        }
      }

      return cachedTracks;
    } catch (e) {
      debugPrint(
        '[CacheService] Ошибка получения всех кешированных треков: $e',
      );
      return [];
    }
  }

  // Получение локального пути для трека
  Future<String?> getTrackLocalPath(int trackId) async {
    try {
      final directory = await getAppCacheDirectory();

      // debugPrint('[CacheService] Looking for track $trackId in cache...');

      // Сначала проверяем новую структуру кеша
      final newCachePath = join(
        directory.path,
        'track_cache',
        '$trackId',
        'audio.mp3',
      );
      final newCacheFile = File(newCachePath);
      if (await newCacheFile.exists()) {
        debugPrint(
          '[CacheService] Found track in new cache structure: $newCachePath',
        );
        return newCachePath;
      }

      // Fallback к старой структуре для совместимости
      final possibleDirs = [
        join(directory.path, 'tracks'),
        join(directory.path, 'audio_cache'),
        join(directory.path, 'app_flutter', 'audio_cache'),
      ];

      for (final dirPath in possibleDirs) {
        final tracksDir = Directory(dirPath);
        if (await tracksDir.exists()) {
          debugPrint('[CacheService] Checking directory: $dirPath');
          final files = await tracksDir.list().toList();
          debugPrint('[CacheService] Found ${files.length} files in $dirPath');

          for (final file in files) {
            if (file is File && file.path.contains('$trackId')) {
              debugPrint('[CacheService] Found local file: ${file.path}');
              return file.path;
            }
          }

          // Дополнительный поиск по расширению .mp3
          for (final file in files) {
            if (file is File && file.path.endsWith('.mp3')) {
              debugPrint('[CacheService] Found MP3 file: ${file.path}');
              // Можно добавить дополнительную логику проверки
            }
          }
        } else {
          // debugPrint('[CacheService] Directory does not exist: $dirPath');
        }
      }

      // debugPrint('[CacheService] No local file found for track $trackId');
      return null;
    } catch (e) {
      debugPrint('[CacheService] Error getting track local path: $e');
      return null;
    }
  }

  // Проверка существования локального файла
  Future<bool> isTrackCached(int trackId) async {
    try {
      // Сначала пытаемся загрузить метаданные (новая структура кеша)
      final cachedTrack = await loadCachedTrack(trackId);
      if (cachedTrack != null) {
        // Используем умную валидацию с проверкой ожидаемого размера
        final isValid = await cachedTrack.isAudioValid();

        if (isValid) {
          debugPrint(
            '[CacheService] Track $trackId is valid in cache (expected: ${cachedTrack.expectedAudioSize ?? 'unknown'} bytes)',
          );
          return true;
        } else {
          debugPrint(
            '[CacheService] Track $trackId is corrupted (expected: ${cachedTrack.expectedAudioSize} bytes), removing',
          );
          try {
            final file = File(cachedTrack.audioPath);
            if (await file.exists()) {
              await file.delete();
            }
          } catch (e) {
            debugPrint('[CacheService] Error deleting corrupted file: $e');
          }
          return false;
        }
      }

      // Fallback к старому методу (для файлов без метаданных)
      final localPath = await getTrackLocalPath(trackId);
      if (localPath != null) {
        final file = File(localPath);
        final exists = await file.exists();
        if (exists) {
          // Для старых файлов без метаданных используем минимальный порог
          final size = await file.length();
          if (size >= 1024) {
            // Минимум 1 KB
            debugPrint(
              '[CacheService] Track $trackId found in old cache structure (size: $size bytes, no metadata)',
            );
            return true;
          } else {
            debugPrint(
              '[CacheService] Track $trackId file is too small ($size bytes), removing corrupted file',
            );
            try {
              await file.delete();
            } catch (e) {
              debugPrint('[CacheService] Error deleting corrupted file: $e');
            }
          }
        }
      }
      return false;
    } catch (e) {
      debugPrint('[CacheService] Error checking if track is cached: $e');
      return false;
    }
  }

  /// true, если у [track] есть URL обложки, но локальной обложки ещё нет.
  ///
  /// ВАЖНО: isTrackCached() выше проверяет ТОЛЬКО аудио — это осознанно
  /// (обложка не должна блокировать готовность трека к воспроизведению).
  /// Но из-за этого циклы докачки (_preloadPlaylistFirstTracksForAll,
  /// _preloadNextTrackForPlaylist, балансировка) видят isTrackCached()==true
  /// сразу как только аудио готово и больше НИКОГДА не трогают этот трек —
  /// а скачивание обложки внутри downloadAndCacheTrackWithCover() делается
  /// один раз без ретраев: один сетевой сбой навсегда оставляет трек без
  /// обложки, хотя аудио полностью скачано (баг 66 — "все скачано, обложки
  /// часто не показывает"). Используется в циклах докачки, чтобы не
  /// пропускать такие треки — downloadSingleTrack()/downloadAndCacheTrackWithCover()
  /// сами корректно пропустят уже готовое аудио и попробуют докачать только
  /// недостающую обложку.
  Future<bool> needsCoverDownload(Track track) async {
    if (track.coverUrl == null || track.coverUrl!.isEmpty) return false;
    final cachedTrack = await loadCachedTrack(track.id);
    if (cachedTrack == null) return false; // аудио ещё не скачано — обычный путь докачки сам всё сделает
    return !(await cachedTrack.hasCover());
  }

  // Проверка, скачивается ли трек в данный момент
  bool isTrackDownloading(int trackId) {
    return _downloadingTracks[trackId] ?? false;
  }

  // Получение всех скачиваемых треков
  Map<int, bool> getDownloadingTracks() {
    return Map.from(_downloadingTracks);
  }

  // Добавление трека в очередь фоновой докачки (только для прогрессивной загрузки)
  void addToBackgroundDownloadQueue(
    int trackId,
    String url, {
    String? title,
    String? artist,
    String? coverUrl,
    int? duration,
  }) {
    // Проверяем, не скачивается ли уже этот трек
    if (_downloadingTracks[trackId] == true) {
      debugPrint('[CacheService] Трек $trackId уже скачивается, пропускаем');
      return;
    }

    // Проверяем, не скачан ли уже этот трек
    isTrackCached(trackId).then((isCached) {
      if (isCached) {
        debugPrint('[CacheService] Трек $trackId уже в кеше, пропускаем');
        return;
      }

      // Повторная проверка: трек мог начать скачиваться пока ждали isTrackCached
      if (_downloadingTracks[trackId] == true) {
        debugPrint('[CacheService] Трек $trackId уже скачивается (повторная проверка), пропускаем');
        return;
      }

      // Проверяем, не стоит ли уже в очереди
      if (_backgroundDownloadQueue.any((t) => t.trackId == trackId)) {
        debugPrint('[CacheService] Трек $trackId уже в очереди, пропускаем');
        return;
      }

      // Добавляем в очередь с метаданными
      _backgroundDownloadQueue.add(
        _DownloadTask(
          trackId,
          url,
          title: title,
          artist: artist,
          coverUrl: coverUrl,
          duration: duration,
        ),
      );
      debugPrint(
        '[CacheService] Добавлен трек $trackId ${title != null ? '($title)' : ''} в очередь прогрессивной загрузки',
      );

      // Запускаем прогрессивную загрузку (не фоновую)
      _startProgressiveDownload();
    });
  }

  // Запуск прогрессивной загрузки (только по одной песне)
  void _startProgressiveDownload() {
    if (_isBackgroundDownloading) return;

    _isBackgroundDownloading = true;
    debugPrint('[CacheService] Запуск прогрессивной загрузки...');

    _processProgressiveDownloadQueue();
  }

  // Обработка очереди прогрессивной загрузки (только одна песня за раз)
  Future<void> _processProgressiveDownloadQueue() async {
    // Загружаем только одну песню за раз
    if (_backgroundDownloadQueue.isNotEmpty) {
      final task = _backgroundDownloadQueue.removeAt(0);

      try {
        debugPrint(
          '[CacheService] Прогрессивная загрузка трека ${task.trackId} ${task.title != null ? '(${task.title})' : ''}...',
        );

        // Создаем объект Track для использования с downloadSingleTrack
        final track = Track(
          id: task.trackId,
          title: task.title ?? 'Unknown',
          artist: task.artist ?? 'Unknown',
          url: task.url,
          coverUrl: task.coverUrl,
          duration: task.duration ?? 0,
        );

        // Используем новый метод downloadSingleTrack
        final cachedTrack = await downloadSingleTrack(track);

        if (cachedTrack != null) {
          debugPrint(
            '[CacheService] Трек "${track.title}" (ID: ${track.id}) успешно скачан прогрессивно',
          );
        } else {
          debugPrint(
            '[CacheService] Не удалось скачать трек ${track.id} прогрессивно',
          );
        }
      } catch (e) {
        debugPrint(
          '[CacheService] Ошибка прогрессивной загрузки трека ${task.trackId}: $e',
        );
      }
    }

    _isBackgroundDownloading = false;
    debugPrint('[CacheService] Прогрессивная загрузка завершена');
  }

  // Загрузка одного трека по требованию (для прогрессивной загрузки)
  Future<CachedTrack?> downloadSingleTrack(Track track) async {
    debugPrint(
      '[CacheService] Загружаем трек ${track.title} (ID: ${track.id}) по требованию...',
    );

    try {
      final cachedTrack = await downloadAndCacheTrackWithCover(
        trackId: track.id,
        title: track.title,
        artist: track.artist,
        audioUrl: track.url,
        coverUrl: track.coverUrl,
        duration: track.duration,
      );

      if (cachedTrack != null) {
        debugPrint(
          '[CacheService] Трек "${track.title}" (ID: ${track.id}) успешно загружен по требованию',
        );
      } else {
        debugPrint(
          '[CacheService] Не удалось загрузить трек ${track.id} по требованию',
        );
      }

      return cachedTrack;
    } catch (e) {
      debugPrint(
        '[CacheService] Ошибка загрузки трека ${track.id} по требованию: $e',
      );
      return null;
    }
  }

  // Остановка фоновой загрузки
  void stopBackgroundDownload() {
    debugPrint('[CacheService] Stopping background download...');

    // Очищаем очередь загрузки
    _backgroundDownloadQueue.clear();

    // Останавливаем фоновую загрузку
    _isBackgroundDownloading = false;

    // Очищаем статус загрузки треков
    _downloadingTracks.clear();

    debugPrint('[CacheService] Background download stopped');
  }

  // ─── Cache maintenance ────────────────────────────────────────────────

  static const int defaultCacheLimitBytes = 20 * 1024 * 1024 * 1024; // 20 GB

  /// Быстрый обход track_cache — один listdir + один stat() на папку.
  ///
  /// На холодном FORESEE eMMC / медленном eMMC isTrackCached() на 36 треках
  /// даёт 72+ последовательных file I/O (~50–200 мс каждый), итого до 14 с.
  /// Этот метод делает listdir + N×File.exists() и возвращает Set<int> за <300 мс.
  ///
  /// ВАЖНО: проверяем что audio.mp3 реально существует, а не только директория.
  /// Без этой проверки orphan-папки (прерванная загрузка → папка есть, audio.mp3 нет)
  /// дают false-positive "cached" — мега-плейлист включает «несуществующий» трек,
  /// _resolveTrackAudioSource возвращает null, и crossfade-preload запускает
  /// повторное скачивание на каждом плейбеке. На TV-box'ах с нестабильным
  /// интернетом это даёт шторм запросов к серверу.
  ///
  /// [cacheDir] — переопределяет базовую директорию (используется в тестах).
  Future<Set<int>> getCachedTrackIds({Directory? cacheDir}) async {
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (!await trackCacheDir.exists()) return {};
      final ids = <int>{};
      await for (final entry in trackCacheDir.list(recursive: false)) {
        if (entry is! Directory) continue;
        final name = entry.path.split(Platform.pathSeparator).last;
        final id = int.tryParse(name);
        if (id == null) continue;
        final audioFile = File(join(entry.path, 'audio.mp3'));
        if (!await audioFile.exists()) continue;
        ids.add(id);
      }
      return ids;
    } catch (_) {
      return {};
    }
  }

  /// Возвращает Map trackId → путь к audio.mp3 для полностью скачанных треков.
  ///
  /// В отличие от getCachedTrackIds(), проверяет что audio.mp3 реально существует
  /// (не только директория). Это исключает треки в процессе скачивания (у них
  /// есть директория track_cache/<id>/ но только .tmp файл, без audio.mp3).
  ///
  /// Используется в _buildMegaPlaylist() чтобы:
  /// 1. Включать только треки с готовым аудиофайлом (не in-progress загрузки)
  /// 2. Устанавливать localPath на каждом треке, чтобы AudioService сразу
  ///    находил файл без дополнительного getTrackLocalPath() вызова.
  ///
  /// [cacheDir] — переопределяет базовую директорию (используется в тестах).
  Future<Map<int, String>> getCachedTrackIdToPath({Directory? cacheDir}) async {
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (!await trackCacheDir.exists()) return {};
      final result = <int, String>{};
      await for (final entry in trackCacheDir.list(recursive: false)) {
        if (entry is! Directory) continue;
        final name = entry.path.split(Platform.pathSeparator).last;
        final id = int.tryParse(name);
        if (id != null) {
          final audioPath = join(entry.path, 'audio.mp3');
          if (await File(audioPath).exists()) {
            result[id] = audioPath;
          }
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  /// Удаляет orphan-папки в track_cache — папки без audio.mp3.
  ///
  /// Сценарий: запись audio.mp3.tmp прервалась (выключение питания, краш,
  /// потеря сети) → папка track_cache/{id}/ осталась, но финального
  /// audio.mp3 нет. Эти папки:
  /// 1. Занимают место (.tmp может быть большим)
  /// 2. Учитываются в getCacheSizeBytes() → искажают триггер эвикции
  /// 3. Могут стать false-positive если кто-то вернётся к старому
  ///    getCachedTrackIds() без File.exists() проверки.
  ///
  /// Защита от удаления активной загрузки: пропускаем папки чей trackId
  /// сейчас идёт через downloadAndCacheTrackWithCover() (_downloadingTracks).
  /// Вызывать при старте, до начала новых загрузок.
  ///
  /// Возвращает количество удалённых папок (для логирования и тестов).
  /// [cacheDir] — переопределяет базовую директорию (используется в тестах).
  Future<int> cleanupOrphanTrackDirectories({Directory? cacheDir}) async {
    var removed = 0;
    var scanned = 0;
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (!await trackCacheDir.exists()) {
        foundation.debugPrint(
          '[CacheService] cleanupOrphanTrackDirectories: track_cache dir does not exist',
        );
        return 0;
      }
      await for (final entry in trackCacheDir.list(recursive: false)) {
        if (entry is! Directory) continue;
        scanned++;
        final name = entry.path.split(Platform.pathSeparator).last;
        final id = int.tryParse(name);
        if (id == null) continue;
        if (_downloadingTracks[id] == true) continue; // в процессе скачивания
        final audioFile = File(join(entry.path, 'audio.mp3'));
        if (await audioFile.exists()) continue; // валидная папка
        try {
          await entry.delete(recursive: true);
          removed++;
        } catch (_) {}
      }
      foundation.debugPrint(
        '[CacheService] cleanupOrphanTrackDirectories: scanned $scanned dirs, removed $removed orphan dirs',
      );
    } catch (e) {
      foundation.debugPrint('[CacheService] cleanupOrphanTrackDirectories error: $e');
    }
    return removed;
  }

  /// Считает суммарный размер всех кешированных файлов (track_cache + audio_cache).
  /// [cacheDir] — переопределяет базовую директорию (используется в тестах).
  Future<int> getCacheSizeBytes({Directory? cacheDir}) async {
    int total = 0;
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      for (final sub in ['track_cache', 'audio_cache']) {
        final subDir = Directory(join(dir.path, sub));
        if (!await subDir.exists()) continue;
        await for (final entity in subDir.list(recursive: true)) {
          if (entity is File) {
            try { total += await entity.length(); } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return total;
  }

  /// Удаляет треки неактивных плейлистов если кеш превысил [maxBytes].
  ///
  /// Трек удаляется только если выполнены ОБА условия:
  /// 1. Его ID отсутствует в [activeTrackIds] — значит он не принадлежит
  ///    ни одному текущему плейлисту (плейлист был удалён/заменён на сервере).
  /// 2. Файл старше [olderThanDays] дней — даём буфер на случай недавнего обновления.
  ///
  /// Вызывается только после завершения фоновой загрузки треков.
  /// [cacheDir] — переопределяет базовую директорию (используется в тестах).
  Future<void> evictInactiveTracksIfOverLimit(
    Set<int> activeTrackIds, {
    int maxBytes = defaultCacheLimitBytes,
    int olderThanDays = 30,
    Directory? cacheDir,
  }) async {
    try {
      final total = await getCacheSizeBytes(cacheDir: cacheDir);
      if (total <= maxBytes) return;

      final limitMb = (maxBytes / 1024 / 1024).toStringAsFixed(0);
      final totalMb = (total / 1024 / 1024).toStringAsFixed(0);
      foundation.debugPrint(
        '[CacheService] Cache ${totalMb} MB > limit ${limitMb} MB — '
        'evicting inactive playlist tracks (older than $olderThanDays days)...',
      );

      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (!await trackCacheDir.exists()) return;

      final cutoff = DateTime.now().subtract(Duration(days: olderThanDays));
      int evicted = 0;
      int evictedBytes = 0;
      int currentSize = total;

      final entries = await trackCacheDir.list().toList();
      for (final entity in entries) {
        if (currentSize <= maxBytes) break; // Limit satisfied — stop evicting
        if (entity is! Directory) continue;
        final trackId = int.tryParse(
          entity.path.split(Platform.pathSeparator).last,
        );
        if (trackId == null) continue;
        if (activeTrackIds.contains(trackId)) continue; // В активном плейлисте — пропускаем

        final audioFile = File(join(entity.path, 'audio.mp3'));
        if (!await audioFile.exists()) {
          try { await entity.delete(recursive: true); } catch (_) {}
          continue;
        }

        final stat = await audioFile.stat();
        if (stat.modified.isAfter(cutoff)) continue; // Свежий файл — пропускаем

        try {
          final size = await audioFile.length();
          await entity.delete(recursive: true);
          evicted++;
          evictedBytes += size;
          currentSize -= size;
        } catch (_) {}
      }

      final afterMb = ((total - evictedBytes) / 1024 / 1024).toStringAsFixed(0);
      foundation.debugPrint(
        '[CacheService] Evicted $evicted inactive tracks '
        '(${(evictedBytes / 1024 / 1024).toStringAsFixed(0)} MB). '
        'Cache now ~${afterMb} MB',
      );
      // getCacheSizeBytes() выше уже сделал полный обход диска — используем
      // точный результат, чтобы заодно скорректировать любой возможный
      // дрейф инкрементального счётчика за долгую сессию.
      _cachedTotalBytes = total - evictedBytes;
      _cacheSizeInitialized = true;
    } catch (e) {
      foundation.debugPrint('[CacheService] evictInactiveTracksIfOverLimit error: $e');
    }
  }

  /// Вытесняет треки по LRU (давнее всего не игранные — первыми), пока
  /// суммарный размер кэша не впишется в [limitBytes]. Используется для
  /// пользовательского лимита кэша (1/3/6 ГБ) — в отличие от
  /// evictInactiveTracksIfOverLimit(), не смотрит на "активен ли плейлист"
  /// и не ждёт 30 дней: жёсткий лимит должен соблюдаться сразу.
  ///
  /// [protectedTrackId] — обычно текущий играющий трек, никогда не удаляется
  /// (иначе рискуем оборвать воспроизведение прямо во время эвикции).
  /// Треки без lastPlayedAt (скачаны, но ни разу не сыграны) сортируются по
  /// cachedAt — считаются "давними", если давно скачаны, но это fallback,
  /// не основной путь: обычно к моменту эвикции трек уже успел сыграть хотя
  /// бы раз, если он вообще был кем-то востребован.
  Future<void> evictLruUntilUnderLimit(
    int limitBytes, {
    int? protectedTrackId,
    Directory? cacheDir,
  }) async {
    try {
      final dir = cacheDir ?? await getAppCacheDirectory();
      final trackCacheDir = Directory(join(dir.path, 'track_cache'));
      if (!await trackCacheDir.exists()) return;

      final total = await getCacheSizeBytes(cacheDir: cacheDir);
      if (total <= limitBytes) {
        _cachedTotalBytes = total;
        _cacheSizeInitialized = true;
        return;
      }

      foundation.debugPrint(
        '[CacheService] LRU eviction: cache ${(total / 1024 / 1024).toStringAsFixed(0)} MB '
        '> limit ${(limitBytes / 1024 / 1024).toStringAsFixed(0)} MB',
      );

      // Собираем (trackId, dir, audioSize, lruTimestamp) для всех валидных
      // (не in-progress, не orphan) треков.
      final candidates = <_LruCandidate>[];
      final entries = await trackCacheDir.list().toList();
      for (final entity in entries) {
        if (entity is! Directory) continue;
        final trackId = int.tryParse(
          entity.path.split(Platform.pathSeparator).last,
        );
        if (trackId == null) continue;
        if (trackId == protectedTrackId) continue;
        if (_downloadingTracks[trackId] == true) continue;

        final audioFile = File(join(entity.path, 'audio.mp3'));
        if (!await audioFile.exists()) continue; // orphan — не наш случай тут

        int size;
        try {
          size = await audioFile.length();
          final coverFile = File(join(entity.path, 'cover.jpg'));
          if (await coverFile.exists()) size += await coverFile.length();
        } catch (_) {
          continue;
        }

        final metadataPath = join(entity.path, 'metadata.json');
        final metadata = await CachedTrack.loadMetadata(metadataPath);
        final lruTime = metadata?.lastPlayedAt ??
            metadata?.cachedAt ??
            (await audioFile.stat()).modified;

        candidates.add(_LruCandidate(trackId, entity, size, lruTime));
      }

      // Давнее всего не тронутые — первыми на вылет.
      candidates.sort((a, b) => a.lruTime.compareTo(b.lruTime));

      int evicted = 0;
      int evictedBytes = 0;
      int currentSize = total;
      for (final c in candidates) {
        if (currentSize <= limitBytes) break;
        try {
          await c.dir.delete(recursive: true);
          evicted++;
          evictedBytes += c.size;
          currentSize -= c.size;
        } catch (_) {}
      }

      foundation.debugPrint(
        '[CacheService] LRU evicted $evicted tracks '
        '(${(evictedBytes / 1024 / 1024).toStringAsFixed(0)} MB). '
        'Cache now ~${(currentSize / 1024 / 1024).toStringAsFixed(0)} MB',
      );
      _cachedTotalBytes = currentSize;
      _cacheSizeInitialized = true;
    } catch (e) {
      foundation.debugPrint('[CacheService] evictLruUntilUnderLimit error: $e');
    }
  }

  // Очистка ресурсов
  void dispose() {
    _downloadStatusController.close();
  }
}

class _LruCandidate {
  _LruCandidate(this.trackId, this.dir, this.size, this.lruTime);

  final int trackId;
  final Directory dir;
  final int size;
  final DateTime lruTime;
}

// Класс для задач загрузки
class _DownloadTask {
  final int trackId;
  final String url;
  final String? title;
  final String? artist;
  final String? coverUrl;
  final int? duration;

  _DownloadTask(
    this.trackId,
    this.url, {
    this.title,
    this.artist,
    this.coverUrl,
    this.duration,
  });
}

class _CacheDirEntry {
  final String path;
  final int size;
  final DateTime lastMod;
  _CacheDirEntry(this.path, this.size, this.lastMod);
}
