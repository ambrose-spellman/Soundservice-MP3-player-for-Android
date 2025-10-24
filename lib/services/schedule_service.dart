import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import '../models/cached_track.dart';
import '../exceptions/api_exceptions.dart';
import 'api_service.dart';
import 'cache_service.dart';
import 'audio_service.dart';
import 'commercial_service.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:ntp/ntp.dart';
import 'timezone_service.dart';

/// Событие расписания
class ScheduleEvent {
  final DateTime time;
  final Playlist playlist;
  final String type; // 'start' или 'end'

  ScheduleEvent({
    required this.time,
    required this.playlist,
    required this.type,
  });
}

class ScheduleService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  final CacheService _cacheService = CacheService();
  final AudioPlayerService _audioService = AudioPlayerService();
  CommercialService? _commercialService;
  bool _commercialsInitialized = false;

  VoidCallback? onPlaylistFullyDownloaded;
  VoidCallback? onPlaylistReady;
  VoidCallback?
  onPlaylistReadyWithTwoTracks; // Новый callback для готовности с 2 треками
  VoidCallback? onDownloadStarted; // Callback для начала загрузки

  List<Playlist> _playlists = [];
  Playlist? _currentActivePlaylist;
  Timer? _scheduleTimer;
  Timer? _syncTimer;
  Timer? _cacheStatusTimer;
  Timer? _playlistCheckTimer; // Таймер проверки плейлистов каждые 3 минуты
  String? _authCode;

  // Событийная система расписания
  List<ScheduleEvent> _scheduleEvents = [];
  Timer? _nextEventTimer;

  // Флаг для отслеживания пользовательского выбора плейлиста
  // Удален флаг _isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  // Флаг для предотвращения автоматического переключения при инициализации
  bool _isInitializing = false;

  // Флаг для проверки авторизации при загрузке плейлистов
  bool _checkAuth = true;

  // Новая логика прогрессивной загрузки
  bool _isDownloading = false;
  Playlist? _currentDownloadingPlaylist;
  int _currentDownloadingTrackIndex = 0;
  bool _isDownloadPaused = false;

  // Stream для уведомления об обновлении прогресса скачивания
  final StreamController<Map<int, int>> _downloadProgressController =
      StreamController<Map<int, int>>.broadcast();

  // Stream для уведомлений (интернет, ошибки и т.д.)
  final StreamController<String> _notificationController =
      StreamController<String>.broadcast();

  // Геттеры для подписки на стримы
  Stream<Map<int, int>> get downloadProgressStream =>
      _downloadProgressController.stream;
  Stream<String> get notificationStream => _notificationController.stream;

  // Состояние загрузки по плейлистам
  final Map<int, List<Track>> _playlistShuffledTracks =
      {}; // playlistId -> shuffled tracks
  final Map<int, int> _playlistDownloadedCount =
      {}; // playlistId -> downloaded count
  final Map<int, bool> _playlistReadyToPlay =
      {}; // playlistId -> ready (min 2 tracks)

  // Отслеживание состояния интернета
  bool _isOnline = true;
  bool _wasDownloadingWhenOffline = false;

  bool _isDisposed = false;

  // Геттеры для новой логики
  bool get isDownloading => _isDownloading;
  Playlist? get currentDownloadingPlaylist => _currentDownloadingPlaylist;
  bool get isDownloadPaused => _isDownloadPaused;
  // Удален геттер isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  /// Вычисление всех событий расписания на ближайшие 24 часа
  void _calculateScheduleEvents() {
    debugPrint('[ScheduleService] _calculateScheduleEvents() called');
    _scheduleEvents.clear();
    final now = getNowSynced();
    final endTime = now.add(const Duration(hours: 24));

    debugPrint(
      '[ScheduleService] Calculating schedule events from ${now} to ${endTime}',
    );
    debugPrint(
      '[ScheduleService] Total playlists: ${_playlists.length}',
    ); // ДОБАВИТЬ

    for (final playlist in _playlists) {
      // Вычисляем все моменты начала и окончания плейлиста
      final startEvents = _getPlaylistStartEvents(playlist, now, endTime);
      final endEvents = _getPlaylistEndEvents(playlist, now, endTime);

      debugPrint(
        '[ScheduleService] Playlist ${playlist.name}: ${startEvents.length} start events, ${endEvents.length} end events',
      ); // ДОБАВИТЬ

      _scheduleEvents.addAll(startEvents);
      _scheduleEvents.addAll(endEvents);
    }

    // Сортируем события по времени
    _scheduleEvents.sort((a, b) => a.time.compareTo(b.time));

    debugPrint(
      '[ScheduleService] Calculated ${_scheduleEvents.length} schedule events',
    );

    // Логируем первые 10 событий для отладки
    for (int i = 0; i < _scheduleEvents.length && i < 10; i++) {
      final event = _scheduleEvents[i];
      debugPrint(
        '[ScheduleService] Event ${i + 1}: ${event.time} - ${event.type} ${event.playlist.name}',
      );
    }
  }

  /// Получение событий начала плейлиста
  List<ScheduleEvent> _getPlaylistStartEvents(
    Playlist playlist,
    DateTime start,
    DateTime end,
  ) {
    final events = <ScheduleEvent>[];
    final startTime = _timeToMinutes(playlist.startTime);

    // Проверяем каждый день в диапазоне
    for (
      DateTime day = start;
      day.isBefore(end);
      day = day.add(const Duration(days: 1))
    ) {
      // Проверяем, входит ли день в диапазон дат плейлиста
      if (!_isDateInRange(day, playlist.startDate, playlist.endDate)) {
        continue;
      }

      // Проверяем день недели
      final weekday = day.weekday - 1; // 0 = Monday, 6 = Sunday
      if (!playlist.days.contains(weekday)) {
        continue;
      }

      // Создаем событие начала
      final startDateTime = DateTime(
        day.year,
        day.month,
        day.day,
        startTime ~/ 60,
        startTime % 60,
      );

      if (startDateTime.isAfter(start) && startDateTime.isBefore(end)) {
        events.add(
          ScheduleEvent(time: startDateTime, playlist: playlist, type: 'start'),
        );
      }
    }

    return events;
  }

  /// Получение событий окончания плейлиста
  List<ScheduleEvent> _getPlaylistEndEvents(
    Playlist playlist,
    DateTime start,
    DateTime end,
  ) {
    final events = <ScheduleEvent>[];
    final endTime = _timeToMinutes(playlist.endTime);

    // Проверяем каждый день в диапазоне
    for (
      DateTime day = start;
      day.isBefore(end);
      day = day.add(const Duration(days: 1))
    ) {
      // Проверяем, входит ли день в диапазон дат плейлиста
      if (!_isDateInRange(day, playlist.startDate, playlist.endDate)) {
        continue;
      }

      // Проверяем день недели
      final weekday = day.weekday - 1;
      if (!playlist.days.contains(weekday)) {
        continue;
      }

      // Создаем событие окончания
      final endDateTime = DateTime(
        day.year,
        day.month,
        day.day,
        endTime ~/ 60,
        endTime % 60,
      );

      if (endDateTime.isAfter(start) && endDateTime.isBefore(end)) {
        events.add(
          ScheduleEvent(time: endDateTime, playlist: playlist, type: 'end'),
        );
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

  /// Конвертация времени в минуты
  int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  /// Запуск событийного таймера
  void _startEventTimer() {
    _nextEventTimer?.cancel();

    if (_scheduleEvents.isEmpty) {
      debugPrint('[ScheduleService] No schedule events, timer not started');
      return;
    }

    // Находим следующее событие
    final now = getNowSynced();
    final nextEvent = _scheduleEvents.firstWhere(
      (event) => event.time.isAfter(now),
      orElse: () => _scheduleEvents.first,
    );

    final timeUntilEvent = nextEvent.time.difference(now);

    debugPrint(
      '[ScheduleService] Next event: ${nextEvent.time} (${nextEvent.type} ${nextEvent.playlist.name}) in ${timeUntilEvent.inMinutes} minutes',
    );

    // Устанавливаем таймер на следующее событие
    _nextEventTimer = Timer(timeUntilEvent, () {
      _handleScheduleEvent(nextEvent);
      _startEventTimer(); // Планируем следующее событие
    });
  }

  /// Обработка события расписания
  void _handleScheduleEvent(ScheduleEvent event) {
    debugPrint(
      '[ScheduleService] Handling event: ${event.time} - ${event.type} ${event.playlist.name}',
    );

    if (event.type == 'start') {
      // Начало плейлиста - переключаемся на него
      // Переключение по расписанию
      _switchToPlaylist(event.playlist);
    } else if (event.type == 'end') {
      // Окончание плейлиста - переключаемся на следующий активный
      _switchToNextActivePlaylist();
    }
  }

  /// Переключение на следующий активный плейлист
  void _switchToNextActivePlaylist() {
    final now = getNowSynced();

    debugPrint(
      '[ScheduleService] _switchToNextActivePlaylist called at ${now}',
    );

    // Ищем ближайший плейлист
    Playlist? nextPlaylist;
    final currentMinutes = now.hour * 60 + now.minute;
    int minTimeDiff = 1440; // Максимальное время в минутах (24 часа)

    // Сортируем плейлисты по времени начала
    final sortedPlaylists = List<Playlist>.from(_playlists)
      ..sort(
        (a, b) =>
            _timeToMinutes(a.startTime).compareTo(_timeToMinutes(b.startTime)),
      );

    debugPrint('[ScheduleService] Looking for nearest playlist');

    for (final playlist in sortedPlaylists) {
      final startTime = _timeToMinutes(playlist.startTime);
      int timeDiff;

      if (startTime >= currentMinutes) {
        // Плейлист начинается сегодня
        timeDiff = startTime - currentMinutes;
      } else {
        // Плейлист начинается завтра
        timeDiff = (1440 - currentMinutes) + startTime;
      }

      debugPrint(
        '[ScheduleService] Playlist ${playlist.name}: startTime=${playlist.startTime} (${startTime} min), current=${currentMinutes} min, diff=${timeDiff} min',
      );

      // Ищем ближайший плейлист, который должен начаться
      if (timeDiff < minTimeDiff) {
        nextPlaylist = playlist;
        minTimeDiff = timeDiff;
        debugPrint(
          '[ScheduleService] Found nearer playlist: ${playlist.name} (diff: ${timeDiff} min)',
        );
      }
    }

    if (nextPlaylist != null) {
      // Если следующий плейлист начинается в течение 5 минут, переключаемся на него
      // Иначе продолжаем играть текущий плейлист
      const maxGapMinutes = 5;

      if (minTimeDiff <= maxGapMinutes) {
        debugPrint(
          '[ScheduleService] Next playlist starts in ${minTimeDiff} minutes (≤${maxGapMinutes}), switching now',
        );

        // Переключение по расписанию

        _switchToPlaylistWithFade(nextPlaylist);
      } else {
        debugPrint(
          '[ScheduleService] Next playlist starts in ${minTimeDiff} minutes (>${maxGapMinutes}), continuing current playlist',
        );

        // Продолжаем играть текущий плейлист
        // Не останавливаем воспроизведение
      }
    } else {
      debugPrint('[ScheduleService] No playlists found, pausing');
      _audioService.pause();
    }
  }

  /// Запуск таймера расписания (событийный подход)
  void _startScheduleTimer() {
    debugPrint('[ScheduleService] _startScheduleTimer() called');
    _scheduleTimer?.cancel();

    // Вычисляем все события расписания
    _calculateScheduleEvents();

    // Запускаем событийный таймер
    _startEventTimer();

    debugPrint('[ScheduleService] Event-based schedule timer started');
  }

  // Проверка готовности плейлиста к воспроизведению (минимум 2 трека)
  bool isPlaylistReadyToPlay(int playlistId) {
    return _playlistReadyToPlay[playlistId] ?? false;
  }

  // Получение количества скачанных треков (из памяти, обновляется при проверке кеша)
  int getPlaylistDownloadedCount(int playlistId) {
    return _playlistDownloadedCount[playlistId] ?? 0;
  }

  // Принудительная проверка кеша для всех плейлистов
  Future<void> refreshAllPlaylistsCacheStatus() async {
    for (final playlist in _playlists) {
      await _updatePlaylistDownloadProgress(playlist.id);
    }
    notifyListeners(); // Уведомляем UI об обновлении
  }

  int getPlaylistTotalCount(int playlistId) {
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );
    return playlist.tracks.length;
  }

  Duration? _serverTimeDelta;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  ScheduleService() {
    // Подключаем callback для уведомления о начале воспроизведения трека
    _audioService.onTrackStarted = onTrackStarted;

    // Передаем сервисы в AudioPlayerService
    _audioService.setCacheService(_cacheService);
    _audioService.setApiService(_apiService);
    debugPrint(
      '[ScheduleService] ApiService and CacheService set in AudioPlayerService',
    );
    // AuthCode будет установлен позже в initialize()

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      final wasOnline = _isOnline;
      _isOnline = !results.contains(ConnectivityResult.none);

      if (_isOnline && !wasOnline) {
        // Интернет появился
        debugPrint('[ScheduleService] Internet connection restored');
        _notificationController.add('internet_restored');

        // Если была загрузка когда отключился интернет, возобновляем
        if (_wasDownloadingWhenOffline) {
          _wasDownloadingWhenOffline = false;
          final now = getNowSynced();
          final activePlaylist = _playlists
              .where((playlist) => playlist.isActiveAt(now))
              .firstOrNull;
          if (activePlaylist != null &&
              !isPlaylistReadyToPlay(activePlaylist.id)) {
            startProgressiveDownload(activePlaylist);
          }
        }
      } else if (!_isOnline && wasOnline) {
        // Интернет пропал
        debugPrint('[ScheduleService] Internet connection lost');

        // Запоминаем, была ли загрузка
        _wasDownloadingWhenOffline = _isDownloading;

        // Приостанавливаем загрузку
        if (_isDownloading) {
          pauseDownload();
        }

        _notificationController.add('internet_lost');
      }
    });
  }

  /// Установка CommercialService для интеграции рекламы
  void setCommercialService(CommercialService commercialService) {
    _commercialService = commercialService;
    debugPrint('[ScheduleService] CommercialService установлен');

    // Настраиваем callback для воспроизведения рекламы
    _commercialService
        ?.onCommercialShouldPlay = (commercialTracks, commercialName) async {
      debugPrint(
        '[ScheduleService] Получен запрос на воспроизведение рекламы: $commercialName (${commercialTracks.length} треков)',
      );
      await _playCommercial(commercialTracks, commercialName);
    };

    // Настраиваем callback для обработки ошибок авторизации
    _commercialService?.onUnauthorized = () {
      debugPrint(
        '[ScheduleService] Unauthorized access detected in CommercialService - triggering logout',
      );
      _notificationController.add('unauthorized');
    };

    debugPrint('[ScheduleService] Callbacks для рекламы настроены успешно');
  }

  /// Инициализация рекламы после готовности плеера
  Future<void> initializeCommercialsIfReady() async {
    if (_commercialsInitialized ||
        _authCode == null ||
        _commercialService == null) {
      return;
    }

    // Проверяем, есть ли хотя бы один плейлист с 2+ скачанными треками
    bool hasReadyPlaylist = false;
    for (final playlist in _playlists) {
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= 2) {
        hasReadyPlaylist = true;
        break;
      }
    }

    if (hasReadyPlaylist) {
      debugPrint(
        '[ScheduleService] Player is ready, initializing commercials...',
      );
      try {
        await _commercialService!.initialize(_authCode!);
        _commercialsInitialized = true;
        debugPrint('[ScheduleService] Commercials initialized successfully');

        // Запускаем таймер проверки рекламы только после готовности плеера
        _commercialService!.startTimer();
        debugPrint('[ScheduleService] Commercial timer started');
      } catch (e) {
        debugPrint('[ScheduleService] Error initializing commercials: $e');
      }
    }
  }

  /// Воспроизведение рекламы
  Future<void> _playCommercial(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) async {
    debugPrint(
      '[ScheduleService] Воспроизведение рекламы: $commercialName (${commercialTracks.length} треков)',
    );

    try {
      // Передаем рекламу в AudioService для воспроизведения
      await _audioService.playCommercials(commercialTracks, commercialName);
      debugPrint('[ScheduleService] Реклама успешно воспроизведена');
    } catch (e) {
      debugPrint('[ScheduleService] Ошибка воспроизведения рекламы: $e');
    }
  }

  // Геттеры
  List<Playlist> get playlists => _playlists;
  Playlist? get currentActivePlaylist => _currentActivePlaylist;
  AudioPlayerService get audioService => _audioService;
  CacheService get cacheService => _cacheService;
  ApiService get apiService =>
      _apiService; // Для настройки callback onUnauthorized

  // Инициализация с кодом авторизации
  Future<bool> initialize(String authCode, {bool checkAuth = true}) async {
    _isDisposed = false;
    _authCode = authCode;
    _checkAuth = checkAuth;

    // Передаем authCode в AudioService для отправки текущих треков
    _audioService.setAuthCode(authCode);
    debugPrint(
      '[ScheduleService] AuthCode set in AudioPlayerService: ${authCode.substring(0, 3)}***',
    );

    // Сбрасываем флаги загрузки
    _isDownloading = false;
    _isDownloadPaused = false;

    // Очищаем старые плейлисты при смене аккаунта
    _playlists.clear();
    _currentActivePlaylist = null;
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();

    // Очищаем кэш в базе данных для нового аккаунта
    try {
      await _cacheService.clearPlaylistsCache();
      debugPrint('[ScheduleService] Cleared cached playlists from database');
    } catch (e) {
      debugPrint('[ScheduleService] Error clearing cache: $e');
    }

    debugPrint(
      '[ScheduleService] Cleared old playlists and data for new account',
    );

    try {
      // Загружаем плейлисты из API
      await _loadPlaylistsFromApi();

      // Запускаем таймеры
      _startScheduleTimer();
      _startSyncTimer();
      _startPlaylistCheckTimer(); // Запускаем таймер проверки плейлистов каждые 3 минуты

      // НЕ переключаем плейлист автоматически при инициализации
      // Это будет сделано позже через AppProvider
      _isInitializing = true;
      debugPrint(
        '[ScheduleService] Initialization completed, skipping automatic playlist switch',
      );

      return true;
    } catch (e) {
      // Проверяем, является ли ошибка связанной с неверным кодом
      debugPrint('[ScheduleService] Ошибка в initialize: $e');
      debugPrint('[ScheduleService] Тип ошибки: ${e.runtimeType}');

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа')) {
        // Передаем ошибку вверх для правильной обработки
        debugPrint('[ScheduleService] Передаем ошибку неверного кода вверх');
        rethrow;
      }

      // Для других ошибок (сеть, сервер) пробуем загрузить из кэша
      debugPrint('[ScheduleService] Пробуем загрузить из кэша');
      try {
        await _loadPlaylistsFromCache();
        _startScheduleTimer();
        return _playlists.isNotEmpty;
      } catch (cacheError) {
        // Если и кэш не работает, передаем оригинальную ошибку
        debugPrint('[ScheduleService] Ошибка кэша: $cacheError');
        rethrow;
      }
    }
  }

  // Загрузка плейлистов из API
  Future<void> _loadPlaylistsFromApi() async {
    if (_authCode == null) return;

    try {
      debugPrint(
        '[ScheduleService] ===== LOAD PLAYLISTS FROM API STARTED =====',
      );
      debugPrint('[ScheduleService] Calling API to get playlists...');
      debugPrint(
        '[ScheduleService] Auth code: ${_authCode!.substring(0, 3)}***',
      );
      debugPrint('[ScheduleService] Check auth: $_checkAuth');

      final startTime = DateTime.now();
      _playlists = await _apiService.getPlaylists(
        _authCode!,
        checkAuth: _checkAuth,
      );
      final duration = DateTime.now().difference(startTime);

      debugPrint(
        '[ScheduleService] API returned ${_playlists.length} playlists in ${duration.inMilliseconds}ms',
      );

      // Логируем детали каждого плейлиста
      for (int i = 0; i < _playlists.length; i++) {
        final playlist = _playlists[i];
        debugPrint(
          '[ScheduleService] Playlist $i: ${playlist.name} (ID: ${playlist.id})',
        );
        debugPrint('[ScheduleService] - Tracks: ${playlist.tracks.length}');
        debugPrint(
          '[ScheduleService] - Schedule: ${playlist.startTime} - ${playlist.endTime}',
        );
      }

      debugPrint('[ScheduleService] Caching playlists...');
      await _cacheService.cachePlaylists(_playlists);
      debugPrint('[ScheduleService] Playlists cached successfully');
      debugPrint(
        '[ScheduleService] ===== LOAD PLAYLISTS FROM API COMPLETED =====',
      );

      // В онлайн режиме не проверяем кеш - прогрессивная загрузка начнется автоматически
      debugPrint(
        '[ScheduleService] Online mode - skipping cache check for all playlists',
      );

      debugPrint(
        '[ScheduleService] Loaded ${_playlists.length} playlists from API',
      );

      // ВАЖНО: Пересчитываем события расписания после загрузки новых плейлистов
      _calculateScheduleEvents();

      // Перезапускаем событийный таймер с новыми событиями
      _startEventTimer();

      // После загрузки плейлистов проверяем активный плейлист
      final now = getNowSynced();
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        debugPrint(
          '[ScheduleService] Found active playlist after API load: ${activePlaylist.name}',
        );

        // Устанавливаем активный плейлист
        _currentActivePlaylist = activePlaylist;

        // Проверяем готовность и запускаем загрузку если нужно
        await _checkPlaylistReadiness(activePlaylist);

        // Уведомляем UI об обновлении
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error loading playlists from API: $e');
      // Пробрасываем ошибку вверх для обработки в AppProvider
      rethrow;
    }
  }

  // Загрузка плейлистов из кэша
  Future<void> _loadPlaylistsFromCache() async {
    debugPrint('[ScheduleService] Loading playlists from cache...');
    _playlists = await _cacheService.getCachedPlaylists();
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache',
    );
  }

  /// Запуск таймера проверки плейлистов каждые 3 минуты
  void _startPlaylistCheckTimer() {
    _playlistCheckTimer?.cancel();

    if (_authCode == null) {
      debugPrint(
        '[ScheduleService] No auth code, playlist check timer not started',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] Starting playlist check timer (every 3 minutes)',
    );

    _playlistCheckTimer = Timer.periodic(const Duration(minutes: 3), (timer) {
      _checkAndUpdatePlaylists();
    });
  }

  /// Периодическая проверка и обновление плейлистов
  Future<void> _checkAndUpdatePlaylists() async {
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist check');
      return;
    }

    debugPrint('[ScheduleService] ===== PERIODIC PLAYLIST CHECK STARTED =====');
    debugPrint(
      '[ScheduleService] Current playlists count: ${_playlists.length}',
    );
    debugPrint('[ScheduleService] Auth code: ${_authCode!.substring(0, 3)}***');

    try {
      await _updatePlaylistsFromServer(_authCode!);
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK COMPLETED =====',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Error during playlist check: $e');
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK FAILED =====',
      );
      // При сетевых ошибках продолжаем работать с кешем
      if (e is! UnauthorizedException) {
        debugPrint(
          '[ScheduleService] Network error, continuing with cached playlists',
        );
      }
      // UnauthorizedException уже обработан callback'ом в ApiService
    }
  }

  /// Обновление плейлистов с сервера (для периодической проверки)
  Future<void> _updatePlaylistsFromServer(String code) async {
    try {
      debugPrint('[ScheduleService] Updating playlists from server...');

      // Сохраняем старые данные для сравнения
      final oldPlaylists = List<Playlist>.from(_playlists);
      final oldCurrentPlaylistId = _currentActivePlaylist?.id;

      // Загружаем новые данные с сервера
      final newPlaylists = await _apiService.getPlaylists(
        code,
        checkAuth: true,
      );

      debugPrint(
        '[ScheduleService] Server returned ${newPlaylists.length} playlists',
      );

      // ОБРАБОТКА ПУСТЫХ ПЛЕЙЛИСТОВ
      if (newPlaylists.isEmpty) {
        debugPrint(
          '[ScheduleService] No playlists returned from server - this could be normal (user has no playlists) or due to invalid auth code',
        );

        // Проверяем, были ли плейлисты раньше
        final hadPlaylistsBefore = _playlists.isNotEmpty;

        // Останавливаем воспроизведение
        await _audioService.stop();

        // Очищаем плейлисты
        _playlists = [];
        _currentActivePlaylist = null;

        // Сохраняем пустой кеш
        await _cacheService.cachePlaylists(_playlists);

        // Если раньше были плейлисты, а теперь их нет - это подозрительно
        // Но мы НЕ делаем автоматический logout, так как это может быть нормальная ситуация
        if (hadPlaylistsBefore) {
          debugPrint(
            '[ScheduleService] Previously had playlists, now empty - this might indicate auth code invalidation, but we will not auto-logout to avoid false positives',
          );
          // Просто уведомляем о том, что плейлисты стали пустыми
          // Автоматический logout произойдет только при явной ошибке авторизации (401/403/404 или "Unauthorized" в ответе)
          _notificationController.add('playlists_empty');
        } else {
          // Уведомляем о том, что плейлисты пустые
          _notificationController.add('playlists_empty');
        }

        notifyListeners();
        return;
      }

      // Проверяем изменения
      final hasChanges = _comparePlaylists(oldPlaylists, newPlaylists);

      if (hasChanges) {
        debugPrint(
          '[ScheduleService] Playlists changed, updating cache and downloading new tracks',
        );

        // Обновляем список плейлистов
        _playlists = newPlaylists;

        // Сохраняем в кеш
        await _cacheService.cachePlaylists(_playlists);

        // Докачиваем только НОВЫЕ треки
        await _downloadNewPlaylistTracks(oldPlaylists, newPlaylists);

        // Пересчитываем события расписания
        _calculateScheduleEvents();
        _startEventTimer();

        // Проверяем текущий плейлист
        await _handleCurrentPlaylistChanges(oldCurrentPlaylistId);

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[ScheduleService] Playlists updated successfully');
      } else {
        debugPrint('[ScheduleService] No changes in playlists');
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error updating playlists: $e');
      // Пробрасываем исключения дальше для обработки
      rethrow;
    }
  }

  /// Обработка изменений текущего плейлиста
  Future<void> _handleCurrentPlaylistChanges(int? oldCurrentPlaylistId) async {
    if (oldCurrentPlaylistId == null) return;

    final now = getNowSynced();

    // Ищем старый плейлист в новом списке
    final updatedCurrentPlaylist = _playlists.firstWhere(
      (p) => p.id == oldCurrentPlaylistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    // СЛУЧАЙ 1: Плейлист удален
    if (updatedCurrentPlaylist.id == -1) {
      debugPrint(
        '[ScheduleService] Current playlist was removed, switching to active',
      );

      // Переключаемся на активный по расписанию
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        // Переключение по расписанию
        await _switchToPlaylist(activePlaylist);
      } else {
        debugPrint('[ScheduleService] No active playlist found, stopping');
        await _audioService.stop();
      }
      return;
    }

    // СЛУЧАЙ 2: Плейлист изменился (время работы)
    if (!updatedCurrentPlaylist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Current playlist schedule changed, switching to active',
      );

      // Переключаемся на активный по расписанию
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        // Переключение по расписанию
        await _switchToPlaylist(activePlaylist);
      }
      return;
    }

    // СЛУЧАЙ 3: В плейлисте добавились новые треки
    // Обновляем прогресс и продолжаем воспроизведение
    await _updatePlaylistDownloadProgress(updatedCurrentPlaylist.id);
    debugPrint(
      '[ScheduleService] Current playlist updated, new tracks will be downloaded in background',
    );
  }

  /// Сравнение старых и новых плейлистов
  bool _comparePlaylists(List<Playlist> oldList, List<Playlist> newList) {
    // Если количество изменилось - точно есть изменения
    if (oldList.length != newList.length) {
      debugPrint(
        '[ScheduleService] Playlists count changed: ${oldList.length} -> ${newList.length}',
      );
      return true;
    }

    // Сравниваем каждый плейлист ПО ID
    for (int i = 0; i < newList.length; i++) {
      final newPlaylist = newList[i];

      // Ищем соответствующий плейлист в старом списке
      final oldPlaylist = oldList.firstWhere(
        (p) => p.id == newPlaylist.id,
        orElse: () => Playlist(
          id: -1,
          name: '',
          startTime: '',
          endTime: '',
          days: [],
          startDate: '',
          endDate: '',
          tracks: [],
        ),
      );

      // Если не нашли - это новый плейлист
      if (oldPlaylist.id == -1) {
        debugPrint(
          '[ScheduleService] Found new playlist: ${newPlaylist.name} (ID: ${newPlaylist.id})',
        );
        return true;
      }

      // Сравниваем параметры
      if (oldPlaylist.name != newPlaylist.name ||
          oldPlaylist.startTime != newPlaylist.startTime ||
          oldPlaylist.endTime != newPlaylist.endTime ||
          oldPlaylist.startDate != newPlaylist.startDate ||
          oldPlaylist.endDate != newPlaylist.endDate ||
          !_listsEqual(oldPlaylist.days, newPlaylist.days)) {
        debugPrint(
          '[ScheduleService] Playlist "${newPlaylist.name}" parameters changed',
        );
        return true;
      }

      // Сравниваем количество треков
      if (oldPlaylist.tracks.length != newPlaylist.tracks.length) {
        debugPrint(
          '[ScheduleService] Playlist "${newPlaylist.name}" tracks count changed: ${oldPlaylist.tracks.length} -> ${newPlaylist.tracks.length}',
        );
        return true;
      }

      // Сравниваем ID треков
      for (int j = 0; j < newPlaylist.tracks.length; j++) {
        final oldTrackIds = oldPlaylist.tracks.map((t) => t.id).toList();
        if (!oldTrackIds.contains(newPlaylist.tracks[j].id)) {
          debugPrint(
            '[ScheduleService] Found new track ${newPlaylist.tracks[j].id} in playlist "${newPlaylist.name}"',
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

  /// Докачка только новых треков из плейлистов
  Future<void> _downloadNewPlaylistTracks(
    List<Playlist> oldPlaylists,
    List<Playlist> newPlaylists,
  ) async {
    debugPrint('[ScheduleService] Checking for new tracks to download...');

    // Собираем ID всех старых треков
    final oldTrackIds = <int>{};
    for (final playlist in oldPlaylists) {
      for (final track in playlist.tracks) {
        oldTrackIds.add(track.id);
      }
    }

    // Находим новые треки
    int newTracksCount = 0;
    for (final playlist in newPlaylists) {
      for (final track in playlist.tracks) {
        if (!oldTrackIds.contains(track.id)) {
          newTracksCount++;
          debugPrint(
            '[ScheduleService] Found new track to download: ${track.id} - ${track.title}',
          );

          // Фоновая загрузка отключена - треки загружаются только по требованию
          debugPrint(
            '[ScheduleService] Фоновая загрузка отключена для трека ${track.id}',
          );
        }
      }
    }

    if (newTracksCount == 0) {
      debugPrint('[ScheduleService] No new tracks to download');
    } else {
      debugPrint(
        '[ScheduleService] Added $newTracksCount new tracks to background download queue',
      );
    }
  }

  // Запуск таймера синхронизации (ОТКЛЮЧЕНО - синхронизация только по кнопке)
  void _startSyncTimer() {
    // УБРАНО: Автоматическая синхронизация каждые 10 минут
    // Теперь синхронизация происходит только при нажатии кнопки "Обновить"
    _syncTimer?.cancel();
    debugPrint(
      '[ScheduleService] Sync timer disabled - sync only on user request',
    );
  }

  // Проверка и переключение плейлиста
  void _checkAndSwitchPlaylist() {
    // Не переключаем автоматически во время инициализации
    if (_isInitializing) {
      debugPrint(
        '[ScheduleService] Skipping automatic playlist switch - still initializing',
      );
      return;
    }

    // Убрана проверка пользовательского выбора - плейлисты переключаются только по расписанию

    // Не переключаем если плеер играет
    if (_audioService.playing) {
      debugPrint(
        '[ScheduleService] Skipping automatic playlist switch - player is playing',
      );
      return;
    }

    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != null &&
        _currentActivePlaylist?.id != activePlaylist.id) {
      debugPrint(
        '[ScheduleService] Switching to scheduled playlist: ${activePlaylist.name}',
      );
      _switchToPlaylist(activePlaylist);
    }
  }

  // Переключение на плейлист с fade-in эффектом
  Future<void> _switchToPlaylistWithFade(Playlist? playlist) async {
    debugPrint(
      '[ScheduleService] _switchToPlaylistWithFade called for: ${playlist?.name}',
    );

    // Переключение по расписанию

    if (playlist != null) {
      // Проверяем готовность плейлиста
      await _checkPlaylistReadiness(playlist);

      final isReady = isPlaylistReadyToPlay(playlist.id);
      final downloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Playlist readiness: $isReady, downloaded: $downloadedCount',
      );

      if (isReady) {
        // Плейлист готов - устанавливаем и начинаем воспроизведение с fade-in
        debugPrint(
          '[ScheduleService] Playlist ready, setting in audio service with fade-in',
        );
        await _audioService.setPlaylist(playlist);

        // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
        if (_currentActivePlaylist?.id != playlist.id) {
          _currentActivePlaylist = playlist;
          debugPrint(
            '[ScheduleService] Active playlist updated to: ${playlist.name}',
          );
          // Уведомляем UI об изменении активного плейлиста
          notifyListeners();
        }

        // Запускаем fade-in эффект
        await _audioService.playWithFadeIn();
      } else {
        // Проверяем офлайн режим
        final connectivityResult = await Connectivity().checkConnectivity();

        if (connectivityResult.contains(ConnectivityResult.none)) {
          // Офлайн режим - проверяем кеш
          debugPrint('[ScheduleService] Offline mode, checking cache');

          if (downloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение с fade-in
            debugPrint(
              '[ScheduleService] Found cached tracks, starting playback with fade-in',
            );
            await _audioService.setPlaylist(playlist);

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            await _audioService.playWithFadeIn();
          } else {
            // Нет скачанных треков - показываем ошибку
            debugPrint('[ScheduleService] No cached tracks available');
            _notificationController.add('no_cached_tracks');
          }
        } else {
          // Есть интернет - начинаем прогрессивное скачивание
          debugPrint('[ScheduleService] Starting progressive download');
          await startProgressiveDownload(playlist);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение с fade-in
          if (downloadedCount > 0) {
            debugPrint(
              '[ScheduleService] Starting playback with available tracks and fade-in',
            );
            await _audioService.setPlaylist(playlist);

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            await _audioService.playWithFadeIn();
          }
        }
      }
    } else {
      debugPrint('[ScheduleService] No playlist, pausing audio');
      _audioService.pause();
    }
  }

  // Переключение на плейлист
  Future<void> _switchToPlaylist(Playlist? playlist) async {
    debugPrint(
      '[ScheduleService] _switchToPlaylist called for: ${playlist?.name}',
    );

    // Приостанавливаем текущую загрузку
    if (_currentDownloadingPlaylist != null) {
      debugPrint(
        '[ScheduleService] Pausing current download: ${_currentDownloadingPlaylist!.name}',
      );
      pauseDownload();
    }

    // Обновляем активный плейлист только если он отличается
    if (_currentActivePlaylist?.id != playlist?.id) {
      _currentActivePlaylist = playlist;
    }

    if (playlist != null) {
      debugPrint('[ScheduleService] Switching to playlist: ${playlist.name}');

      // Проверяем готовность плейлиста
      await _checkPlaylistReadiness(playlist);

      final isReady = isPlaylistReadyToPlay(playlist.id);
      final downloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Playlist readiness: $isReady, downloaded: $downloadedCount',
      );

      if (isReady) {
        // Плейлист готов - устанавливаем и начинаем воспроизведение
        debugPrint(
          '[ScheduleService] Playlist ready, setting in audio service',
        );
        await _audioService.setPlaylist(playlist);

        // Запускаем воспроизведение при переключении по расписанию
        await _audioService.play();
      } else {
        // Плейлист не готов - проверяем офлайн режим
        final connectivityResult = await Connectivity().checkConnectivity();

        if (connectivityResult.contains(ConnectivityResult.none)) {
          // Офлайн режим - проверяем кеш
          debugPrint('[ScheduleService] Offline mode, checking cache');

          if (downloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение
            debugPrint(
              '[ScheduleService] Found cached tracks, setting playlist',
            );
            await _audioService.setPlaylist(playlist);

            // Запускаем воспроизведение при переключении по расписанию
            await _audioService.play();
          } else {
            // Нет скачанных треков - показываем ошибку
            debugPrint('[ScheduleService] No cached tracks available');
            _notificationController.add('no_cached_tracks');
          }
        } else {
          // Есть интернет - начинаем прогрессивное скачивание
          debugPrint('[ScheduleService] Starting progressive download');
          await startProgressiveDownload(playlist);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение
          if (downloadedCount > 0) {
            debugPrint(
              '[ScheduleService] Starting playback with available tracks',
            );
            await _audioService.setPlaylist(playlist);
            await _audioService.play();
          }
        }
      }
    } else {
      debugPrint('[ScheduleService] No playlist, pausing audio');
      _audioService.pause();
    }

    notifyListeners();
  }

  // Проверка и обновление прогресса скачивания плейлиста (только в офлайн режиме)
  Future<void> _updatePlaylistDownloadProgress(int playlistId) async {
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    if (playlist.id == -1) return;

    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    final isOffline = connectivityResult.contains(ConnectivityResult.none);

    debugPrint(
      '[ScheduleService] Checking playlist progress - offline: $isOffline',
    );

    // В онлайн режиме пересчитываем счетчик на основе реально скачанных треков
    if (!isOffline) {
      debugPrint(
        '[ScheduleService] Online mode - recalculating count from actual tracks',
      );

      int downloadedCount = 0;
      List<Track> updatedTracks = [];

      for (final track in playlist.tracks) {
        // Проверяем, есть ли локальный файл
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          final file = File(track.localPath!);
          if (await file.exists() && await file.length() > 0) {
            downloadedCount++;
            updatedTracks.add(track);
            continue;
          }
        }

        // Если локального файла нет, проверяем кеш
        CachedTrack? cachedTrack;
        try {
          cachedTrack = await _cacheService.loadCachedTrack(track.id);
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error loading cached track ${track.id}: $e',
          );
        }

        if (cachedTrack != null && await cachedTrack.hasAudio()) {
          downloadedCount++;
          // Обновляем локальный путь в треке
          final updatedTrack = Track(
            id: track.id,
            title: track.title,
            artist: track.artist,
            url: track.url,
            localPath: cachedTrack.audioPath,
            coverUrl: track.coverUrl,
            localCoverPath: cachedTrack.coverPath,
            duration: track.duration,
          );
          updatedTracks.add(updatedTrack);
        } else {
          updatedTracks.add(track);
        }
      }

      // Обновляем треки в плейлисте
      final playlistIndex = _playlists.indexWhere((p) => p.id == playlistId);
      if (playlistIndex != -1) {
        _playlists[playlistIndex] = Playlist(
          id: playlist.id,
          name: playlist.name,
          startTime: playlist.startTime,
          endTime: playlist.endTime,
          days: playlist.days,
          startDate: playlist.startDate,
          endDate: playlist.endDate,
          tracks: updatedTracks,
        );
      }

      // Обновляем счетчик скачанных треков
      _playlistDownloadedCount[playlistId] = downloadedCount;

      debugPrint(
        '[ScheduleService] Recalculated downloaded count: $downloadedCount/${playlist.tracks.length}',
      );

      // Уведомляем об обновлении прогресса
      _downloadProgressController.add(Map.from(_playlistDownloadedCount));
      notifyListeners();
      return;
    }

    int downloadedCount = 0;
    List<Track> updatedTracks = [];

    for (final track in playlist.tracks) {
      // Проверяем кешированный трек в новой системе
      CachedTrack? cachedTrack;
      try {
        cachedTrack = await _cacheService.loadCachedTrack(track.id);
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error loading cached track ${track.id}: $e',
        );
      }

      String? localPath;
      String? localCoverPath;

      if (cachedTrack != null) {
        debugPrint(
          '[ScheduleService] Found cached track ${track.id}: ${cachedTrack.title}',
        );
        // Используем данные из кешированного трека
        if (await cachedTrack.hasAudio()) {
          localPath = cachedTrack.audioPath;
          downloadedCount++;
          debugPrint('[ScheduleService] Cached audio path: $localPath');
        }
        if (await cachedTrack.hasCover()) {
          localCoverPath = cachedTrack.coverPath;
          debugPrint('[ScheduleService] Cached cover path: $localCoverPath');
        }
      } else {
        debugPrint('[ScheduleService] No cached track found for ${track.id}');
        // Fallback к старой системе для совместимости
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          final file = File(track.localPath!);
          if (await file.exists() && await file.length() > 0) {
            localPath = track.localPath;
            downloadedCount++;
          }
        }

        // Если нет локального пути, пытаемся найти файл по стандартному пути
        if (localPath == null) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final filePath = join(dir.path, 'audio_cache', '${track.id}.mp3');
            final file = File(filePath);

            if (await file.exists() && await file.length() > 0) {
              localPath = filePath;
              downloadedCount++;
            }
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error checking file for track ${track.id}: $e',
            );
          }
        }

        // Проверяем, есть ли локальная обложка
        localCoverPath = track.localCoverPath;
        if (localCoverPath == null || localCoverPath.isEmpty) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final coverPath = join(dir.path, 'cover_cache', '${track.id}.jpg');
            final coverFile = File(coverPath);
            if (await coverFile.exists()) {
              localCoverPath = coverPath;
            }
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error checking cover for track ${track.id}: $e',
            );
          }
        }
      }

      // Создаем обновленный трек с правильным локальным путем И обложкой
      final updatedTrack = Track(
        id: track.id,
        title: track.title,
        artist: track.artist,
        url: track.url,
        localPath: localPath,
        coverUrl: track.coverUrl,
        localCoverPath: localCoverPath,
        duration: track.duration,
      );

      updatedTracks.add(updatedTrack);
    }

    // Обновляем треки в плейлисте
    final playlistIndex = _playlists.indexWhere((p) => p.id == playlistId);
    if (playlistIndex != -1) {
      _playlists[playlistIndex] = Playlist(
        id: playlist.id,
        name: playlist.name,
        startTime: playlist.startTime,
        endTime: playlist.endTime,
        days: playlist.days,
        startDate: playlist.startDate,
        endDate: playlist.endDate,
        tracks: updatedTracks,
      );
    }

    // Обновляем счетчик скачанных треков
    _playlistDownloadedCount[playlistId] = downloadedCount;

    // Уведомляем об обновлении прогресса
    _downloadProgressController.add(Map.from(_playlistDownloadedCount));

    // Проверяем готовность к воспроизведению (минимум 2 трека)
    final isReady = downloadedCount >= 2;
    final wasReady = _playlistReadyToPlay[playlistId] ?? false;
    _playlistReadyToPlay[playlistId] = isReady;

    // Если плейлист стал готовым, уведомляем об этом
    if (isReady && !wasReady) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} became ready with $downloadedCount tracks',
      );
      _notificationController.add('playlist_ready');
    }

    debugPrint(
      '[ScheduleService] Updated progress for playlist ${playlist.name}: $downloadedCount/${playlist.tracks.length}',
    );
  }

  // Проверка готовности плейлиста к воспроизведению
  Future<void> _checkPlaylistReadiness(Playlist playlist) async {
    // Сбрасываем флаг готовности при проверке
    _playlistReadyToPlay[playlist.id] = false;
    debugPrint(
      '[ScheduleService] Reset playlist readiness flag for ${playlist.name}',
    );

    // В онлайн режиме не проверяем кеш - начинаем загрузку с сервера
    debugPrint(
      '[ScheduleService] Checking playlist readiness - starting from server',
    );

    // Проверяем, полностью ли загружен плейлист
    final isFullyDownloaded = await isPlaylistFullyDownloaded(playlist);

    if (isFullyDownloaded) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is fully downloaded',
      );
      // Помечаем как готовый к воспроизведению
      _playlistReadyToPlay[playlist.id] = true;
      notifyListeners();

      // Уведомляем что плейлист готов
      _notificationController.add('playlist_ready');

      // Устанавливаем плейлист в аудиосервис если это активный плейлист
      if (_currentActivePlaylist?.id == playlist.id) {
        await _audioService.setPlaylist(playlist);
      }

      // Инициализируем рекламу после готовности плеера
      initializeCommercialsIfReady();
    } else {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} needs progressive download',
      );

      // Проверяем, готов ли плейлист к воспроизведению (минимум 2 трека)
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= 2) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} is ready to play (has $downloadedCount tracks)',
        );
        // Помечаем как готовый к воспроизведению
        _playlistReadyToPlay[playlist.id] = true;
        notifyListeners();

        // Уведомляем что плейлист готов
        _notificationController.add('playlist_ready');

        // Устанавливаем плейлист в аудиосервис если это активный плейлист
        if (_currentActivePlaylist?.id == playlist.id) {
          await _audioService.setPlaylist(playlist);
        }

        // Инициализируем рекламу после готовности плеера
        initializeCommercialsIfReady();

        // Вызываем callback для AppProvider о готовности с 2 треками
        // ВАЖНО: вызываем всегда, не только для активного плейлиста
        onPlaylistReadyWithTwoTracks?.call();
      } else {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} needs more tracks (has $downloadedCount tracks)',
        );
        // Помечаем как не готовый к воспроизведению
        _playlistReadyToPlay[playlist.id] = false;
        notifyListeners();

        // Запускаем прогрессивную загрузку только для активного плейлиста
        if (_currentActivePlaylist?.id == playlist.id) {
          debugPrint(
            '[ScheduleService] Starting progressive download for active playlist ${playlist.name}',
          );
          await startProgressiveDownload(playlist);
        } else {
          debugPrint(
            '[ScheduleService] Skipping progressive download for ${playlist.name} - not active',
          );
        }
      }
    }
  }

  // Синхронизация плейлистов
  Future<void> _syncPlaylists() async {
    if (_authCode == null) return;

    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) return;

    try {
      // Загружаем новые плейлисты с сервера
      await _loadPlaylistsFromApi();

      // УБРАНО: Автоматическое переключение плейлистов при синхронизации
      // Синхронизация теперь только обновляет данные, но не переключает плейлисты
      debugPrint(
        '[ScheduleService] Playlists synced, but not switching automatically',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Ошибка синхронизации: $e');
      // Ошибка синхронизации - продолжаем работать с кэшем
    }
  }

  // Получение активного плейлиста для текущего времени
  Playlist? getActivePlaylistForTime(DateTime time) {
    for (final playlist in _playlists) {
      if (playlist.isActiveAt(time)) {
        return playlist;
      }
    }
    return null;
  }

  // Получение следующего плейлиста
  Playlist? getNextPlaylist() {
    final now = getNowSynced();
    final currentMinutes = now.hour * 60 + now.minute;

    // Сортируем плейлисты по времени начала
    final sortedPlaylists = List<Playlist>.from(_playlists)
      ..sort(
        (a, b) =>
            _timeToMinutes(a.startTime).compareTo(_timeToMinutes(b.startTime)),
      );

    // Ищем следующий плейлист
    for (Playlist playlist in sortedPlaylists) {
      final playlistStartMinutes = _timeToMinutes(playlist.startTime);
      if (playlistStartMinutes > currentMinutes) {
        return playlist;
      }
    }

    // Если нет следующего сегодня, возвращаем первый завтра
    return sortedPlaylists.isNotEmpty ? sortedPlaylists.first : null;
  }

  // Очистка ресурсов
  @override
  void dispose() {
    _isDisposed = true;
    _isDownloading = false;
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel(); // Отменяем таймер проверки плейлистов
    _downloadProgressController.close();
    _notificationController.close();
    _audioService.dispose();
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  // Принудительная синхронизация с очисткой кеша (для полного обновления)
  Future<void> forceSync() async {
    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      return;
    }

    // Очищаем кеш плейлистов для принудительной загрузки из API
    await _cacheService.clearCache();

    // Очищаем текущие плейлисты
    _playlists = [];
    notifyListeners();

    await _syncPlaylists();
  }

  // Обновление данных с API без очистки кеша (для кнопки "Обновить")
  Future<void> refreshData() async {
    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[ScheduleService] No internet connection, skipping refresh');
      return;
    }

    debugPrint('[ScheduleService] ===== REFRESH DATA STARTED =====');
    debugPrint(
      '[ScheduleService] Refreshing data from API without clearing cache...',
    );
    debugPrint(
      '[ScheduleService] Current playlists count: ${_playlists.length}',
    );

    try {
      // Сохраняем старые плейлисты для сравнения
      final oldPlaylists = List<Playlist>.from(_playlists);
      final oldPlaylistsCount = oldPlaylists.length;

      debugPrint('[ScheduleService] Old playlists count: $oldPlaylistsCount');

      // Загружаем свежие данные с API
      debugPrint('[ScheduleService] Calling _loadPlaylistsFromApi...');
      await _loadPlaylistsFromApi();

      final newPlaylistsCount = _playlists.length;
      debugPrint('[ScheduleService] New playlists count: $newPlaylistsCount');

      // Проверяем, изменились ли плейлисты
      final hasChanges = _comparePlaylists(oldPlaylists, _playlists);
      debugPrint('[ScheduleService] Playlists changed: $hasChanges');

      if (hasChanges) {
        debugPrint('[ScheduleService] Playlists were updated from server');
      } else {
        debugPrint('[ScheduleService] No changes detected in playlists');
      }

      // ВАЖНО: Пересчитываем события расписания после обновления
      debugPrint('[ScheduleService] Recalculating schedule events...');
      _calculateScheduleEvents();

      // Перезапускаем событийный таймер с новыми событиями
      debugPrint('[ScheduleService] Restarting event timer...');
      _startEventTimer();

      debugPrint('[ScheduleService] ===== REFRESH DATA COMPLETED =====');
    } catch (e) {
      debugPrint('[ScheduleService] Error refreshing data: $e');
      debugPrint('[ScheduleService] ===== REFRESH DATA FAILED =====');
      // Пробрасываем ошибку вверх для обработки в AppProvider
      rethrow;
    }
  }

  // Проверка авторизации
  bool get isAuthenticated => _authCode != null;

  Future<void> authorize(String code) async {
    if (_isDisposed) return;

    _authCode = code;
    await _loadPlaylistsFromApi();

    // Начинаем прогрессивную загрузку активного плейлиста
    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != null) {
      await startProgressiveDownload(activePlaylist);

      // Устанавливаем плейлист в аудиосервис
      await _audioService.setPlaylist(activePlaylist);

      // Начинаем воспроизведение
      await _audioService.play();
    }

    notifyListeners();
  }

  void logout() {
    debugPrint('[ScheduleService] Logout called - stopping all processes');

    _isDisposed = true;
    _isDownloading = false;
    _isDownloadPaused = true;
    _authCode = null;
    _playlists = [];
    _currentActivePlaylist = null;
    _currentDownloadingPlaylist = null;
    _currentDownloadingTrackIndex = 0;

    // Очищаем все данные
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();

    // Останавливаем все таймеры
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel();

    // Отменяем подписку на connectivity
    _connectivitySubscription?.cancel();

    // Останавливаем аудиосервис
    audioService.stop();

    // Останавливаем CommercialService
    if (_commercialService != null) {
      debugPrint('[ScheduleService] Stopping CommercialService...');
      _commercialService!.clearCache();
      _commercialsInitialized = false;
    }

    // Закрываем контроллеры
    _downloadProgressController.close();
    _notificationController.close();

    debugPrint('[ScheduleService] All processes stopped, logout completed');
    notifyListeners();
  }

  Future<void> loadFromCache() async {
    debugPrint('[ScheduleService] loadFromCache called');
    _playlists = await _cacheService.getCachedPlaylists();
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache',
    );

    // Устанавливаем активный плейлист по расписанию
    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != null) {
      _currentActivePlaylist = activePlaylist;
      debugPrint(
        '[ScheduleService] Set active playlist from cache: ${activePlaylist.name}',
      );

      // Проверяем готовность активного плейлиста
      await _checkPlaylistReadiness(activePlaylist);
    }

    notifyListeners();
  }

  /// Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) async {
    if (playlist.tracks.isEmpty) return true;

    int downloadedCount = 0;
    for (final track in playlist.tracks) {
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        // Проверяем, что файл действительно существует
        final file = File(track.localPath!);
        if (await file.exists() && await file.length() > 0) {
          downloadedCount++;
        }
      }
    }

    return downloadedCount == playlist.tracks.length;
  }

  /// Возвращает только полностью скачанные плейлисты
  Future<List<Playlist>> getFullyDownloadedPlaylists() async {
    List<Playlist> result = [];
    for (final playlist in _playlists) {
      if (await isPlaylistFullyDownloaded(playlist)) {
        result.add(playlist);
      }
    }
    return result;
  }

  Future<void> syncNtpTime() async {
    try {
      final ntpTime = await NTP.now();
      _serverTimeDelta = ntpTime.difference(DateTime.now());
      debugPrint('[NTP] Server time: $ntpTime, delta: $_serverTimeDelta');

      // Логируем информацию о часовых поясах
      TimezoneService.logTimezoneInfo();
    } catch (e) {
      debugPrint('[NTP] Error syncing time: $e');
      _serverTimeDelta = null;
    }
  }

  DateTime getNowSynced() {
    // Если NTP синхронизация не удалась, используем TimezoneService
    if (_serverTimeDelta == null) {
      debugPrint('[ScheduleService] Using TimezoneService for time sync');
      return TimezoneService.getServerTime();
    }

    // Используем NTP синхронизированное время
    final ntpTime = DateTime.now().add(_serverTimeDelta!);
    debugPrint('[ScheduleService] Using NTP synced time: $ntpTime');
    return ntpTime;
  }

  // Новая логика прогрессивной загрузки
  Future<void> startProgressiveDownload(Playlist playlist) async {
    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot start download - service is disposed',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] startProgressiveDownload called for ${playlist.name}',
    );

    // Сбрасываем флаг готовности плейлиста при начале новой загрузки
    _playlistReadyToPlay[playlist.id] = false;
    debugPrint(
      '[ScheduleService] Reset playlist readiness flag for ${playlist.name}',
    );

    // Проверяем интернет перед началом загрузки
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint(
        '[ScheduleService] No internet connection, cannot start download',
      );
      _notificationController.add('internet_lost');
      return;
    }

    debugPrint(
      '[ScheduleService] Начинаем прогрессивную загрузку для ${playlist.name}',
    );

    // В онлайн режиме не проверяем кеш - начинаем загрузку с сервера
    debugPrint('[ScheduleService] Starting progressive download from server');

    // Рандомизируем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    _currentDownloadingPlaylist = playlist;
    _currentDownloadingTrackIndex = 0;
    _isDownloading = true;
    _isDownloadPaused = false;

    // Уведомляем AppProvider о начале загрузки
    onDownloadStarted?.call();

    notifyListeners();

    // Если плейлист еще не готов, скачиваем первые 2 трека
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    debugPrint('[ScheduleService] Current downloaded count: $downloadedCount');

    if (downloadedCount < 2) {
      debugPrint(
        '[ScheduleService] Need to download ${2 - downloadedCount} more tracks',
      );
      // Скачиваем недостающие треки
      for (int i = 0; i < 2 - downloadedCount; i++) {
        if (_currentDownloadingTrackIndex < shuffledTracks.length) {
          await _downloadNextTrack(playlist.id);
        }
      }
    } else {
      debugPrint(
        '[ScheduleService] Playlist already has enough tracks to start',
      );

      // Устанавливаем флаг готовности, так как плейлист уже готов
      _playlistReadyToPlay[playlist.id] = true;
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is ready with $downloadedCount tracks',
      );

      // Уведомляем что плейлист готов
      debugPrint('[ScheduleService] Adding playlist_ready notification');

      // Проверяем, не закрыт ли контроллер
      if (_notificationController.isClosed) {
        debugPrint(
          '[ScheduleService] _notificationController is closed, skipping notification',
        );
      } else {
        try {
          _notificationController.add('playlist_ready');
          debugPrint(
            '[ScheduleService] playlist_ready notification added successfully',
          );
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error adding playlist_ready notification: $e',
          );
        }
      }

      // Вызываем callback для AppProvider о готовности с 2 треками
      // ВАЖНО: вызываем всегда когда плейлист готов
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback',
      );

      // Проверяем, что сервис не закрыт
      if (_isDisposed) {
        debugPrint(
          '[ScheduleService] Service disposed, skipping onPlaylistReadyWithTwoTracks callback',
        );
        return;
      }

      // Проверяем, что callback не равен null
      if (onPlaylistReadyWithTwoTracks == null) {
        debugPrint(
          '[ScheduleService] onPlaylistReadyWithTwoTracks callback is null, skipping',
        );
        return;
      }

      try {
        debugPrint(
          '[ScheduleService] About to call onPlaylistReadyWithTwoTracks callback',
        );
        onPlaylistReadyWithTwoTracks?.call();
        debugPrint(
          '[ScheduleService] onPlaylistReadyWithTwoTracks callback called successfully',
        );
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error calling onPlaylistReadyWithTwoTracks: $e',
        );
      }

      notifyListeners();
    }
  }

  // Скачивание следующего трека
  Future<void> _downloadNextTrack(int playlistId) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    // Проверяем, что загрузка действительно для этого плейлиста
    if (_currentDownloadingPlaylist?.id != playlistId) {
      debugPrint('[ScheduleService] Download playlist mismatch, skipping');
      return;
    }

    final shuffledTracks = _playlistShuffledTracks[playlistId];
    if (shuffledTracks == null ||
        _currentDownloadingTrackIndex >= shuffledTracks.length) {
      debugPrint('[ScheduleService] Все треки плейлиста $playlistId скачаны');
      _isDownloading = false;
      _currentDownloadingPlaylist = null;
      notifyListeners();
      return;
    }

    final track = shuffledTracks[_currentDownloadingTrackIndex];

    // Проверяем, не скачан ли уже трек
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      final file = File(track.localPath!);
      if (await file.exists() && await file.length() > 0) {
        debugPrint('[ScheduleService] Трек ${track.title} уже скачан');
        _currentDownloadingTrackIndex++;
        // Не увеличиваем счетчик, так как трек уже был учтен
        // Но обновляем прогресс для корректного отображения
        await _updatePlaylistDownloadProgress(playlistId);
        notifyListeners();
        return;
      }
    }

    debugPrint(
      '[ScheduleService] Скачиваем трек ${_currentDownloadingTrackIndex + 1}/${shuffledTracks.length}: ${track.title}',
    );
    debugPrint(
      '[ScheduleService] Current downloaded count before download: ${_playlistDownloadedCount[playlistId] ?? 0}',
    );

    // Скачиваем трек по требованию (новая логика)
    CachedTrack? cachedTrack;
    try {
      cachedTrack = await _cacheService.downloadSingleTrack(track);

      if (cachedTrack != null && await cachedTrack.hasAudio()) {
        debugPrint(
          '[ScheduleService] Трек ${track.title} успешно скачан по требованию',
        );
      } else {
        debugPrint(
          '[ScheduleService] Не удалось скачать трек ${track.title} по требованию',
        );
        cachedTrack = null;
      }
    } catch (e) {
      debugPrint(
        '[ScheduleService] Ошибка скачивания трека ${track.title} по требованию: $e',
      );
      cachedTrack = null;
    }

    if (cachedTrack == null) {
      debugPrint(
        '[ScheduleService] Не удалось скачать трек ${track.title}, переходим к следующему',
      );
    } else {
      // Увеличиваем счетчик только при успешном скачивании
      _playlistDownloadedCount[playlistId] =
          (_playlistDownloadedCount[playlistId] ?? 0) + 1;
      debugPrint(
        '[ScheduleService] Successfully downloaded track, new count: ${_playlistDownloadedCount[playlistId]}',
      );
    }

    _currentDownloadingTrackIndex++;
    debugPrint(
      '[ScheduleService] Moving to next track index: $_currentDownloadingTrackIndex',
    );

    // Обновляем плейлист с новыми локальными путями
    await _updatePlaylistDownloadProgress(playlistId);

    // Уведомляем об обновлении прогресса
    _downloadProgressController.add(Map.from(_playlistDownloadedCount));

    notifyListeners();

    // Проверяем готовность плейлиста после скачивания трека
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    if (playlist.id != -1) {
      final downloadedCount = _playlistDownloadedCount[playlistId] ?? 0;

      // Проверяем готовность плейлиста (минимум 2 трека)
      final isReady = downloadedCount >= 2;

      if (isReady) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} is ready with $downloadedCount tracks',
        );
        _playlistReadyToPlay[playlistId] = true;

        // Устанавливаем плейлист в аудиосервис если это активный плейлист
        if (_currentActivePlaylist?.id == playlistId) {
          await _audioService.setPlaylist(playlist);
        }

        // Инициализируем рекламу после готовности плеера
        initializeCommercialsIfReady();

        // Уведомляем что плейлист готов
        _notificationController.add('playlist_ready');

        // Вызываем callback для AppProvider о готовности с 2 треками
        // ВАЖНО: вызываем всегда когда плейлист готов, не только при изменении состояния
        debugPrint(
          '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback',
        );

        // Проверяем, что сервис не закрыт
        if (_isDisposed) {
          debugPrint(
            '[ScheduleService] Service disposed, skipping onPlaylistReadyWithTwoTracks callback',
          );
          return;
        }

        try {
          onPlaylistReadyWithTwoTracks?.call();
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error calling onPlaylistReadyWithTwoTracks: $e',
          );
        }

        notifyListeners();
      }
    }
  }

  // Приостановка загрузки
  void pauseDownload() {
    _isDownloadPaused = true;
    debugPrint('[ScheduleService] Загрузка приостановлена');
  }

  // Возобновление загрузки
  void resumeDownload() {
    _isDownloadPaused = false;
    debugPrint('[ScheduleService] Загрузка возобновлена');
  }

  // Обработка начала воспроизведения трека
  Future<void> onTrackStarted(int trackId) async {
    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot process track started - service is disposed',
      );
      return;
    }

    debugPrint('[ScheduleService] Track started: $trackId');

    // Находим плейлист, к которому принадлежит трек
    Playlist? playlist;
    for (final p in _playlists) {
      if (p.tracks.any((track) => track.id == trackId)) {
        playlist = p;
        break;
      }
    }

    if (playlist == null) {
      debugPrint('[ScheduleService] Playlist not found for track $trackId');
      return;
    }

    debugPrint('[ScheduleService] Track started for playlist ${playlist.name}');

    // Проверяем, не запущена ли уже загрузка для этого плейлиста
    if (_isDownloading && _currentDownloadingPlaylist?.id == playlist.id) {
      debugPrint(
        '[ScheduleService] Download already in progress for this playlist',
      );
      return;
    }

    // ВАЖНО: Обновляем счетчик скачанных треков при начале воспроизведения
    // Это нужно для корректного отображения прогресса
    await _updatePlaylistDownloadProgress(playlist.id);

    // Уведомляем об обновлении прогресса
    _downloadProgressController.add(Map.from(_playlistDownloadedCount));

    // Получаем актуальный счетчик после обновления
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    final totalCount = playlist.tracks.length;

    debugPrint('[ScheduleService] Downloaded: $downloadedCount/$totalCount');

    // Если еще не все треки скачаны, загружаем ТОЛЬКО 1 следующий трек
    if (downloadedCount < totalCount) {
      // Проверяем, что это активный плейлист
      if (_currentActivePlaylist?.id == playlist.id) {
        debugPrint(
          '[ScheduleService] Starting progressive download for 1 track in active playlist',
        );

        // Устанавливаем текущий загружаемый плейлист
        _currentDownloadingPlaylist = playlist;
        _isDownloading = true;
        _isDownloadPaused = false;

        // Уведомляем AppProvider о начале загрузки
        onDownloadStarted?.call();

        // Скачиваем ТОЛЬКО 1 следующий трек
        await _downloadNextTrack(playlist.id);

        // Останавливаем загрузку после скачивания одного трека
        _isDownloading = false;
        _currentDownloadingPlaylist = null;

        debugPrint(
          '[ScheduleService] Progressive download completed for 1 track',
        );
        notifyListeners();
      } else {
        debugPrint(
          '[ScheduleService] Skipping progressive download - not active playlist',
        );
      }
    } else {
      debugPrint(
        '[ScheduleService] All tracks downloaded (${downloadedCount}/${totalCount})',
      );
      _isDownloading = false;
      _currentDownloadingPlaylist = null;
      notifyListeners();
    }
  }

  // Публичный метод для проверки готовности плейлиста
  Future<void> checkPlaylistReadiness(Playlist playlist) async {
    await _checkPlaylistReadiness(playlist);
  }

  // Методы switchToPlaylist и resetUserSelection удалены - плейлисты переключаются только по расписанию

  // Завершение инициализации - теперь можно переключать плейлисты автоматически
  void finishInitialization() {
    debugPrint(
      '[ScheduleService] Finishing initialization - enabling automatic playlist switching',
    );
    _isInitializing = false;
    // Теперь можно проверить и переключиться на активный плейлист
    _checkAndSwitchPlaylist();
  }

  // Убираем метод clearCacheAndSync - он больше не нужен
  // Future<void> clearCacheAndSync() async { ... }
}
