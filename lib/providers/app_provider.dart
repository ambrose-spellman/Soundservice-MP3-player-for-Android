import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/schedule_service.dart';
import '../services/api_service.dart';
import '../services/blacklist_service.dart';
import '../services/commercial_service.dart';
import '../models/playlist.dart';
import 'package:just_audio/just_audio.dart';
import 'dart:io'; // Added for File
import 'dart:async'; // Added for Timer
import 'package:connectivity_plus/connectivity_plus.dart';

class AppProvider extends ChangeNotifier {
  final CommercialService _commercialService = CommercialService();
  late final ScheduleService _scheduleService;
  final BlacklistService _blacklistService = BlacklistService();
  // final BackgroundAudioHandler _backgroundHandler = BackgroundAudioHandler();  // Удалено
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;
  String? _authCode;
  bool _isLoading = false; // Только для ожидания загрузки первых треков
  bool _isAuthorized = false; // Состояние авторизации
  String? _errorMessage;

  // Флаг для отслеживания пользовательского выбора
  // Удален флаг _isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  // Новые флаги для разных состояний загрузки
  bool _isInitialLoading = true; // Первоначальная загрузка (splash screen)
  bool _isApiLoading = false; // Загрузка с API
  bool _isSkeletonLoading = false; // Фиксированный скелетон на 5 секунд
  bool _isPlaylistSwitching = false; // Переключение плейлистов
  bool _isRefreshingPlaylists = false; // Обновление плейлистов (шторка)
  bool _isAddingToBlacklist = false; // Добавление в черный список
  bool _hasEmptyPlaylists = false; // Флаг для пустых плейлистов
  bool _hasNoActivePlaylists =
      false; // Флаг для отсутствия активных плейлистов по расписанию
  bool _isWaitingForServerResponse =
      false; // Ожидание ответа от сервера (splash screen)

  // Переменные для отслеживания времени показа экранов
  DateTime? _splashStartTime;
  DateTime? _skeletonStartTime;

  // Таймер для скелетона и ожидания загрузки треков
  Timer? _skeletonTimer;
  Timer? _switchingTimer;
  Timer? _trackLoadingTimer; // Таймер ожидания загрузки 2 треков

