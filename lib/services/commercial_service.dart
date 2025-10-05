import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import '../models/commercial.dart';
import 'api_service.dart';

// Удалено: класс CommercialEvent - больше не используется

class CommercialService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  List<Commercial> _commercials = [];
  Timer? _checkTimer;

  // Удалено: событийная система рекламы (заменена на простой периодический таймер)

  // Очередь рекламных слотов для обработки пересекающихся времен
  List<Commercial> _commercialQueue = [];
  bool _isPlayingCommercials = false;

  // Callback для уведомления о необходимости проиграть рекламу
  Future<void> Function(List<CommercialTrack>, String commercialName)?
  onCommercialShouldPlay;

  List<Commercial> get commercials => _commercials;

  /// Запуск таймера проверки рекламы (вызывается после готовности плеера)
  void startTimer() {
    debugPrint('[CommercialService] Starting periodic check timer...');
    _startPeriodicCheckTimer();
  }

  /// Инициализация сервиса
  Future<void> initialize(String code) async {
    debugPrint('[CommercialService] Initializing...');

    // Загружаем из кеша
    await _loadFromCache();

    // Загружаем с сервера
    await loadCommercials(code);

    // НЕ запускаем таймер сразу - он будет запущен после готовности плеера
    debugPrint(
      '[CommercialService] Initialized with ${_commercials.length} commercials (timer will start when player is ready)',
    );
  }

  /// Загрузка рекламы с сервера
  Future<void> loadCommercials(String code) async {
    try {
      debugPrint('[CommercialService] Loading commercials from API...');

      final commercials = await _apiService.getCommercials(code);
      _commercials = commercials;

      debugPrint(
        '[CommercialService] Loaded ${_commercials.length} commercials',
      );

      // Сохраняем в кеш
      await _saveToCache();

      // НЕ запускаем таймер здесь - он будет запущен через startTimer() если нужно
      debugPrint(
        '[CommercialService] Commercials loaded, timer will be started manually if needed',
      );

      // Скачиваем все рекламные треки в фоне
      _downloadAllCommercials();

      notifyListeners();
    } catch (e) {
      debugPrint('[CommercialService] Error loading commercials: $e');
    }
  }

  /// Загрузка из кеша
  Future<void> _loadFromCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedData = prefs.getString('cached_commercials');

      if (cachedData != null) {
        final List<dynamic> jsonList = jsonDecode(cachedData);
        _commercials = jsonList
            .map((json) => Commercial.fromJson(json))
            .toList();

        debugPrint(
          '[CommercialService] Loaded ${_commercials.length} commercials from cache',
        );

        // Обновляем локальные пути для треков
        await _updateLocalPaths();

        // НЕ запускаем таймер здесь - он будет запущен через startTimer() если нужно
        debugPrint(
          '[CommercialService] Commercials loaded from cache, timer will be started manually if needed',
        );

        notifyListeners();
      }
    } catch (e) {
      debugPrint('[CommercialService] Error loading from cache: $e');
    }
  }

  /// Сохранение в кеш
  Future<void> _saveToCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonList = _commercials.map((c) => c.toJson()).toList();
      await prefs.setString('cached_commercials', jsonEncode(jsonList));

      debugPrint(
        '[CommercialService] Saved ${_commercials.length} commercials to cache',
      );
    } catch (e) {
      debugPrint('[CommercialService] Error saving to cache: $e');
    }
  }

  /// Обновление локальных путей для треков
  Future<void> _updateLocalPaths() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      if (!await commercialDir.exists()) {
        return;
      }

      List<Commercial> updatedCommercials = [];

      for (Commercial commercial in _commercials) {
        List<CommercialTrack> updatedTracks = [];

        for (CommercialTrack track in commercial.tracks) {
          final localPath = join(commercialDir.path, '${track.id}.mp3');
          final file = File(localPath);

          if (await file.exists()) {
            updatedTracks.add(track.copyWith(localPath: localPath));
            debugPrint(
              '[CommercialService] Found local file for commercial track ${track.id}',
            );
          } else {
            updatedTracks.add(track);
          }
        }

        updatedCommercials.add(
          Commercial(
            name: commercial.name,
            startDate: commercial.startDate,
            endDate: commercial.endDate,
            startTime: commercial.startTime,
            times: commercial.times,
            days: commercial.days,
            period: commercial.period,
            live: commercial.live,
            tracks: updatedTracks,
          ),
        );
      }

      _commercials = updatedCommercials;
    } catch (e) {
      debugPrint('[CommercialService] Error updating local paths: $e');
    }
  }

  /// Скачивание всех рекламных треков в фоне
  Future<void> _downloadAllCommercials() async {
    debugPrint(
      '[CommercialService] Starting background download of all commercials...',
    );

    for (Commercial commercial in _commercials) {
      for (CommercialTrack track in commercial.tracks) {
        await _downloadCommercialTrack(track);
      }
    }

    debugPrint('[CommercialService] Finished downloading all commercials');

    // Обновляем локальные пути после скачивания
    await _updateLocalPaths();
    await _saveToCache();
    notifyListeners();
  }

  /// Скачивание одного рекламного трека
  Future<void> _downloadCommercialTrack(CommercialTrack track) async {
    try {
      // Проверяем, не скачан ли уже трек
      if (track.localPath != null) {
        final file = File(track.localPath!);
        if (await file.exists()) {
          debugPrint(
            '[CommercialService] Commercial track ${track.id} already downloaded',
          );
          return;
        }
      }

      final dir = await getApplicationDocumentsDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      if (!await commercialDir.exists()) {
        await commercialDir.create(recursive: true);
      }

      final localPath = join(commercialDir.path, '${track.id}.mp3');
      final file = File(localPath);

      debugPrint(
        '[CommercialService] Downloading commercial track ${track.id}...',
      );

      final dio = Dio();
      await dio.download(
        track.url,
        localPath,
        onReceiveProgress: (received, total) {
          if (total != -1) {
            final progress = (received / total * 100).toStringAsFixed(0);
            debugPrint(
              '[CommercialService] Commercial ${track.id}: $progress%',
            );
          }
        },
      );

      debugPrint(
        '[CommercialService] Commercial track ${track.id} downloaded successfully',
      );
    } catch (e) {
      debugPrint(
        '[CommercialService] Error downloading commercial track ${track.id}: $e',
      );
    }
  }

  // Удалено: _calculateCommercialEvents() - заменено на простой периодический таймер

  // Удалено: методы событийной системы (_getCommercialStartEvents, _isDateInRange, _parseDate)
  // Теперь используется только периодический таймер каждую минуту

  /// Запуск периодического таймера проверки рекламы
  void _startPeriodicCheckTimer() {
    _checkTimer?.cancel();

    // Если реклама пустая, не запускаем таймер
    if (_commercials.isEmpty) {
      debugPrint(
        '[CommercialService] No commercials available, periodic timer not started',
      );
      return;
    }

    debugPrint(
      '[CommercialService] Starting periodic commercial check timer (every 1 minute)',
    );

    _checkTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkAndPlayCommercials();
    });
  }

  /// Проверка и воспроизведение рекламы по расписанию
  void _checkAndPlayCommercials() {
    final now = DateTime.now();
    debugPrint('[CommercialService] Periodic check at $now');
    debugPrint('[CommercialService] Total commercials: ${_commercials.length}');

    // Если уже играем рекламу, пропускаем проверку
    if (_isPlayingCommercials) {
      debugPrint(
        '[CommercialService] Already playing commercials, skipping check',
      );
      return;
    }

    // Собираем все рекламные блоки, которые должны играть сейчас
    final commercialsToPlay = <Commercial>[];

    for (final commercial in _commercials) {
      debugPrint('[CommercialService] Checking commercial: ${commercial.name}');
      debugPrint('[CommercialService] - live: ${commercial.live}');
      debugPrint(
        '[CommercialService] - isActiveAt(now): ${commercial.isActiveAt(now)}',
      );
      debugPrint(
        '[CommercialService] - shouldPlayAt(now): ${commercial.shouldPlayAt(now)}',
      );

      if (commercial.shouldPlayAt(now)) {
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" should play now (periodic check)',
        );
        commercialsToPlay.add(commercial);
      } else {
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" should NOT play now',
        );
      }
    }

    // Если есть реклама для воспроизведения, добавляем в очередь
    if (commercialsToPlay.isNotEmpty) {
      debugPrint(
        '[CommercialService] Found ${commercialsToPlay.length} commercials to play',
      );
      _addToQueue(commercialsToPlay);
    }
  }

  // Удалено: _startCommercialEventTimer() и _handleCommercialEvent() - заменено на простой периодический таймер

  /// Запуск воспроизведения рекламы
  Future<void> _triggerCommercialPlayback(Commercial commercial) async {
    debugPrint(
      '[CommercialService] Triggering commercial playback: ${commercial.name}',
    );

    // Получаем все треки рекламы, которые скачаны локально
    final tracksToPlay = commercial.tracks
        .where((track) => track.localPath != null)
        .toList();

    debugPrint(
      '[CommercialService] Commercial "${commercial.name}" has ${commercial.tracks.length} total tracks, ${tracksToPlay.length} local tracks',
    );

    if (tracksToPlay.isNotEmpty) {
      debugPrint(
        '[CommercialService] Playing ${tracksToPlay.length} commercial tracks for ${commercial.name}',
      );

      // Логируем детали о треках
      for (int i = 0; i < tracksToPlay.length; i++) {
        final track = tracksToPlay[i];
        debugPrint(
          '[CommercialService] Track ${i + 1}: ID=${track.id}, localPath=${track.localPath}, url=${track.url}',
        );
      }

      // Проверяем, установлен ли callback
      if (onCommercialShouldPlay != null) {
        debugPrint('[CommercialService] Callback is set, calling it...');
        await onCommercialShouldPlay?.call(tracksToPlay, commercial.name);
        debugPrint('[CommercialService] Callback completed');
      } else {
        debugPrint(
          '[CommercialService] ERROR: No callback set for commercial playback!',
        );
      }
    } else {
      debugPrint(
        '[CommercialService] No local tracks available for commercial "${commercial.name}"',
      );

      // Показываем детали о треках
      for (int i = 0; i < commercial.tracks.length; i++) {
        final track = commercial.tracks[i];
        debugPrint(
          '[CommercialService] Track ${i + 1}: ID=${track.id}, localPath=${track.localPath}',
        );
      }
    }
  }

  /// Добавление рекламы в очередь
  void _addToQueue(List<Commercial> commercials) {
    debugPrint(
      '[CommercialService] Adding ${commercials.length} commercials to queue',
    );

    // Добавляем только те рекламы, которых еще нет в очереди
    for (final commercial in commercials) {
      if (!_commercialQueue.any((c) => c.name == commercial.name)) {
        _commercialQueue.add(commercial);
        debugPrint('[CommercialService] Added "${commercial.name}" to queue');
      } else {
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" already in queue',
        );
      }
    }

    // Если еще не играем рекламу, начинаем обработку очереди
    if (!_isPlayingCommercials && _commercialQueue.isNotEmpty) {
      _processQueue();
    }
  }

  /// Обработка очереди рекламных слотов
  Future<void> _processQueue() async {
    if (_isPlayingCommercials || _commercialQueue.isEmpty) {
      return;
    }

    _isPlayingCommercials = true;
    debugPrint(
      '[CommercialService] Starting queue processing with ${_commercialQueue.length} commercials',
    );

    try {
      // Играем рекламу по очереди в порядке добавления в массив
      for (int i = 0; i < _commercialQueue.length; i++) {
        final commercial = _commercialQueue[i];
        debugPrint(
          '[CommercialService] Processing queue item ${i + 1}/${_commercialQueue.length}: ${commercial.name}',
        );

        await _triggerCommercialPlayback(commercial);

        // Пауза между рекламными блоками убрана
      }
    } catch (e) {
      debugPrint('[CommercialService] Error processing commercial queue: $e');
    } finally {
      // Очищаем очередь и сбрасываем флаг
      _commercialQueue.clear();
      _isPlayingCommercials = false;
      debugPrint('[CommercialService] Queue processing completed');
    }
  }

  /// Обновление событий рекламы (вызывается при обновлении данных)
  void refreshCommercialEvents() {
    debugPrint('[CommercialService] Refreshing commercial events...');
    _startPeriodicCheckTimer();
  }

  /// Получить активные рекламные блоки в данный момент
  List<Commercial> getActiveCommercials(DateTime time) {
    return _commercials.where((c) => c.isActiveAt(time)).toList();
  }

  /// Получить следующее время проигрывания любой рекламы
  DateTime? getNextCommercialTime() {
    DateTime? nextTime;
    final now = DateTime.now();

    for (Commercial commercial in _commercials) {
      final commercialNextTime = commercial.getNextPlayTime(now);
      if (commercialNextTime != null) {
        if (nextTime == null || commercialNextTime.isBefore(nextTime)) {
          nextTime = commercialNextTime;
        }
      }
    }

    return nextTime;
  }

  /// Проверить, все ли рекламные треки скачаны
  bool areAllCommercialsDownloaded() {
    if (_commercials.isEmpty) return true;

    for (Commercial commercial in _commercials) {
      for (CommercialTrack track in commercial.tracks) {
        if (track.localPath == null) {
          return false;
        }

        final file = File(track.localPath!);
        if (!file.existsSync()) {
          return false;
        }
      }
    }

    return true;
  }

  /// Очистка кеша рекламы
  Future<void> clearCache() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      if (await commercialDir.exists()) {
        await commercialDir.delete(recursive: true);
        debugPrint('[CommercialService] Commercial cache cleared');
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('cached_commercials');

      _commercials = [];
      notifyListeners();
    } catch (e) {
      debugPrint('[CommercialService] Error clearing cache: $e');
    }
  }

  @override
  void dispose() {
    _checkTimer?.cancel();
    super.dispose();
  }
}
