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
import '../exceptions/api_exceptions.dart';

// Удалено: класс CommercialEvent - больше не используется

class CommercialService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  List<Commercial> _commercials = [];
  Timer? _checkTimer;
  String? _authCode; // Сохраняем код авторизации для запросов

  // Удалено: событийная система рекламы (заменена на простой периодический таймер)

  // Очередь рекламных слотов для обработки пересекающихся времен
  List<Commercial> _commercialQueue = [];
  bool _isPlayingCommercials = false;

  // Callback для уведомления о необходимости проиграть рекламу
  Future<void> Function(List<CommercialTrack>, String commercialName)?
  onCommercialShouldPlay;

  // Callback для обработки ошибок авторизации
  void Function()? onUnauthorized;

  List<Commercial> get commercials => _commercials;

  /// Запуск таймера проверки рекламы (вызывается после готовности плеера)
  void startTimer() {
    debugPrint('[CommercialService] Starting periodic check timer...');
    _startPeriodicCheckTimer();
  }

  /// Немедленная проверка расписания (без ожидания таймера)
  Future<void> checkNow() async {
    debugPrint('[CommercialService] Manual checkNow() invoked');
    await _checkAndPlayCommercials();
  }

  /// Инициализация сервиса
  Future<void> initialize(String code) async {
    debugPrint('[CommercialService] Initializing...');

    // Сохраняем код авторизации
    _authCode = code;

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

      // Сохраняем код авторизации
      _authCode = code;

      final commercials = await _apiService.getCommercials(code);
      _commercials = commercials;

      debugPrint(
        '[CommercialService] Loaded ${_commercials.length} commercials',
      );

      // Сохраняем в кеш
      await _saveToCache();

      // Улучшено: всегда пробуем стартовать таймер после загрузки commercial'ов — он сам не стартует если _commercials.isEmpty
      debugPrint(
        '[CommercialService] Always trying to start periodic timer after commercials load (auto/reload)...',
      );
      _startPeriodicCheckTimer();

      notifyListeners();
    } catch (e) {
      debugPrint('[CommercialService] Error loading commercials: $e');
    }
  }

  /// Обновление рекламы с сервера (для периодической проверки)
  Future<void> _updateCommercialsFromServer(String code) async {
    try {
      debugPrint('[CommercialService] Updating commercials from server...');

      // Сохраняем старые данные для сравнения
      final oldCommercials = List<Commercial>.from(_commercials);

      // Загружаем новые данные с сервера
      final newCommercials = await _apiService.getCommercials(
        code,
        checkAuth: true,
      );

      debugPrint(
        '[CommercialService] Server returned ${newCommercials.length} commercials',
      );

      // Проверяем изменения
      final hasChanges = _compareCommercials(oldCommercials, newCommercials);

      if (hasChanges) {
        debugPrint(
          '[CommercialService] Commercials changed, updating cache and downloading new tracks',
        );

        // Обновляем список рекламы
        _commercials = newCommercials;

        // Сохраняем в кеш
        await _saveToCache();

        // Докачиваем только НОВЫЕ треки
        await _downloadNewTracks(oldCommercials, newCommercials);

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[CommercialService] Commercials updated successfully');
      } else {
        debugPrint('[CommercialService] No changes in commercials');
      }
    } catch (e) {
      debugPrint('[CommercialService] Error updating commercials: $e');

      // Если это ошибка авторизации, вызываем callback
      if (e is UnauthorizedException) {
        debugPrint(
          '[CommercialService] Unauthorized access detected - triggering logout',
        );
        onUnauthorized?.call();
        return;
      }

      // При других ошибках продолжаем работать с кешированными данными
    }
  }

  /// Сравнение старых и новых рекламных данных
  bool _compareCommercials(List<Commercial> oldList, List<Commercial> newList) {
    // Если количество изменилось - точно есть изменения
    if (oldList.length != newList.length) {
      debugPrint(
        '[CommercialService] Commercials count changed: ${oldList.length} -> ${newList.length}',
      );
      return true;
    }

    // Сравниваем каждую рекламу
    for (int i = 0; i < newList.length; i++) {
      final newCommercial = newList[i];

      // Ищем соответствующую рекламу в старом списке
      final oldCommercial = oldList.firstWhere(
        (c) => c.name == newCommercial.name,
        orElse: () => Commercial(
          name: '',
          startDate: '',
          endDate: '',
          startTime: '',
          times: [],
          days: [],
          period: 0,
          live: false,
          tracks: [],
        ),
      );

      // Если не нашли - это новая реклама
      if (oldCommercial.name.isEmpty) {
        debugPrint(
          '[CommercialService] Found new commercial: ${newCommercial.name}',
        );
        return true;
      }

      // Сравниваем параметры
      if (oldCommercial.live != newCommercial.live ||
          oldCommercial.startDate != newCommercial.startDate ||
          oldCommercial.endDate != newCommercial.endDate ||
          oldCommercial.startTime != newCommercial.startTime ||
          oldCommercial.period != newCommercial.period ||
          !_listsEqual(oldCommercial.times, newCommercial.times) ||
          !_listsEqual(oldCommercial.days, newCommercial.days)) {
        debugPrint(
          '[CommercialService] Commercial "${newCommercial.name}" parameters changed',
        );
        return true;
      }

      // Сравниваем количество треков
      if (oldCommercial.tracks.length != newCommercial.tracks.length) {
        debugPrint(
          '[CommercialService] Commercial "${newCommercial.name}" tracks count changed: ${oldCommercial.tracks.length} -> ${newCommercial.tracks.length}',
        );
        return true;
      }

      // Сравниваем ID треков
      for (int j = 0; j < newCommercial.tracks.length; j++) {
        final oldTrackIds = oldCommercial.tracks.map((t) => t.id).toList();
        if (!oldTrackIds.contains(newCommercial.tracks[j].id)) {
          debugPrint(
            '[CommercialService] Found new track ${newCommercial.tracks[j].id} in commercial "${newCommercial.name}"',
          );
          return true;
        }
      }
    }

    return false;
  }

  /// Вспомогательный метод для сравнения списков
  bool _listsEqual<T>(List<T> list1, List<T> list2) {
    if (list1.length != list2.length) return false;
    for (int i = 0; i < list1.length; i++) {
      if (list1[i] != list2[i]) return false;
    }
    return true;
  }

  /// Докачка только новых треков
  Future<void> _downloadNewTracks(
    List<Commercial> oldCommercials,
    List<Commercial> newCommercials,
  ) async {
    debugPrint('[CommercialService] Checking for new tracks to download...');

    // Собираем ID всех старых треков
    final oldTrackIds = <int>{};
    for (final commercial in oldCommercials) {
      for (final track in commercial.tracks) {
        oldTrackIds.add(track.id);
      }
    }

    // Находим новые треки
    final newTracks = <CommercialTrack>[];
    for (final commercial in newCommercials) {
      for (final track in commercial.tracks) {
        if (!oldTrackIds.contains(track.id)) {
          newTracks.add(track);
          debugPrint(
            '[CommercialService] Found new track to download: ${track.id}',
          );
        }
      }
    }

    if (newTracks.isEmpty) {
      debugPrint('[CommercialService] No new tracks to download');
      return;
    }

    debugPrint(
      '[CommercialService] Downloading ${newTracks.length} new tracks in background...',
    );

    // Скачиваем новые треки в фоне
    for (final track in newTracks) {
      await _downloadCommercialTrack(track);
    }

    // Обновляем локальные пути после скачивания
    await _updateLocalPaths();
    await _saveToCache();

    debugPrint(
      '[CommercialService] Finished downloading ${newTracks.length} new tracks',
    );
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

      debugPrint(
        '[CommercialService] Downloading commercial track ${track.id}...',
      );

      final dio = Dio();
      await dio.download(
        track.url,
        localPath,
        onReceiveProgress: (received, total) {
          if (total != -1) {
            // Убираем показ прогресса скачивания рекламы
            // final progress = (received / total * 100).toStringAsFixed(0);
            // debugPrint(
            //   '[CommercialService] Commercial ${track.id}: $progress%',
            // );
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
  Future<void> _checkAndPlayCommercials() async {
    final now = DateTime.now();
    debugPrint(
      '[CommercialService] ===== PERIODIC COMMERCIAL CHECK STARTED =====',
    );
    debugPrint('[CommercialService] Check time: $now');
    debugPrint(
      '[CommercialService] Total commercials in cache: ${_commercials.length}',
    );
    debugPrint(
      '[CommercialService] Auth code: ${_authCode?.substring(0, 3)}***',
    );

    // Если уже играем рекламу, пропускаем проверку
    if (_isPlayingCommercials) {
      debugPrint(
        '[CommercialService] Already playing commercials, skipping check',
      );
      return;
    }

    // ========== НОВАЯ ЛОГИКА: ЗАПРОС НА СЕРВЕР ==========
    // Получаем актуальные данные с сервера
    if (_authCode != null) {
      await _updateCommercialsFromServer(_authCode!);
    } else {
      debugPrint('[CommercialService] No auth code, using cached commercials');
      // Если нет кода авторизации, прекращаем проверку
      debugPrint(
        '[CommercialService] Auth code is null, stopping commercial checks',
      );
      return;
    }
    // ====================================================

    // Проверяем, не остановлено ли вещание на сервере
    if (_commercials.isEmpty) {
      debugPrint(
        '[CommercialService] Commercials list is empty - broadcasting stopped on server',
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
    } else {
      debugPrint('[CommercialService] No commercials to play at this time');

      // Доп. гарантия: если треки не скачаны, докачаем в фоне
      final allLocal = _areAllCommercialTracksLocal();
      debugPrint('[CommercialService] All commercial tracks local: $allLocal');
      if (!allLocal) {
        debugPrint(
          '[CommercialService] Ensuring commercials are downloaded (background)...',
        );
        try {
          await _downloadAllCommercials();
          await _updateLocalPaths();
          debugPrint('[CommercialService] Commercials ensured locally');
        } catch (e) {
          debugPrint(
            '[CommercialService] Error ensuring commercials locally: $e',
          );
        }
      }
    }

    debugPrint(
      '[CommercialService] ===== PERIODIC COMMERCIAL CHECK COMPLETED =====',
    );
  }

  // Удалено: _startCommercialEventTimer() и _handleCommercialEvent() - заменено на простой периодический таймер

  /// Запуск воспроизведения рекламы
  Future<void> _triggerCommercialPlayback(Commercial commercial) async {
    debugPrint(
      '[CommercialService] Triggering commercial playback: ${commercial.name}',
    );

    // Получаем все треки рекламы, которые скачаны локально
    List<CommercialTrack> tracksToPlay = commercial.tracks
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

      // Пытаемся докачать треки и выполнить одноразовую попытку воспроизвести снова
      debugPrint(
        '[CommercialService] Attempting to download missing commercial tracks...',
      );
      for (final t in commercial.tracks) {
        await _downloadCommercialTrack(t);
      }

      // Обновляем локальные пути
      await _updateLocalPaths();

      // Повторная выборка локальных треков
      tracksToPlay = commercial.tracks
          .where((track) => track.localPath != null)
          .toList();

      debugPrint(
        '[CommercialService] After download, local tracks count: ${tracksToPlay.length}',
      );
      if (tracksToPlay.isNotEmpty) {
        if (onCommercialShouldPlay != null) {
          debugPrint(
            '[CommercialService] Re-calling playback callback after download',
          );
          await onCommercialShouldPlay?.call(tracksToPlay, commercial.name);
          debugPrint('[CommercialService] Callback completed after download');
        }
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

  /// Проверка: все ли рекламные треки присутствуют локально
  bool _areAllCommercialTracksLocal() {
    if (_commercials.isEmpty) return true;

    for (final commercial in _commercials) {
      for (final track in commercial.tracks) {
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
      _authCode = null; // Очищаем код авторизации

      // Останавливаем таймер
      _checkTimer?.cancel();
      _checkTimer = null;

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