  AppProvider() {
    debugPrint('[AppProvider] 🏗️ AppProvider CONSTRUCTOR CALLED');

    // Инициализируем ScheduleService
    _scheduleService = ScheduleService();

    // Настраиваем централизованную обработку UnauthorizedException
    _setupUnauthorizedHandler();

    // Подписываемся на изменения в ScheduleService
    _scheduleService.addListener(_onScheduleServiceChanged);
    // Подписываемся на изменения в BlacklistService
    _blacklistService.addListener(_onBlacklistServiceChanged);
    // Подписываемся на изменения в CommercialService
    _commercialService.addListener(_onCommercialServiceChanged);

    // Подписываемся на уведомления
    _scheduleService.notificationStream.listen(_onNotificationReceived);

    // Устанавливаем сервис черного списка в аудиосервис
    _scheduleService.audioService.setBlacklistService(_blacklistService);

    // Устанавливаем связь между ScheduleService и CommercialService
    _scheduleService.setCommercialService(_commercialService);
    debugPrint('[AppProvider] CommercialService wired into ScheduleService');

    // Устанавливаем сервис кеша в аудиосервис
    _scheduleService.audioService.setCacheService(
      _scheduleService.cacheService,
    );

    // Устанавливаем фоновый обработчик (удалено)
    // _scheduleService.audioService.setBackgroundHandler(_backgroundHandler);

    // Устанавливаем callback для обработки ситуации когда все треки заблокированы
    _scheduleService.audioService.onAllTracksBlacklisted =
        _onAllTracksBlacklisted;

    // Устанавливаем callback для получения оригинального плейлиста
    _scheduleService.audioService.onGetOriginalPlaylist = (playlistId) {
      try {
        // Возвращаем виртуальный мега‑плейлист, чтобы refreshDownloadedTracks мог подтянуть новые треки
        if (playlistId == -1) {
          final megaTracks = _scheduleService.megaPlaylistTracks;
          return Playlist(
            id: -1,
            name: 'Mega Playlist',
            startTime: '00:00',
            endTime: '23:59',
            days: [1, 2, 3, 4, 5, 6, 7],
            startDate: '',
            endDate: '',
            tracks: megaTracks,
          );
        }
        return playlists.firstWhere((p) => p.id == playlistId);
      } catch (e) {
        return null;
      }
    };

    // Устанавливаем callback для уведомления об изменении трека (включая рекламу)
    _scheduleService.audioService.onTrackChanged = () {
      debugPrint('[AppProvider] Track changed, notifying listeners');
      notifyListeners();
    };

    // Устанавливаем callback для уведомления о готовности плейлиста с 2 треками
    _scheduleService.onPlaylistReadyWithTwoTracks = () {
      debugPrint('[AppProvider] onPlaylistReadyWithTwoTracks callback STARTED');
      try {
        debugPrint(
          '[AppProvider] Playlist ready with 2 tracks, hiding skeleton and setting loading to false',
        );
        debugPrint(
          '[AppProvider] Current skeleton loading state: $_isSkeletonLoading',
        );

        // Проверяем, что приложение еще не закрыто
        if (!_isAuthorized) {
          debugPrint(
            '[AppProvider] User already logged out, skipping skeleton hide',
          );
          return;
        }

        // Проверяем, что скелетон действительно загружается
        if (!_isSkeletonLoading) {
          debugPrint('[AppProvider] Skeleton not loading, skipping hide');
          return;
        }

        // Отменяем таймер ожидания загрузки треков
        _trackLoadingTimer?.cancel();

        // Сразу скрываем скелетон - нет необходимости в задержке
        _isSkeletonLoading = false;
        _setLoading(false);

        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(
            _skeletonStartTime!,
          );
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }

        debugPrint(
          '[AppProvider] After hiding skeleton - skeleton loading: $_isSkeletonLoading, loading: $_isLoading',
        );

        // Плеер только инициализируется, воспроизведение не запускается автоматически
        try {
          notifyListeners();
        } catch (e) {
          debugPrint(
            '[AppProvider] Error calling notifyListeners in onPlaylistReadyWithTwoTracks: $e',
          );
        }
      } catch (e) {
        debugPrint(
          '[AppProvider] Error in onPlaylistReadyWithTwoTracks callback: $e',
        );
        // Принудительно скрываем скелетон даже при ошибке
        _isSkeletonLoading = false;
        _setLoading(false);

        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(
            _skeletonStartTime!,
          );
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (ERROR) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }
        try {
          notifyListeners();
        } catch (e2) {
          debugPrint(
            '[AppProvider] Error calling notifyListeners in catch block: $e2',
          );
        }
      }
      debugPrint(
        '[AppProvider] onPlaylistReadyWithTwoTracks callback FINISHED',
      );
    };

    // Устанавливаем callback для уведомления о начале загрузки
    _scheduleService.onDownloadStarted = () {
      debugPrint('[AppProvider] Download started, setting loading to true');
      _setLoading(true);
    };
  }

  /// Настройка централизованной обработки UnauthorizedException
  void _setupUnauthorizedHandler() {
    // Получаем ApiService из ScheduleService
    final apiService = _scheduleService.apiService;

    // Устанавливаем callback для автоматического logout
    apiService.onUnauthorized = () {
      debugPrint(
        '[AppProvider] Unauthorized access detected - performing automatic logout',
      );
      _performAutomaticLogout();
    };

    debugPrint('[AppProvider] Unauthorized handler configured');
  }

  /// Автоматический logout при получении 401/403/404
  Future<void> _performAutomaticLogout() async {
    debugPrint(
      '[AppProvider] Performing automatic logout due to unauthorized access',
    );

    try {
      // Останавливаем все процессы
      await _scheduleService.logout();

      // Останавливаем фоновую загрузку в кеш-сервисе
      _scheduleService.cacheService.stopBackgroundDownload();

      // Очищаем рекламный сервис
      await _commercialService.clearCache();

      // Очищаем состояние AppProvider
      _isAuthorized = false;
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;
      // Переключение по расписанию

      // Отменяем все таймеры
      _trackLoadingTimer?.cancel();
      _skeletonTimer?.cancel();

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Очищаем предыдущие ошибки
      _clearError();

      // Удаляем сохраненный код
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');

      // Устанавливаем сообщение об ошибке для UI
      _setError(
        'Код доступа был сброшен на сервере. Пожалуйста, авторизуйтесь заново.',
      );

      notifyListeners();

      debugPrint('[AppProvider] Automatic logout completed');
    } catch (e) {
      debugPrint('[AppProvider] Error during automatic logout: $e');
      _setError('Ошибка при выходе из системы');
    }
  }

  @override
  void dispose() {
    _skeletonTimer?.cancel();
    _switchingTimer?.cancel();
    _trackLoadingTimer?.cancel();
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _blacklistService.removeListener(_onBlacklistServiceChanged);
    _commercialService.removeListener(_onCommercialServiceChanged);
    super.dispose();
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;

    // Обновляем текущий плейлист из ScheduleService только если пользователь не выбрал плейлист вручную
    // Убрана проверка пользовательского выбора - плейлисты переключаются только по расписанию
    if (true) {
      _currentPlaylist = _scheduleService.currentActivePlaylist;
    }

    notifyListeners();
  }

  void _onBlacklistServiceChanged() {
    // Перефильтровываем треки в текущем плейлисте при изменении черного списка
    if (_currentPlaylist != null) {
      _scheduleService.audioService.refilterCurrentPlaylist();
    }

    // Уведомляем об изменениях в черном списке
    notifyListeners();
  }

  void _onCommercialServiceChanged() {
    // Уведомляем об изменениях в рекламном сервисе
    debugPrint('[AppProvider] Commercial service changed, updating UI');
    notifyListeners();
  }

  // Метод _checkPlaylistReadinessAfterSetup удален - плейлисты переключаются только по расписанию

  void _onNotificationReceived(String notification) {
    switch (notification) {
      case 'internet_lost':
        // Не показываем ошибку "нет интернета" если есть треки в кеше
        if (!_hasCachedTracks()) {
          _setError('Нет подключения к интернету');
        }
        break;
      case 'internet_restored':
        _clearError();
        break;
      case 'no_cached_tracks':
        _setError('Нет скачанных треков для воспроизведения');
        break;
      case 'playlist_ready':
        _clearError(); // Убираем любые ошибки когда плейлист готов
        debugPrint('[AppProvider] Playlist is ready to play');
        break;
      case 'playlists_empty':
        debugPrint(
          '[AppProvider] Received empty playlists notification - checking if auth code is invalid',
        );
        // Устанавливаем флаг пустых плейлистов
        _hasEmptyPlaylists = true;
        _currentPlaylist = null;
        notifyListeners();
        break;
      case 'unauthorized':
        debugPrint(
          '[AppProvider] Unauthorized access detected - performing logout',
        );
        // Выполняем автоматический logout при недействительности кода
        _performAutomaticLogout();
        break;
      case 'playlist_switched':
        debugPrint('[AppProvider] Playlist switched notification received');
        // Уведомляем UI об изменении плейлиста
        notifyListeners();
        break;
      // Удален случай 'auth_code_invalidated' - теперь автоматический logout
      // происходит только при явных ошибках авторизации (401/403/404 или "Unauthorized" в ответе)
    }
  }

  // Проверяем, есть ли треки в кеше
  bool _hasCachedTracks() {
    if (_currentPlaylist == null) return false;

    // Проверяем через ScheduleService, есть ли скачанные треки
    final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
      _currentPlaylist!.id,
    );
    return downloadedCount > 0;
  }

  // Обработка ситуации когда все треки в плейлисте заблокированы
  void _onAllTracksBlacklisted(Playlist? currentPlaylist) {
    debugPrint(
      '[AppProvider] All tracks blacklisted in playlist: ${currentPlaylist?.name}',
    );

    if (currentPlaylist == null) return;

    // Ищем следующий доступный плейлист
    Playlist? nextPlaylist = _findNextAvailablePlaylist(currentPlaylist);

    if (nextPlaylist != null) {
      debugPrint(
        '[AppProvider] Switching to next available playlist: ${nextPlaylist.name}',
      );

      // Переключаемся на следующий плейлист
      updateCurrentPlaylist(force: nextPlaylist);
    } else {
      debugPrint(
        '[AppProvider] No available playlists found, all tracks might be blacklisted',
      );
      // Показываем уведомление пользователю
      _setError('Все треки во всех плейлистах заблокированы');
    }
  }

  // Поиск следующего доступного плейлиста (с незаблокированными треками)
  Playlist? _findNextAvailablePlaylist(Playlist currentPlaylist) {
    if (_playlists.isEmpty) return null;

    debugPrint('[AppProvider] Looking for next available playlist...');
    debugPrint('[AppProvider] Current playlist: ${currentPlaylist.name}');

    // 1. Сначала ищем активный плейлист по расписанию
    Playlist? activeBySchedule = _getActivePlaylistBySchedule();
    if (activeBySchedule != null) {
      debugPrint(
        '[AppProvider] Found active playlist by schedule: ${activeBySchedule.name}',
      );

      if (activeBySchedule.id != currentPlaylist.id &&
          _hasAvailableTracks(activeBySchedule)) {
        debugPrint(
          '[AppProvider] Active playlist has available tracks, switching to it',
        );
        return activeBySchedule;
      } else if (activeBySchedule.id == currentPlaylist.id) {
        debugPrint(
          '[AppProvider] Active playlist is the same as current, looking for alternatives',
        );
      } else {
        debugPrint(
          '[AppProvider] Active playlist has no available tracks, looking for alternatives',
        );
      }
    } else {
      debugPrint('[AppProvider] No active playlist by schedule found');
    }

    // 2. Если активного по расписанию нет или он недоступен, ищем следующий по расписанию
    Playlist? nextBySchedule = getNextPlaylist();
    if (nextBySchedule != null &&
        nextBySchedule.id != currentPlaylist.id &&
        _hasAvailableTracks(nextBySchedule)) {
      debugPrint(
        '[AppProvider] Found next playlist by schedule: ${nextBySchedule.name}',
      );
      return nextBySchedule;
    }

    // 3. Если нет активных по расписанию, ищем любой доступный (но не текущий)
    debugPrint('[AppProvider] Looking for any available playlist...');
    for (Playlist playlist in _playlists) {
      debugPrint(
        '[AppProvider] Checking playlist: ${playlist.name} (ID: ${playlist.id})',
      );
      debugPrint(
        '[AppProvider] Is different from current: ${playlist.id != currentPlaylist.id}',
      );
      debugPrint(
        '[AppProvider] Has available tracks: ${_hasAvailableTracks(playlist)}',
      );

      if (playlist.id != currentPlaylist.id && _hasAvailableTracks(playlist)) {
        debugPrint('[AppProvider] Found available playlist: ${playlist.name}');
        return playlist;
      }
    }

    debugPrint('[AppProvider] No available playlists found');
    return null;
  }

  // Получение активного плейлиста по расписанию
  Playlist? _getActivePlaylistBySchedule() {
    // Используем синхронизированное время из ScheduleService
    final now = _scheduleService.getNowSynced();
    debugPrint(
      '[AppProvider] Checking for active playlist at: ${now.toString()}',
    );

    // Получаем все активные плейлисты
    final activePlaylists = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .toList();

    if (activePlaylists.isEmpty) {
      debugPrint('[AppProvider] No active playlists found');
      return null;
    }

    debugPrint(
      '[AppProvider] Found ${activePlaylists.length} active playlists',
    );

    // Возвращаем первый активный плейлист
    final selectedPlaylist = activePlaylists.first;
    debugPrint(
      '[AppProvider] Selected active playlist: ${selectedPlaylist.name}',
    );
    return selectedPlaylist;
  }

  // Проверка есть ли в плейлисте незаблокированные треки
  bool _hasAvailableTracks(Playlist playlist) {
    List<Track> availableTracks = _blacklistService.filterPlaylistTracks(
      playlist.tracks,
    );
    final hasTracks = availableTracks.isNotEmpty;
    debugPrint(
      '[AppProvider] Playlist ${playlist.name} has ${availableTracks.length} available tracks out of ${playlist.tracks.length}',
    );
    return hasTracks;
  }

  // Геттеры
  bool get isLoading =>
      _isLoading; // Только для ожидания загрузки первых треков
  bool get isAuthorized => _isAuthorized; // Состояние авторизации
  bool get isInitialLoading => _isInitialLoading;
  bool get isApiLoading => _isApiLoading;
  bool get isPlaylistLoading => _isSkeletonLoading; // Используем новый флаг
  bool get isPlaylistSwitching => _isPlaylistSwitching; // Новый геттер
  bool get isRefreshingPlaylists =>
      _isRefreshingPlaylists; // Обновление плейлистов
  bool get isAuthenticated => _isAuthorized;
  String? get authCode => _authCode;
  String? get errorMessage => _errorMessage;
  List<Playlist> get playlists => _playlists;

  // Получение только активных плейлистов (для интерфейса)
  List<Playlist> get activePlaylists {
    final now = _scheduleService.getNowSynced();
    return _playlists.where((playlist) => playlist.isActiveAt(now)).toList();
  }

  Playlist? get currentPlaylist => _currentPlaylist;

  // Получение названия текущего плейлиста с поддержкой множественных плейлистов
  String get currentPlaylistName =>
      _scheduleService.audioService.currentPlaylistName;
  ScheduleService get scheduleService => _scheduleService;
  BlacklistService get blacklistService => _blacklistService;
  CommercialService get commercialService => _commercialService;
  // Удален геттер isUserSelectedPlaylist - плейлисты переключаются только по расписанию
  bool get isSkeletonLoading => _isSkeletonLoading;
  bool get isAddingToBlacklist => _isAddingToBlacklist;
  bool get hasEmptyPlaylists => _hasEmptyPlaylists;
  bool get hasNoActivePlaylists => _hasNoActivePlaylists;
  bool get isWaitingForServerResponse => _isWaitingForServerResponse;

  // Геттер для проверки загрузки
  bool get isDownloading => _scheduleService.isDownloading;

  // Геттеры для рекламы
  int get commercialsCount => _commercialService.commercials.length;
  bool get areCommercialsDownloaded =>
      _commercialService.areAllCommercialsDownloaded();

  // Получить количество скачанных рекламных треков
  int get downloadedCommercialTracksCount {
    int count = 0;
    for (final commercial in _commercialService.commercials) {
      for (final track in commercial.tracks) {
        if (track.localPath != null) {
          final file = File(track.localPath!);
          if (file.existsSync()) {
            count++;
          }
        }
      }
    }
    return count;
  }

  // Получить общее количество рекламных треков
  int get totalCommercialTracksCount {
    int count = 0;
    for (final commercial in _commercialService.commercials) {
      count += commercial.tracks.length;
    }
    return count;
  }

  // Публичный метод для проверки авторизации
  Future<bool> checkAuthorization(String code) async {
    try {
      debugPrint('[AppProvider] Checking authorization for code: $code');

      // Очищаем предыдущие ошибки
      _clearError();

      // Устанавливаем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (checkAuthorization) at ${_splashStartTime}',
      );
      notifyListeners();

      // Создаем временный ApiService для проверки авторизации
      final apiService = ApiService();

      // Пытаемся загрузить плейлисты - если успешно, значит код валидный
      // Включаем проверку авторизации для ручного ввода кода
      final playlists = await apiService.getPlaylists(code, checkAuth: true);

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      debugPrint(
        '[AppProvider] Authorization successful, found ${playlists.length} playlists',
      );
      return true;
    } catch (e) {
      debugPrint('[AppProvider] Authorization failed: $e');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Детальная обработка различных типов ошибок
      String errorMessage;

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа') ||
          e.toString().contains('Unauthorized')) {
        errorMessage = 'Неверный код доступа';
        debugPrint('[AppProvider] Invalid code detected');
      } else if (e.toString().contains('timeout') ||
          e.toString().contains('TimeoutException') ||
          e.toString().contains('connection timeout')) {
        errorMessage =
            'Превышено время ожидания. Проверьте интернет соединение';
        debugPrint('[AppProvider] Timeout error detected');
      } else if (e.toString().contains('SocketException') ||
          e.toString().contains('connection') ||
          e.toString().contains('network')) {
        errorMessage = 'Нет подключения к интернету. Проверьте соединение';
        debugPrint('[AppProvider] Network error detected');
      } else if (e.toString().contains('500') ||
          e.toString().contains('Internal Server Error')) {
        errorMessage = 'Ошибка сервера. Попробуйте позже';
        debugPrint('[AppProvider] Server error detected');
      } else {
        errorMessage = 'Ошибка авторизации. Проверьте код и соединение';
        debugPrint('[AppProvider] Unknown error: $e');
      }

      // Устанавливаем сообщение об ошибке
      _setError(errorMessage);

      return false;
    }
  }

  // Инициализация с сохраненным кодом (без проверки авторизации)
  Future<void> initializeWithSavedCode(String code) async {
    try {
      debugPrint('[AppProvider] Initializing with saved code: $code');

      // Очищаем предыдущие ошибки
      _clearError();

      _setLoading(true);
      _isInitialLoading = true;

      // Устанавливаем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (initializeWithSavedCode) at ${_splashStartTime}',
      );
      notifyListeners();

      // Пытаемся инициализировать ScheduleService с сохраненным кодом
      // БЕЗ проверки авторизации через API
      final success = await _scheduleService.initialize(code, checkAuth: false);

      if (success) {
        // Устанавливаем состояние авторизации
        _authCode = code;
        _isAuthorized = true;
        _playlists = _scheduleService.playlists;

        // Завершаем инициализацию ScheduleService
        _scheduleService.finishInitialization();

        // Сбрасываем сплеш-скрин сразу после авторизации
        _isWaitingForServerResponse = false;
        if (_splashStartTime != null) {
          final splashDuration = DateTime.now().difference(_splashStartTime!);
          debugPrint(
            '[AppProvider] ✅ SPLASH SCREEN ENDED (AUTH SUCCESS) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }

        // Переходим к настройке плеера (скелетон будет показан внутри)
        await _setupPlayerAfterAuth();

        notifyListeners();
        debugPrint('[AppProvider] Initialization with saved code successful');
      } else {
        // Если инициализация не удалась, показываем экран авторизации
        debugPrint(
          '[AppProvider] Initialization with saved code failed, showing auth screen',
        );
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);

        // Сбрасываем флаг ожидания ответа от сервера при неудаче
        _isWaitingForServerResponse = false;

        notifyListeners();
      }
    } catch (e) {
      debugPrint('[AppProvider] Error in initializeWithSavedCode: $e');
      debugPrint('[AppProvider] Error type: ${e.runtimeType}');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Проверяем, является ли это ошибкой закрытия приложения
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        debugPrint(
          '[AppProvider] App disposal error in initializeWithSavedCode, not showing to user: $e',
        );
        return;
      }

      // Проверяем, является ли ошибка связанной с недействительным кодом
      if (e.toString().contains('401') ||
          e.toString().contains('403') ||
          e.toString().contains('404') ||
          e.toString().contains('Неверный код') ||
          e.toString().contains('код доступа')) {
        debugPrint(
          '[AppProvider] Saved code is invalid, clearing it and showing auth screen',
        );

        // Очищаем сохраненный код
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('auth_code');

        // Показываем экран авторизации
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);
        _setError('Код доступа недействителен, введите новый код');
        notifyListeners();
      } else {
        // Для других ошибок (сеть, сервер) показываем экран авторизации
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);
        _setError(
          'Ошибка загрузки данных, проверьте интернет и попробуйте войти заново',
        );
        notifyListeners();
      }
    }
  }

  // Инициализация приложения
  Future<void> initialize() async {
    debugPrint('[AppProvider] 🚀 INITIALIZE METHOD CALLED');
    debugPrint('[AppProvider] ===== INITIALIZE STARTED =====');
    debugPrint('[AppProvider] INITIALIZE STARTED');

    // Очищаем все ошибки при инициализации
    _clearError();

    _isAuthorized = false; // Инициализируем авторизацию как false
    _isInitialLoading = true;

    debugPrint('[AppProvider] Starting initialization...');

    // Скелетон будет управляться через таймер ожидания загрузки треков

    try {
      debugPrint('[AppProvider] Starting _performInitialization...');
      await _performInitialization();
      debugPrint('[AppProvider] _performInitialization completed successfully');
    } catch (e) {
      debugPrint('[AppProvider] Exception in initialize: $e');
      debugPrint('[AppProvider] Exception type: ${e.runtimeType}');

      // Проверяем, является ли это ошибкой, которую нужно показать пользователю
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        // Это ошибки, связанные с закрытием приложения - не показываем их пользователю
        debugPrint('[AppProvider] App disposal error, not showing to user: $e');
      } else {
        // Только для реальных ошибок показываем сообщение
        _setError('Ошибка инициализации: $e');
      }
    } finally {
      debugPrint('[AppProvider] Initialization completed');
      // _isInitialLoading будет установлен в false в _performInitialization()
      // после проверки сохраненного кода
    }
    debugPrint('[AppProvider] ===== INITIALIZE FINISHED =====');
  }

  Future<void> _performInitialization() async {
    debugPrint('[AppProvider] 🔧 _PERFORM_INITIALIZATION METHOD CALLED');
    debugPrint('[AppProvider] ===== _PERFORM_INITIALIZATION STARTED =====');
    debugPrint('[AppProvider] _performInitialization started');
    debugPrint('[AppProvider] Loading blacklist...');
    // Загружаем черный список
    await _blacklistService.loadBlacklist();
    debugPrint('[AppProvider] Blacklist loaded successfully');

    debugPrint('[AppProvider] Syncing NTP time...');
    try {
      // Добавляем таймаут для NTP синхронизации (10 секунд)
      await _scheduleService.syncNtpTime().timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          debugPrint('[AppProvider] NTP sync timeout - using device time');
          throw TimeoutException(
            'NTP sync timeout',
            const Duration(seconds: 10),
          );
        },
      );
    } catch (e) {
      debugPrint('[AppProvider] NTP sync failed: $e');
      // Продолжаем работу с системным временем
      debugPrint('[AppProvider] Continuing with device time');
    }
    debugPrint('[AppProvider] NTP sync completed');
    debugPrint('[AppProvider] Getting SharedPreferences...');
    final prefs = await SharedPreferences.getInstance();
    debugPrint('[AppProvider] SharedPreferences obtained');
    final savedCode = prefs.getString('auth_code');
    debugPrint(
      '[AppProvider] Saved code retrieved: ${savedCode != null ? 'EXISTS' : 'NULL'}',
    );

    if (savedCode != null) {
      debugPrint('[AppProvider] Found saved code: $savedCode');

      // Устанавливаем splash screen для инициализации с сохраненным кодом
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (_performInitialization) at ${_splashStartTime}',
      );
      notifyListeners();

      // Проверяем интернет
      debugPrint('[AppProvider] Checking internet connection...');
      try {
        final connectivity = await Connectivity().checkConnectivity();
        final hasInternet = !connectivity.contains(ConnectivityResult.none);
        debugPrint('[AppProvider] Internet connection result: $hasInternet');

        if (!hasInternet) {
          // Нет интернета - не пускаем в плеер, требуем авторизацию
          debugPrint(
            '[AppProvider] No internet connection, requiring authentication',
          );
          _setError(
            'Нет интернет подключения, проверьте интернет чтобы авторизоваться',
          );
          _isAuthorized = false;
          _currentPlaylist = null;
          _isInitialLoading = false;

          // Сбрасываем splash screen при отсутствии интернета
          _isWaitingForServerResponse = false;
          if (_splashStartTime != null) {
            final splashDuration = DateTime.now().difference(_splashStartTime!);
            debugPrint(
              '[AppProvider] ✅ SPLASH SCREEN ENDED (NO INTERNET) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
          }

          return;
        }
      } catch (e) {
        debugPrint('[AppProvider] Internet connection check failed: $e');
        // Если проверка интернета не удалась, продолжаем авторизацию
        debugPrint(
          '[AppProvider] Continuing with authentication despite connectivity check failure',
        );
      }

      // Пропускаем проверку скорости интернета - позволяем авторизации работать с любым интернетом
      debugPrint(
        '[AppProvider] Skipping internet speed check - allowing authentication with any connection',
      );

      // Интернет быстрый - выполняем инициализацию с сохраненным кодом
      debugPrint('[AppProvider] Starting initialization with saved code...');
      await initializeWithSavedCode(savedCode);
    } else {
      // Нет сохраненного кода - показываем экран авторизации
      debugPrint('[AppProvider] No saved code, showing auth screen');
      debugPrint('[AppProvider] Setting _isInitialLoading = false');
      _isInitialLoading = false;
      debugPrint('[AppProvider] _isInitialLoading is now: $_isInitialLoading');
      debugPrint('[AppProvider] Calling notifyListeners()...');
      notifyListeners();
      debugPrint('[AppProvider] notifyListeners() completed');
    }

    debugPrint('[AppProvider] _performInitialization completed');

    // ВАЖНО: Убеждаемся, что сплеш-скрин сброшен в конце инициализации
    if (_isWaitingForServerResponse) {
      debugPrint(
        '[AppProvider] Force resetting splash screen at end of initialization',
      );
      _isWaitingForServerResponse = false;
      if (_splashStartTime != null) {
        final splashDuration = DateTime.now().difference(_splashStartTime!);
        debugPrint(
          '[AppProvider] ✅ SPLASH SCREEN ENDED (FORCE RESET) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }
      notifyListeners();
    }

    debugPrint('[AppProvider] ===== _PERFORM_INITIALIZATION FINISHED =====');
    return;
  }

  // Инициализация с кодом безопасности
  Future<bool> initializeWithCode(String code, {bool showErrors = true}) async {
    // Очищаем предыдущие ошибки перед началом инициализации
    _clearError();

    _setLoading(true);
    _isInitialLoading = true;

    try {
      debugPrint('[AppProvider] Starting initialization with code: $code');

      // Сначала проверяем авторизацию через API
      final isAuthorized = await checkAuthorization(code);

      if (!isAuthorized) {
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }

      // Устанавливаем флаг ожидания ответа от сервера для инициализации ScheduleService
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (initializeWithCode) at ${_splashStartTime}',
      );
      notifyListeners();

      // Только после успешной авторизации инициализируем ScheduleService
      // С проверкой авторизации для ручного ввода кода
      final success = await _scheduleService.initialize(code, checkAuth: true);

      // Сбрасываем флаг ожидания ответа от сервера сразу после авторизации
      _isWaitingForServerResponse = false;
      if (_splashStartTime != null) {
        final splashDuration = DateTime.now().difference(_splashStartTime!);
        debugPrint(
          '[AppProvider] ✅ SPLASH SCREEN ENDED (AUTH SUCCESS) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }

      if (success) {
        // Только устанавливаем состояние авторизации
        _authCode = code;
        _isAuthorized = true;
        _playlists = _scheduleService.playlists;

        // Сохраняем код
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);

        // Завершаем инициализацию ScheduleService
        _scheduleService.finishInitialization();

        // Переходим к настройке плеера (скелетон будет показан внутри)
        await _setupPlayerAfterAuth();

        notifyListeners();
        return true;
      } else {
        // Показываем ошибку только при ручном вводе кода
        if (showErrors) {
          _setError('Не удалось загрузить плейлисты, проверьте подключение');
        }
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }
    } catch (e) {
      debugPrint('[AppProvider] Ошибка инициализации: $e');
      debugPrint('[AppProvider] Тип ошибки: ${e.runtimeType}');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Проверяем, является ли это ошибкой закрытия приложения
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        debugPrint(
          '[AppProvider] App disposal error in initializeWithCode, not showing to user: $e',
        );
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }

      // Устанавливаем общую ошибку инициализации только для реальных ошибок
      if (showErrors) {
        _setError('Ошибка инициализации приложения. Попробуйте позже');
      }

      _isInitialLoading = false;
      _setLoading(false);
      return false;
    }
  }

  // Настройка плеера после инициализации
  Future<void> _setupPlayerAfterAuth() async {
    // Завершаем начальную загрузку
    _isInitialLoading = false;

    // ВАЖНО: Устанавливаем скелетон ДО выбора плейлиста, чтобы избежать показа предыдущего трека
    _isSkeletonLoading = true;
    _skeletonStartTime = DateTime.now();
    debugPrint(
      '[AppProvider] 🦴 SKELETON SCREEN STARTED at ${_skeletonStartTime}',
    );
    notifyListeners();

    // Находим и устанавливаем плейлист
    await _selectAndSetupPlaylist();

    // Если плейлистов нет или нет активных по расписанию, скрываем скелетон
    if (_hasEmptyPlaylists || _hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] No playlists or no active playlists, hiding skeleton loading',
      );
      _isSkeletonLoading = false;

      if (_skeletonStartTime != null) {
        final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
        debugPrint(
          '[AppProvider] 🦴 SKELETON SCREEN ENDED (NO PLAYLISTS) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }

      notifyListeners();
      return;
    }

    // ВАЖНО: Проверяем готовность плейлиста сразу после настройки
    if (_currentPlaylist != null) {
      final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
        _currentPlaylist!.id,
      );
      debugPrint(
        '[AppProvider] Checking playlist readiness: $downloadedCount tracks downloaded',
      );

      if (downloadedCount >= 2) {
        debugPrint(
          '[AppProvider] Playlist already ready with $downloadedCount tracks, hiding skeleton immediately',
        );

        // Отменяем таймер ожидания загрузки треков
        _trackLoadingTimer?.cancel();

        // Сразу скрываем скелетон
        _isSkeletonLoading = false;
        _setLoading(false);

        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(
            _skeletonStartTime!,
          );
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (ALREADY READY) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }

        notifyListeners();
        return;
      }
    }

    // Запускаем таймер ожидания загрузки 2 треков (1 минута)
    _trackLoadingTimer?.cancel();
    _trackLoadingTimer = Timer(const Duration(minutes: 1), () async {
      // Если плейлист не готов за 1 минуту, принудительно скрываем скелетон
      debugPrint('[AppProvider] Track loading timeout, forcing skeleton hide');
      _isSkeletonLoading = false;

      if (_skeletonStartTime != null) {
        final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
        debugPrint(
          '[AppProvider] 🦴 SKELETON SCREEN ENDED (TIMEOUT) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }

      debugPrint('[AppProvider] Track loading timeout after 1 minute');

      // Проверяем, не был ли пользователь разлогинен
      if (!_isAuthorized) {
        debugPrint(
          '[AppProvider] User already logged out, skipping timeout error',
        );
        return;
      }

      // Проверяем, есть ли треки в кеше
      if (_currentPlaylist != null) {
        final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
          _currentPlaylist!.id,
        );
        if (downloadedCount == 0) {
          _setError('Попробуйте перезапустить плеер');
        } else {
          // Если есть скачанные треки, запускаем плеер вместо показа ошибки
          debugPrint(
            '[AppProvider] Timeout but have $downloadedCount tracks, starting player anyway',
          );
          try {
            await _scheduleService.audioService.play();
          } catch (e) {
            debugPrint('[AppProvider] Error starting player after timeout: $e');
            _setError('Время ожидания истекло, попробуйте перезапустить плеер');
          }
        }
      } else {
        _setError('Нет интернета или попробуйте перезапустить плеер');
      }

      notifyListeners();
    });
  }

  // Выбор и настройка плейлиста (теперь используем мега-плейлист)
  Future<void> _selectAndSetupPlaylist() async {
    debugPrint('[AppProvider] ===== SETTING UP MEGA PLAYLIST =====');

    if (_playlists.isNotEmpty) {
      // Сбрасываем флаги
      _hasEmptyPlaylists = false;
      _hasNoActivePlaylists = false;

      // Проверяем, есть ли активные плейлисты
      final activePlaylists = _playlists
          .where(
            (playlist) => playlist.isActiveAt(_scheduleService.getNowSynced()),
          )
          .toList();

      if (activePlaylists.isEmpty) {
        // Если нет активных по расписанию, устанавливаем флаг
        _hasNoActivePlaylists = true;
        debugPrint(
          '[AppProvider] No active playlists by schedule - setting no active playlists flag',
        );
      } else {
        debugPrint(
          '[AppProvider] Found ${activePlaylists.length} active playlists for mega playlist',
        );

        // Получаем мега-плейлист из ScheduleService
        final megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

        if (megaPlaylistTracks.isNotEmpty) {
          debugPrint(
            '[AppProvider] Mega playlist has ${megaPlaylistTracks.length} tracks',
          );

          // Создаем виртуальный плейлист для мега-треков
          final megaPlaylist = Playlist(
            id: -1, // Специальный ID для мега-плейлиста
            name: 'Mega Playlist',
            startTime: '00:00',
            endTime: '23:59',
            days: [1, 2, 3, 4, 5, 6, 7], // Все дни
            startDate: '',
            endDate: '',
            tracks: megaPlaylistTracks,
          );

          _currentPlaylist = megaPlaylist;

          // Устанавливаем мега-плейлист в аудиосервис
          debugPrint('[AppProvider] Setting mega playlist in audio service');

          await _scheduleService.audioService.setPlaylist(
            megaPlaylist,
            isInitialization: true,
            useExistingShuffle: true, // Используем уже перемешанные треки
          );

          // ВАЖНО: НЕ запускаем прогрессивную загрузку при инициализации
          // Это будет сделано автоматически через callback onPlaylistReadyWithTwoTracks
          debugPrint(
            '[AppProvider] Skipping progressive download during initialization',
          );

          debugPrint(
            '[AppProvider] Mega playlist setup completed with ${megaPlaylistTracks.length} tracks',
          );
        } else {
          debugPrint(
            '[AppProvider] Mega playlist is empty, no tracks available',
          );
          _hasNoActivePlaylists = true;
        }
      }
    } else {
      // Если плейлистов нет, устанавливаем флаг
      _hasEmptyPlaylists = true;
      debugPrint(
        '[AppProvider] No playlists available - setting empty playlists flag',
      );
    }
  }

  // Выход из аккаунта
  Future<void> logout() async {
    _setLoading(true);

    try {
      // Сначала останавливаем все процессы в ScheduleService
      await _scheduleService.logout();

      // Останавливаем фоновую загрузку в кеш-сервисе
      _scheduleService.cacheService.stopBackgroundDownload();

      // Очищаем рекламный сервис
      await _commercialService.clearCache();

      // Затем очищаем состояние AppProvider
      _isAuthorized = false; // Сбрасываем авторизацию
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;
      // Переключение по расписанию

      // Отменяем все таймеры
      _trackLoadingTimer?.cancel();
      _skeletonTimer?.cancel();

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Очищаем ошибки при logout
      _clearError();

      // Удаляем сохраненный код
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');

      notifyListeners();
    } catch (e) {
      _setError('Ошибка выхода: $e');
    } finally {
      _setLoading(false);
    }
  }

  // Обновление рекламы
  Future<void> refreshCommercials() async {
    if (!_isAuthorized || _authCode == null) return;

    try {
      debugPrint('[AppProvider] Starting commercials refresh...');

      // Загружаем рекламу с сервера и скачиваем в кеш
      await _commercialService.loadCommercials(_authCode!);

      debugPrint(
        '[AppProvider] Commercials refreshed: ${_commercialService.commercials.length} commercials loaded',
      );

      // Запускаем таймер проверки рекламы если он еще не запущен
      _commercialService.startTimer();
      debugPrint('[AppProvider] Commercial timer started after refresh');

      notifyListeners();

      // Показываем уведомление об успехе
      return;
    } catch (e) {
      debugPrint('[AppProvider] Error refreshing commercials: $e');
      _setError('Ошибка обновления рекламы: $e');
    }
  }

  // Обновление плейлистов
  Future<void> refreshPlaylists() async {
    if (!_isAuthorized || _isRefreshingPlaylists) return;

    debugPrint('[AppProvider] ===== REFRESH PLAYLISTS STARTED =====');
    debugPrint('[AppProvider] Current playlists count: ${_playlists.length}');

    _isRefreshingPlaylists = true;
    notifyListeners();

    try {
      debugPrint('[AppProvider] Starting playlist refresh...');

      // Выполняем обновление без таймаута - ждем естественного завершения
      await _performQuickRefresh();

      debugPrint('[AppProvider] Refresh completed successfully');
      debugPrint('[AppProvider] Final playlists count: ${_playlists.length}');
      debugPrint('[AppProvider] ===== REFRESH PLAYLISTS COMPLETED =====');
    } catch (e) {
      debugPrint('[AppProvider] Error during playlist refresh: $e');
      debugPrint('[AppProvider] ===== REFRESH PLAYLISTS FAILED =====');

      // Проверяем тип ошибки для более понятного сообщения
      if (e.toString().contains('Ошибка сети') ||
          e.toString().contains('Тайм-аут подключения') ||
          e.toString().contains('connectionTimeout') ||
          e.toString().contains('connectionError')) {
        _setError('У вас слабое интернет соединение, не можем обновить данные');
      } else {
        _setError('Ошибка обновления: $e');
      }
    } finally {
      // КРИТИЧЕСКИ ВАЖНО: Всегда сбрасываем флаг лоадера
      _isRefreshingPlaylists = false;
      debugPrint('[AppProvider] Refresh completed, hiding loader');
      notifyListeners();
    }
  }

  // Полное обновление данных плейлистов с ожиданием готовности аудио
  Future<void> _performQuickRefresh() async {
    final startTime = DateTime.now();
    debugPrint(
      '[AppProvider] _performQuickRefresh started at ${startTime.toIso8601String()}',
    );

    // Синхронизируем время перед обновлением плейлистов
    try {
      final ntpStart = DateTime.now();
      await _scheduleService.syncNtpTime();
      final ntpDuration = DateTime.now().difference(ntpStart);
      debugPrint(
        '[AppProvider] NTP sync completed in ${ntpDuration.inMilliseconds}ms',
      );
    } catch (e) {
      debugPrint(
        '[AppProvider] NTP sync failed, continuing with local time: $e',
      );
    }

    // Сохраняем текущий плейлист для проверки
    final currentPlaylistId = _currentPlaylist?.id;
    final currentPlaylistName = _currentPlaylist?.name;

    // Используем refreshData для обычного обновления
    try {
      final refreshStart = DateTime.now();
      await _scheduleService.refreshData();
      final refreshDuration = DateTime.now().difference(refreshStart);
      debugPrint(
        '[AppProvider] refreshData completed in ${refreshDuration.inMilliseconds}ms',
      );
      _playlists = _scheduleService.playlists;
    } catch (e) {
      debugPrint('[AppProvider] Error during refreshData: $e');
      // Если обновление не удалось, пробрасываем ошибку вверх
      rethrow;
    }

    debugPrint(
      '[AppProvider] Loaded ${_playlists.length} playlists after refresh',
    );

    // Сбрасываем флаги пустых плейлистов и отсутствия активных, если плейлисты загружены
    if (_playlists.isNotEmpty) {
      _hasEmptyPlaylists = false;
      _hasNoActivePlaylists = false;
      debugPrint(
        '[AppProvider] Reset empty playlists and no active playlists flags - playlists found',
      );
    }

    // Логируем все плейлисты и их расписание для отладки
    for (final playlist in _playlists) {
      debugPrint('[AppProvider] Playlist: ${playlist.name}');
      debugPrint('[AppProvider] - Start: ${playlist.startTime}');
      debugPrint('[AppProvider] - End: ${playlist.endTime}');
      debugPrint(
        '[AppProvider] - Active now: ${playlist.isActiveAt(_scheduleService.getNowSynced())}',
      );
    }

    // Определяем новый текущий плейлист
    _updateCurrentPlaylistAfterRefresh(currentPlaylistId, currentPlaylistName);

    debugPrint(
      '[AppProvider] Playlists refreshed - current playlist: ${_currentPlaylist?.name ?? "None"}',
    );

    // СИНХРОННО обновляем аудиосервис и ждем готовности только если есть активный плейлист
    if (_currentPlaylist != null && !_hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] Setting playlist in audio service: ${_currentPlaylist!.name}',
      );
      final audioStart = DateTime.now();
      await _scheduleService.audioService.setPlaylist(_currentPlaylist!);

      // Ждем пока аудио будет готово к воспроизведению
      await _waitForAudioReady();
      final audioDuration = DateTime.now().difference(audioStart);
      debugPrint(
        '[AppProvider] Audio service setup completed in ${audioDuration.inMilliseconds}ms',
      );
    } else if (_hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] No active playlist found, skipping audio service setup',
      );
    }

    final totalDuration = DateTime.now().difference(startTime);
    debugPrint(
      '[AppProvider] _performQuickRefresh completed in ${totalDuration.inMilliseconds}ms',
    );
    notifyListeners();
  }

  // Обновление текущего плейлиста после обновления данных
  void _updateCurrentPlaylistAfterRefresh(
    int? currentPlaylistId,
    String? currentPlaylistName,
  ) {
    // Проверяем, существует ли текущий плейлист после обновления
    bool currentPlaylistExists = false;
    Playlist? updatedCurrentPlaylist;
    if (currentPlaylistId != null) {
      updatedCurrentPlaylist = _playlists.firstWhere(
        (playlist) => playlist.id == currentPlaylistId,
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
      currentPlaylistExists = updatedCurrentPlaylist.id != -1;
    }

    if (!currentPlaylistExists && currentPlaylistId != null) {
      debugPrint(
        '[AppProvider] Current playlist "$currentPlaylistName" (ID: $currentPlaylistId) was removed, switching to active playlist',
      );

      // Текущий плейлист был удален, ищем активный по расписанию
      final activePlaylist = getActivePlaylistForTime(
        _scheduleService.getNowSynced(),
      );
      if (activePlaylist != null) {
        debugPrint(
          '[AppProvider] Switching to active playlist: ${activePlaylist.name}',
        );
        _currentPlaylist = activePlaylist;
        // Переключение по расписанию // Автоматический выбор по расписанию
      } else if (_playlists.isNotEmpty) {
        // Если нет активного по расписанию, устанавливаем флаг
        debugPrint(
          '[AppProvider] No active playlist found after refresh, setting no active playlists flag',
        );
        _hasNoActivePlaylists = true;
        _currentPlaylist = null;
        // Переключение по расписанию
      } else {
        // Нет плейлистов вообще
        debugPrint('[AppProvider] No playlists available after refresh');
        _currentPlaylist = null;
        // Переключение по расписанию
      }
    } else if (currentPlaylistExists && updatedCurrentPlaylist != null) {
      debugPrint(
        '[AppProvider] Current playlist "$currentPlaylistName" still exists, updating it with new data',
      );

      // Обновляем текущий плейлист с новыми данными
      _currentPlaylist = updatedCurrentPlaylist;

      debugPrint(
        '[AppProvider] Updated current playlist with new data: ${updatedCurrentPlaylist.name}',
      );
    } else {
      debugPrint('[AppProvider] No current playlist to check');
    }
  }

  // Ожидание готовности аудио к воспроизведению
  Future<void> _waitForAudioReady() async {
    final audioService = _scheduleService.audioService;
    final waitStart = DateTime.now();

    // Проверяем, что есть треки для воспроизведения
    if (audioService.currentShuffledTracks.isEmpty) {
      debugPrint('[AppProvider] No tracks available, audio not ready');
      return;
    }

    // Ждем пока первый трек будет загружен и готов к воспроизведению
    int attempts = 0;
    const maxAttempts = 30; // Максимум 3 секунды (30 * 100ms)

    while (attempts < maxAttempts) {
      // Проверяем состояние плеера
      final playerState = audioService.playerState;
      final hasCurrentTrack = audioService.currentTrack != null;

      debugPrint(
        '[AppProvider] Audio ready check $attempts/$maxAttempts: '
        'playerState=${playerState.processingState}, '
        'hasCurrentTrack=$hasCurrentTrack',
      );

      // Если трек загружен и готов к воспроизведению
      if (hasCurrentTrack &&
          (playerState.processingState == ProcessingState.ready ||
              playerState.processingState == ProcessingState.completed)) {
        final waitDuration = DateTime.now().difference(waitStart);
        debugPrint(
          '[AppProvider] Audio is ready for playback after ${waitDuration.inMilliseconds}ms',
        );
        return;
      }

      // Ждем 100ms перед следующей проверкой
      await Future.delayed(const Duration(milliseconds: 100));
      attempts++;
    }

    final waitDuration = DateTime.now().difference(waitStart);
    debugPrint(
      '[AppProvider] Audio ready timeout after $maxAttempts attempts (${waitDuration.inMilliseconds}ms)',
    );
  }

  // Обновление текущего плейлиста
  Future<void> updateCurrentPlaylist({Playlist? force}) async {
    debugPrint(
      '[AppProvider] updateCurrentPlaylist called with force: ${force?.name}',
    );

    if (force != null) {
      // Показываем скелетон переключения
      _isPlaylistSwitching = true;
      notifyListeners();

      // Запускаем таймер для скелетона переключения на 2 секунды
      _switchingTimer?.cancel();
      _switchingTimer = Timer(const Duration(seconds: 2), () {
        _isPlaylistSwitching = false;
        debugPrint('[AppProvider] Playlist switching timeout after 2 seconds');
        notifyListeners();
      });

      // Принудительно переключаемся на выбранный плейлист
      // Переключение по расписанию

      debugPrint('[AppProvider] User selected playlist: ${force.name}');

      try {
        // Проверяем готовность плейлиста
        final isReady = _scheduleService.isPlaylistReadyToPlay(force.id);
        final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
          force.id,
        );

        debugPrint(
          '[AppProvider] Playlist readiness: $isReady, downloaded: $downloadedCount',
        );

        if (isReady) {
          // Плейлист готов - устанавливаем и начинаем воспроизведение
          debugPrint(
            '[AppProvider] Playlist is ready, setting in audio service',
          );
          await _scheduleService.audioService.setPlaylist(force);

          // Сбрасываем лоадер, так как плейлист уже готов
          _setLoading(false);

          await _scheduleService.audioService.play();
        } else {
          // Плейлист не готов - начинаем прогрессивное скачивание
          debugPrint(
            '[AppProvider] Playlist not ready, starting progressive download',
          );

          // Устанавливаем плейлист в аудиосервис (для отображения информации)
          await _scheduleService.audioService.setPlaylist(force);

          // Показываем лоадер загрузки треков
          _setLoading(true);

          // Начинаем прогрессивное скачивание
          await _scheduleService.startProgressiveDownload(force);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение
          if (downloadedCount > 2) {
            debugPrint('[AppProvider] Starting playback with available tracks');
            await _scheduleService.audioService.play();
          }
        }

        // Отменяем таймер переключения
        _switchingTimer?.cancel();
        _isPlaylistSwitching = false;
        notifyListeners();
      } catch (e) {
        debugPrint('[AppProvider] Error switching playlist: $e');
        _switchingTimer?.cancel();
        _isPlaylistSwitching = false;
        notifyListeners();
      }
    } else {
      // Автоматическое обновление только если пользователь не выбрал плейлист
      // Убрана проверка пользовательского выбора - плейлисты переключаются только по расписанию
      if (true) {
        final now = _scheduleService
            .getNowSynced(); // Используем синхронизированное время
        final activePlaylist = getActivePlaylistForTime(now);

        if (activePlaylist != null &&
            activePlaylist.id != _currentPlaylist?.id) {
          _currentPlaylist = activePlaylist;
          await _scheduleService.audioService.setPlaylist(activePlaylist);
          notifyListeners();
        }
      }
    }
  }

  // Методы для работы с черным списком
  Future<void> addToBlacklist(int trackId) async {
    await _blacklistService.addToBlacklist(trackId);
  }

  Future<void> removeFromBlacklist(int trackId) async {
    await _blacklistService.removeFromBlacklist(trackId);
  }

  Future<void> clearBlacklist() async {
    await _blacklistService.clearBlacklist();
  }

  bool isTrackBlacklisted(int trackId) {
    return _blacklistService.isTrackBlacklisted(trackId);
  }

  List<Track> getBlacklistedTracks() {
    List<Track> blacklistedTracks = [];
    for (final playlist in _playlists) {
      blacklistedTracks.addAll(
        _blacklistService.getBlacklistedTracksFromPlaylist(playlist),
      );
    }
    // Убираем дубликаты по ID
    final uniqueTracks = <int, Track>{};
    for (final track in blacklistedTracks) {
      uniqueTracks[track.id] = track;
    }
    return uniqueTracks.values.toList();
  }

  // Добавление текущего трека в черный список
  Future<void> addCurrentTrackToBlacklist() async {
    _isAddingToBlacklist = true;
    notifyListeners();

    try {
      await _scheduleService.audioService.addCurrentTrackToBlacklist();
    } finally {
      _isAddingToBlacklist = false;
      notifyListeners();
    }
  }

  // Метод resetUserSelection удален - плейлисты переключаются только по расписанию

  // Получение активного плейлиста для времени
  Playlist? getActivePlaylistForTime(DateTime time) {
    return _scheduleService.getActivePlaylistForTime(time);
  }

  // Получение следующего плейлиста
  Playlist? getNextPlaylist() {
    return _scheduleService.getNextPlaylist();
  }

  // Проверка валидности кода
  bool isValidCode(String code) {
    return code.length == 6 && RegExp(r'^[A-Z0-9]{6}$').hasMatch(code);
  }

  // Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) {
    return _scheduleService.isPlaylistFullyDownloaded(playlist);
  }

  // Возвращает только полностью скачанные плейлисты
  Future<List<Playlist>> getFullyDownloadedPlaylists() {
    return _scheduleService.getFullyDownloadedPlaylists();
  }

  // Публичный метод для управления состоянием загрузки
  void setLoading(bool loading) {
    _isLoading = loading;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in setLoading: $e',
      );
    }
  }

  // Приватные методы
  void _setLoading(bool loading) {
    _isLoading = loading;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _setLoading: $e',
      );
    }
  }

  void _setError(String error) {
    _errorMessage = error;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _setError: $e',
      );
    }
  }

  void _clearError() {
    _errorMessage = null;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _clearError: $e',
      );
    }
  }

  // Публичный метод для очистки ошибок
  void clearError() {
    _clearError();
  }

  // Публичный метод для установки ошибок
  void setError(String error) {
    _setError(error);
  }

  // Добавить публичный метод для реакции на полную загрузку плейлиста
  void onPlaylistFullyDownloaded() {
    updateCurrentPlaylist();
    notifyListeners();
  }

  // Метод playPlaylist удален - плейлисты переключаются только по расписанию

  // Установка скелетона с таймаутом
  // Убираем старые методы - они больше не нужны
} // Добавляем недостающую закрывающую скобку для класса AppProvider
