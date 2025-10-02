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

class CommercialService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  List<Commercial> _commercials = [];
  Timer? _checkTimer;
  DateTime? _lastCheckTime;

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

    // Запускаем таймер проверки расписания (каждую минуту)
    _startScheduleCheck();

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

  /// Запуск проверки расписания
  void _startScheduleCheck() {
    _checkTimer?.cancel();

    // Проверяем каждую минуту
    _checkTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkSchedule();
    });

    // Первая проверка сразу
    _checkSchedule();
  }

  /// Проверка расписания
  void _checkSchedule() {
    final now = DateTime.now();

    // Округляем до минуты
    final currentMinute = DateTime(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
    );

    // Если уже проверяли в эту минуту - пропускаем
    if (_lastCheckTime != null &&
        _lastCheckTime!.year == currentMinute.year &&
        _lastCheckTime!.month == currentMinute.month &&
        _lastCheckTime!.day == currentMinute.day &&
        _lastCheckTime!.hour == currentMinute.hour &&
        _lastCheckTime!.minute == currentMinute.minute) {
      return;
    }

    _lastCheckTime = currentMinute;

    debugPrint('[CommercialService] Checking schedule at ${currentMinute}');

    // Проверяем все рекламные блоки
    for (Commercial commercial in _commercials) {
      if (commercial.shouldPlayAt(currentMinute)) {
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" should play now!',
        );

        // Получаем треки с локальными путями
        final tracksToPlay = commercial.tracks
            .where((track) => track.localPath != null)
            .toList();

        if (tracksToPlay.isNotEmpty) {
          debugPrint(
            '[CommercialService] Playing ${tracksToPlay.length} commercial tracks',
          );
          onCommercialShouldPlay?.call(tracksToPlay, commercial.name);
        } else {
          debugPrint(
            '[CommercialService] No local tracks available for commercial "${commercial.name}"',
          );
        }
      }
    }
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
