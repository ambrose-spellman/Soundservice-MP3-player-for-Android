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

/// Событие рекламы
class CommercialEvent {
  final DateTime time;
  final Commercial commercial;
  final String type; // 'start' или 'end'

  CommercialEvent({
    required this.time,
    required this.commercial,
    required this.type,
  });
}

class CommercialService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  List<Commercial> _commercials = [];
  Timer? _checkTimer;

  // Событийная система для рекламы
  List<CommercialEvent> _commercialEvents = [];
  Timer? _nextCommercialEventTimer;

  // Callback для уведомления о необходимости проиграть рекламу
  Function(List<CommercialTrack>, String commercialName)?
  onCommercialShouldPlay;

  List<Commercial> get commercials => _commercials;

  /// Инициализация сервиса
  Future<void> initialize(String code) async {
    debugPrint('[CommercialService] Initializing...');

    // Загружаем из кеша
    await _loadFromCache();

    // Загружаем с сервера
    await loadCommercials(code);

    // Вычисляем события рекламы и запускаем событийный таймер
    _calculateCommercialEvents();
    _startCommercialEventTimer();

    debugPrint(
      '[CommercialService] Initialized with ${_commercials.length} commercials',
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

      // Пересчитываем события рекламы после загрузки новых данных
      _calculateCommercialEvents();
      _startCommercialEventTimer();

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

  /// Вычисление всех событий рекламы на ближайшие 24 часа
  void _calculateCommercialEvents() {
    debugPrint('[CommercialService] _calculateCommercialEvents() called');
    _commercialEvents.clear();
    final now = DateTime.now();
    final endTime = now.add(const Duration(hours: 24));

    debugPrint(
      '[CommercialService] Calculating commercial events from ${now} to ${endTime}',
    );
    debugPrint('[CommercialService] Total commercials: ${_commercials.length}');

    for (final commercial in _commercials) {
      // Вычисляем все моменты начала рекламных блоков
      final startEvents = _getCommercialStartEvents(commercial, now, endTime);

      debugPrint(
        '[CommercialService] Commercial ${commercial.name}: ${startEvents.length} start events',
      );

      _commercialEvents.addAll(startEvents);
    }

    // Сортируем события по времени
    _commercialEvents.sort((a, b) => a.time.compareTo(b.time));

    debugPrint(
      '[CommercialService] Calculated ${_commercialEvents.length} commercial events',
    );

    // Логируем первые 10 событий для отладки
    for (int i = 0; i < _commercialEvents.length && i < 10; i++) {
      final event = _commercialEvents[i];
      debugPrint(
        '[CommercialService] Event ${i + 1}: ${event.time} - ${event.type} ${event.commercial.name}',
      );
    }
  }

  /// Получение событий начала рекламы
  List<CommercialEvent> _getCommercialStartEvents(
    Commercial commercial,
    DateTime start,
    DateTime end,
  ) {
    final events = <CommercialEvent>[];

    // Проверяем каждый день в диапазоне
    for (
      DateTime day = start;
      day.isBefore(end);
      day = day.add(const Duration(days: 1))
    ) {
      // Проверяем, входит ли день в диапазон дат рекламы
      if (!_isDateInRange(day, commercial.startDate, commercial.endDate)) {
        continue;
      }

      // Проверяем день недели
      final weekday = day.weekday - 1; // 0 = Monday, 6 = Sunday
      if (!commercial.days.contains(weekday)) {
        continue;
      }

      // Проверяем каждое время из списка times
      for (final timeStr in commercial.times) {
        final timeParts = timeStr.split(':');
        final hour = int.parse(timeParts[0]);
        final minute = int.parse(timeParts[1]);

        // Создаем событие начала рекламы
        final startDateTime = DateTime(
          day.year,
          day.month,
          day.day,
          hour,
          minute,
        );

        if (startDateTime.isAfter(start) && startDateTime.isBefore(end)) {
          events.add(
            CommercialEvent(
              time: startDateTime,
              commercial: commercial,
              type: 'start',
            ),
          );
        }
      }
    }

    return events;
  }

  /// Проверка, входит ли дата в диапазон
  bool _isDateInRange(DateTime date, String startDate, String endDate) {
    final start = _parseDate(startDate);
    final end = _parseDate(endDate);
    return date.isAfter(start.subtract(const Duration(days: 1))) &&
        date.isBefore(end.add(const Duration(days: 1)));
  }

  /// Парсинг даты из формата dd.MM.yyyy
  DateTime _parseDate(String date) {
    final parts = date.split('.');
    return DateTime(
      int.parse(parts[2]),
      int.parse(parts[1]),
      int.parse(parts[0]),
    );
  }

  /// Запуск событийного таймера для рекламы
  void _startCommercialEventTimer() {
    _nextCommercialEventTimer?.cancel();

    if (_commercialEvents.isEmpty) {
      debugPrint('[CommercialService] No commercial events, timer not started');
      return;
    }

    // Находим следующее событие
    final now = DateTime.now();
    final nextEvent = _commercialEvents.firstWhere(
      (event) => event.time.isAfter(now),
      orElse: () => _commercialEvents.first,
    );

    final timeUntilEvent = nextEvent.time.difference(now);

    debugPrint(
      '[CommercialService] Next commercial event: ${nextEvent.time} (${nextEvent.type} ${nextEvent.commercial.name}) in ${timeUntilEvent.inMinutes} minutes',
    );

    // Устанавливаем таймер на следующее событие
    _nextCommercialEventTimer = Timer(timeUntilEvent, () {
      _handleCommercialEvent(nextEvent);
      _startCommercialEventTimer(); // Планируем следующее событие
    });
  }

  /// Обработка события рекламы
  void _handleCommercialEvent(CommercialEvent event) {
    debugPrint(
      '[CommercialService] Handling commercial event: ${event.time} - ${event.type} ${event.commercial.name}',
    );

    if (event.type == 'start') {
      // Начало рекламного блока - запускаем рекламу
      _triggerCommercialPlayback(event.commercial);
    }
  }

  /// Запуск воспроизведения рекламы
  void _triggerCommercialPlayback(Commercial commercial) {
    debugPrint(
      '[CommercialService] Triggering commercial playback: ${commercial.name}',
    );

    // Получаем все треки рекламы, которые скачаны локально
    final tracksToPlay = commercial.tracks
        .where((track) => track.localPath != null)
        .toList();

    if (tracksToPlay.isNotEmpty) {
      debugPrint(
        '[CommercialService] Playing ${tracksToPlay.length} commercial tracks for ${commercial.name}',
      );
      onCommercialShouldPlay?.call(tracksToPlay, commercial.name);
    } else {
      debugPrint(
        '[CommercialService] No local tracks available for commercial "${commercial.name}"',
      );
    }
  }

  /// Обновление событий рекламы (вызывается при обновлении данных)
  void refreshCommercialEvents() {
    debugPrint('[CommercialService] Refreshing commercial events...');
    _calculateCommercialEvents();
    _startCommercialEventTimer();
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
    _nextCommercialEventTimer?.cancel();
    super.dispose();
  }
}
