import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/schedule_service.dart';
import '../services/blacklist_service.dart';
import '../services/commercial_service.dart';
import '../models/playlist.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:just_audio/just_audio.dart';
import 'dart:io'; // Added for File
import 'dart:async'; // Added for Timer

class AppProvider extends ChangeNotifier {
  final CommercialService _commercialService = CommercialService();
  late final ScheduleService _scheduleService;
  final BlacklistService _blacklistService = BlacklistService();
  // final BackgroundAudioHandler _backgroundHandler = BackgroundAudioHandler();  // Удалено
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;
  bool _isAuthenticated = false;
  String? _authCode;
  bool _isLoading = false; // Только для ожидания загрузки первых треков
  bool _isAuthorized = false; // Отдельная переменная для состояния авторизации
  String? _errorMessage;

  // Флаг для отслеживания пользовательского выбора
  bool _isUserSelectedPlaylist = false;

  // Новые флаги для разных состояний загрузки
  bool _isInitialLoading = true; // Первоначальная загрузка (splash screen)
  bool _isApiLoading = false; // Загрузка с API
  bool _isSkeletonLoading = false; // Фиксированный скелетон на 5 секунд
  bool _isPlaylistSwitching = false; // Переключение плейлистов
  bool _isRefreshingPlaylists = false; // Обновление плейлистов (шторка)
  bool _isAddingToBlacklist = false; // Добавление в черный список

  // Таймер для скелетона
  Timer? _skeletonTimer;
  Timer? _switchingTimer;

  AppProvider() {
    // Инициализируем ScheduleService
    _scheduleService = ScheduleService();

    // Подписываемся на изменения в ScheduleService
    _scheduleService.addListener(_onScheduleServiceChanged);
    // Подписываемся на изменения в BlacklistService
    _blacklistService.addListener(_onBlacklistServiceChanged);

    // Подписываемся на уведомления
    _scheduleService.notificationStream.listen(_onNotificationReceived);

    // Устанавливаем сервис черного списка в аудиосервис
    _scheduleService.audioService.setBlacklistService(_blacklistService);

    // Устанавливаем связь между ScheduleService и CommercialService
    _scheduleService.setCommercialService(_commercialService);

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
      debugPrint(
        '[AppProvider] Playlist ready with 2 tracks, setting loading to false',
      );
      _setLoading(false);
      // Плеер только инициализируется, воспроизведение не запускается автоматически
    };

    // Устанавливаем callback для уведомления о начале загрузки
    _scheduleService.onDownloadStarted = () {
      debugPrint('[AppProvider] Download started, setting loading to true');
      _setLoading(true);
    };
  }

  @override
  void dispose() {
    _skeletonTimer?.cancel();
    _switchingTimer?.cancel();
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _blacklistService.removeListener(_onBlacklistServiceChanged);
    super.dispose();
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;

    // Обновляем текущий плейлист из ScheduleService только если пользователь не выбрал плейлист вручную
    if (!_isUserSelectedPlaylist) {
      _currentPlaylist = _scheduleService.currentActivePlaylist;
    }

    // Убираем всю логику с _isPlaylistLoading - скелетон работает по таймеру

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

  void _onNotificationReceived(String notification) {
    switch (notification) {
      case 'internet_lost':
        // Не показываем ошибку "нет интернета" если есть треки в кеше
        if (!_hasCachedTracks()) {
          _setError('Интернет отключен. Загрузка приостановлена.');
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
        // Убираем _stopPlaylistLoading() - скелетон работает по таймеру
        debugPrint('[AppProvider] Playlist is ready to play');
        break;
    }
  }

  // Проверяем, есть ли треки в кеше
  bool _hasCachedTracks() {
    if (_currentPlaylist == null) return false;

    return _currentPlaylist!.tracks.any(
      (track) => track.localPath != null && track.localPath!.isNotEmpty,
    );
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

    for (Playlist playlist in _playlists) {
      final isActive = playlist.isActiveAt(now);
      debugPrint(
        '[AppProvider] Playlist ${playlist.name}: isActive = $isActive',
      );
      if (isActive) {
        return playlist;
      }
    }
    return null;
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
  bool get isAuthenticated => _isAuthenticated;
  String? get authCode => _authCode;
  String? get errorMessage => _errorMessage;
  List<Playlist> get playlists => _playlists;

  // Получение только активных плейлистов (для интерфейса)
  List<Playlist> get activePlaylists {
    final now = _scheduleService.getNowSynced();
    return _playlists.where((playlist) => playlist.isActiveAt(now)).toList();
  }

  Playlist? get currentPlaylist => _currentPlaylist;
  ScheduleService get scheduleService => _scheduleService;
  BlacklistService get blacklistService => _blacklistService;
  CommercialService get commercialService => _commercialService;
  bool get isUserSelectedPlaylist => _isUserSelectedPlaylist;
  bool get isSkeletonLoading => _isSkeletonLoading;
  bool get isAddingToBlacklist => _isAddingToBlacklist;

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

  // Инициализация приложения
  Future<void> initialize() async {
    _isAuthorized = false; // Инициализируем авторизацию как false
    _isInitialLoading = true;

    debugPrint('[AppProvider] Starting initialization...');

    // Запускаем таймер для скелетона на 5 секунд
    _skeletonTimer = Timer(const Duration(seconds: 5), () {
      _isSkeletonLoading = false;
      debugPrint('[AppProvider] Skeleton timeout after 5 seconds');
      notifyListeners();
    });

    try {
      debugPrint('[AppProvider] Loading blacklist...');
      // Загружаем черный список
      await _blacklistService.loadBlacklist();

      debugPrint('[AppProvider] Syncing NTP time...');
      await _scheduleService.syncNtpTime(); // Синхронизация времени через NTP
      final prefs = await SharedPreferences.getInstance();
      final savedCode = prefs.getString('auth_code');

      if (savedCode != null) {
        // Проверяем интернет
        final connectivity = await Connectivity().checkConnectivity();
        if (connectivity.contains(ConnectivityResult.none)) {
          // Оффлайн: пробуем загрузить из кэша
          debugPrint(
            '[AppProvider] No internet connection, trying to load from cache...',
          );
          await _scheduleService.loadFromCache();
          _playlists = _scheduleService.playlists;

          // Проверяем, есть ли что-то в кеше
          if (_playlists.isEmpty) {
            debugPrint('[AppProvider] No cached playlists found');
            _setError(
              'Нет интернета и нет сохраненных плейлистов. Подключитесь к интернету для загрузки музыки.',
            );
            _isAuthenticated = false;
            _currentPlaylist = null;
            return;
          }

          // Ищем активный плейлист по расписанию
          Playlist? active = getActivePlaylistForTime(DateTime.now());
          if (active != null) {
            debugPrint(
              '[AppProvider] Found active playlist by schedule: ${active.name}',
            );
            _currentPlaylist = active;
            _isAuthenticated = true;
            _isAuthorized = true; // Устанавливаем авторизацию
            _isUserSelectedPlaylist = false; // Автоматический выбор

            // Реклама будет инициализирована автоматически после готовности плеера

            // Проверяем, есть ли скачанные треки в этом плейлисте
            final hasDownloadedTracks = await _checkPlaylistHasDownloadedTracks(
              active,
            );
            if (hasDownloadedTracks) {
              debugPrint(
                '[AppProvider] Playlist has downloaded tracks, initializing audio service',
              );
              await _scheduleService.audioService.setPlaylist(active);
              _isInitialLoading = false; // Завершаем splash screen

              // Завершаем инициализацию ScheduleService
              _scheduleService.finishInitialization();
            } else {
              debugPrint(
                '[AppProvider] No downloaded tracks in active playlist',
              );
              _setError(
                'Нет интернета и нет скачанных треков в активном плейлисте. Подключитесь к интернету для загрузки музыки.',
              );
              _isInitialLoading = false; // Завершаем splash screen

              // Завершаем инициализацию ScheduleService
              _scheduleService.finishInitialization();
            }
          } else {
            // Если нет активного по расписанию, ищем любой с доступными треками
            Playlist? availablePlaylist =
                await _findAnyAvailablePlaylistWithTracks();
            if (availablePlaylist != null) {
              debugPrint(
                '[AppProvider] Found available playlist with tracks: ${availablePlaylist.name}',
              );
              _currentPlaylist = availablePlaylist;
              _isAuthenticated = true;
              _isAuthorized = true; // Устанавливаем авторизацию
              _isUserSelectedPlaylist = false; // Автоматический выбор

              // Отложенная инициализация рекламы - будет выполнена после загрузки UI

              await _scheduleService.audioService.setPlaylist(
                availablePlaylist,
              );
              _isInitialLoading = false; // Завершаем splash screen

              // Завершаем инициализацию ScheduleService
              _scheduleService.finishInitialization();
            } else {
              debugPrint(
                '[AppProvider] No available playlists with downloaded tracks found',
              );
              _setError(
                'Нет интернета и нет скачанных треков. Подключитесь к интернету для загрузки музыки.',
              );
              _currentPlaylist = null;
              _isAuthenticated = false;

              _isInitialLoading = false; // Завершаем splash screen

              // Завершаем инициализацию ScheduleService
              _scheduleService.finishInitialization();
            }
          }
        } else {
          // Онлайн: обычная авторизация

          await authenticate(savedCode);

          // Отложенная инициализация рекламы - будет выполнена после загрузки UI
        }
      } else {
        // Нет сохраненного кода - показываем экран авторизации
        _isInitialLoading = false;
      }
    } catch (e) {
      _setError('Ошибка инициализации: $e');
    } finally {
      debugPrint('[AppProvider] Initialization completed');
      // _isInitialLoading устанавливается в authenticate() или в офлайн блоке
      if (_isInitialLoading) {
        _isInitialLoading = false;
      }
    }
  }

  // Авторизация по коду
  Future<bool> authenticate(String code) async {
    _setLoading(true);
    _isInitialLoading = true; // Показываем splash screen

    try {
      debugPrint('[AppProvider] Starting authentication with code: $code');
      final success = await _scheduleService.initialize(code);
      debugPrint('[AppProvider] Authentication result: $success');

      if (success) {
        _authCode = code;
        _isAuthenticated = true;
        _isAuthorized = true; // Устанавливаем авторизацию
        _playlists = _scheduleService.playlists;

        // Переходим к скелетону плеера
        _isInitialLoading = false;
        _isSkeletonLoading = true;
        // Не сбрасываем loading сразу - ждем загрузки 2 треков

        // Запускаем таймер для скелетона на 5 секунд
        _skeletonTimer?.cancel();
        _skeletonTimer = Timer(const Duration(seconds: 5), () {
          _isSkeletonLoading = false;
          debugPrint('[AppProvider] Skeleton timeout after 5 seconds');
          notifyListeners();
        });

        // Сначала пытаемся найти активный плейлист по расписанию
        Playlist? active = getActivePlaylistForTime(
          _scheduleService.getNowSynced(),
        );
        if (active != null) {
          _currentPlaylist = active;
          _isUserSelectedPlaylist = false; // Автоматический выбор по расписанию
          debugPrint(
            '[AppProvider] Set active playlist by schedule: ${active.name}',
          );

          // Устанавливаем плейлист в аудиосервис
          await _scheduleService.audioService.setPlaylist(active);

          // Запускаем проверку готовности плейлиста и прогрессивную загрузку
          await _scheduleService.checkPlaylistReadiness(active);
        } else if (_playlists.isNotEmpty) {
          // Если нет активного по расписанию, берем первый плейлист
          _currentPlaylist = _playlists.first;
          _isUserSelectedPlaylist = false; // Автоматический выбор
          debugPrint(
            '[AppProvider] Set first playlist as current: ${_playlists.first.name}',
          );

          // Устанавливаем плейлист в аудиосервис
          await _scheduleService.audioService.setPlaylist(_playlists.first);

          // Запускаем проверку готовности плейлиста и прогрессивную загрузку
          await _scheduleService.checkPlaylistReadiness(_playlists.first);
        } else {
          _currentPlaylist = null;
          _isUserSelectedPlaylist = false;
          debugPrint('[AppProvider] No playlists available');
        }

        // Сохраняем код
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);

        // Отложенная инициализация рекламы - будет выполнена после загрузки UI

        // Завершаем инициализацию ScheduleService - теперь можно переключать плейлисты автоматически
        _scheduleService.finishInitialization();

        notifyListeners();
        return true;
      } else {
        _setError('Не удалось загрузить плейлисты, проверьте подключение');
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }
    } catch (e) {
      // Проверяем, является ли ошибка связанной с неверным кодом
      debugPrint('[AppProvider] Ошибка авторизации: $e');
      debugPrint('[AppProvider] Тип ошибки: ${e.runtimeType}');

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа')) {
        _setError('Код безопасности неверный');
      } else {
        _setError('Ошибка авторизации: $e');
      }

      _isInitialLoading = false;
      _setLoading(false);
      return false;
    }
  }

  // Выход из аккаунта
  Future<void> logout() async {
    _setLoading(true);

    try {
      // Сначала останавливаем все процессы в ScheduleService
      _scheduleService.logout();

      // Очищаем рекламный сервис
      await _commercialService.clearCache();

      // Затем очищаем состояние AppProvider
      _isAuthenticated = false;
      _isAuthorized = false; // Сбрасываем авторизацию
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;
      _isUserSelectedPlaylist = false;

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
    if (!_isAuthenticated || _authCode == null) return;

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
    if (!_isAuthenticated || _isRefreshingPlaylists) return;

    _isRefreshingPlaylists = true;
    notifyListeners();

    try {
      debugPrint('[AppProvider] Starting playlist refresh...');

      // Добавляем таймаут для защиты от бесконечного лоадера
      await Future.any([
        _performQuickRefresh(),
        Future.delayed(const Duration(seconds: 30)).then((_) {
          throw TimeoutException(
            'Refresh timeout after 30 seconds',
            const Duration(seconds: 30),
          );
        }),
      ]);
    } catch (e) {
      debugPrint('[AppProvider] Error during playlist refresh: $e');
      _setError('Ошибка обновления: $e');
    } finally {
      // КРИТИЧЕСКИ ВАЖНО: Всегда сбрасываем флаг лоадера
      _isRefreshingPlaylists = false;
      debugPrint('[AppProvider] Refresh completed, hiding loader');
      notifyListeners();
    }
  }

  // Полное обновление данных плейлистов с ожиданием готовности аудио
  Future<void> _performQuickRefresh() async {
    // Синхронизируем время перед обновлением плейлистов
    try {
      await _scheduleService.syncNtpTime();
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
      await _scheduleService.refreshData();
      _playlists = _scheduleService.playlists;
    } catch (e) {
      debugPrint('[AppProvider] Error during refreshData: $e');
      // Если обновление не удалось, используем текущие данные
      _playlists = _scheduleService.playlists;
    }

    debugPrint(
      '[AppProvider] Loaded ${_playlists.length} playlists after refresh',
    );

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

    // СИНХРОННО обновляем аудиосервис и ждем готовности
    if (_currentPlaylist != null) {
      debugPrint(
        '[AppProvider] Setting playlist in audio service: ${_currentPlaylist!.name}',
      );
      await _scheduleService.audioService.setPlaylist(_currentPlaylist!);

      // Ждем пока аудио будет готово к воспроизведению
      await _waitForAudioReady();
      debugPrint('[AppProvider] Audio service is ready for playback');
    }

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
        _isUserSelectedPlaylist = false; // Автоматический выбор по расписанию
      } else if (_playlists.isNotEmpty) {
        // Если нет активного по расписанию, берем первый доступный
        debugPrint(
          '[AppProvider] No active playlist found, using first available: ${_playlists.first.name}',
        );
        _currentPlaylist = _playlists.first;
        _isUserSelectedPlaylist = false; // Автоматический выбор
      } else {
        // Нет плейлистов вообще
        debugPrint('[AppProvider] No playlists available after refresh');
        _currentPlaylist = null;
        _isUserSelectedPlaylist = false;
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
        debugPrint('[AppProvider] Audio is ready for playback');
        return;
      }

      // Ждем 100ms перед следующей проверкой
      await Future.delayed(const Duration(milliseconds: 100));
      attempts++;
    }

    debugPrint('[AppProvider] Audio ready timeout after $maxAttempts attempts');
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
      _currentPlaylist = force;
      _isUserSelectedPlaylist = true; // Помечаем как пользовательский выбор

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
          if (downloadedCount > 0) {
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
      if (!_isUserSelectedPlaylist) {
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

  // Сброс пользовательского выбора (для автоматического переключения)
  void resetUserSelection() {
    _isUserSelectedPlaylist = false;
    debugPrint(
      '[AppProvider] User selection reset, enabling automatic playlist switching',
    );
  }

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
    notifyListeners();
  }

  // Приватные методы
  void _setLoading(bool loading) {
    _isLoading = loading;
    notifyListeners();
  }

  void _setError(String error) {
    _errorMessage = error;
    notifyListeners();
  }

  void _clearError() {
    _errorMessage = null;
    notifyListeners();
  }

  // Публичный метод для очистки ошибок
  void clearError() {
    _clearError();
  }

  // Добавить публичный метод для реакции на полную загрузку плейлиста
  void onPlaylistFullyDownloaded() {
    updateCurrentPlaylist();
    notifyListeners();
  }

  // Проверка, есть ли скачанные треки в плейлисте
  Future<bool> _checkPlaylistHasDownloadedTracks(Playlist playlist) async {
    try {
      for (final track in playlist.tracks) {
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          // Проверяем, существует ли файл
          final file = File(track.localPath!);
          if (await file.exists()) {
            debugPrint('[AppProvider] Found downloaded track: ${track.title}');
            return true;
          }
        }
      }
      return false;
    } catch (e) {
      debugPrint('[AppProvider] Error checking downloaded tracks: $e');
      return false;
    }
  }

  // Поиск любого плейлиста с скачанными треками
  Future<Playlist?> _findAnyAvailablePlaylistWithTracks() async {
    for (final playlist in _playlists) {
      final hasTracks = await _checkPlaylistHasDownloadedTracks(playlist);
      if (hasTracks) {
        return playlist;
      }
    }
    return null;
  }

  // Установка скелетона с таймаутом
  // Убираем старые методы - они больше не нужны
} // Добавляем недостающую закрывающую скобку для класса AppProvider
