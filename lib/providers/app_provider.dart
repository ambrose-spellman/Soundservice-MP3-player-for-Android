import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/schedule_service.dart' hide debugPrint;
import '../services/blacklist_service.dart';
import '../services/cache_service.dart' hide debugPrint;
import '../services/commercial_service.dart';
import '../models/playlist.dart';
import '../models/loading_stage.dart';
export '../models/loading_stage.dart';
import 'package:just_audio/just_audio.dart';
import 'dart:io'; // Added for File
import 'dart:async'; // Added for Timer
import 'managers/loading_state_manager.dart';
import 'managers/auth_manager.dart';

class AppProvider extends ChangeNotifier with WidgetsBindingObserver {
  final CommercialService _commercialService = CommercialService();
  late final ScheduleService _scheduleService;
  final BlacklistService _blacklistService = BlacklistService();
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;

  // ── App screen state (единый enum вместо 15+ boolean-флагов) ──
  AppScreen _currentScreen = AppScreen.splash;
  AppScreen get currentScreen => _currentScreen;

  // ── Auth state (delegated to AuthManager) ──
  late final AuthManager _authManager;
  String? get _authCode => _authManager.authCode;
  set _authCode(String? v) => _authManager.authCode = v;
  bool get _isAuthorized => _authManager.isAuthorized;
  set _isAuthorized(bool v) => _authManager.isAuthorized = v;

  // ── Информация об организации (получается с сервера через /schedule/settings) ──
  String? _pointName;   // org_name
  String? _orgAddress;  // org_address

  // ── Loading state (delegated to LoadingStateManager) ──
  late final LoadingStateManager _loadingState;

  // Delegate getters/setters for loading state
  bool get _isInitialLoading => _loadingState.isInitialLoading;
  set _isInitialLoading(bool v) => _loadingState.isInitialLoading = v;
  bool get _isSkeletonLoading => _loadingState.isSkeletonLoading;
  set _isSkeletonLoading(bool v) => _loadingState.isSkeletonLoading = v;
  bool _isPlaylistSwitching = false;
  bool _isRefreshingPlaylists = false;
  bool _isMegaPlaylistRefreshing = false;
  bool _isAddingToBlacklist = false;
  bool get _hasEmptyPlaylists => _loadingState.hasEmptyPlaylists;
  set _hasEmptyPlaylists(bool v) => _loadingState.hasEmptyPlaylists = v;
  bool get _hasNoActivePlaylists => _loadingState.hasNoActivePlaylists;
  set _hasNoActivePlaylists(bool v) => _loadingState.hasNoActivePlaylists = v;
  bool get _isLoadingFirstTracks => _loadingState.isLoadingFirstTracks;
  set _isLoadingFirstTracks(bool v) => _loadingState.isLoadingFirstTracks = v;
  int get _firstTracksDownloaded => _loadingState.firstTracksDownloaded;
  set _firstTracksDownloaded(int v) => _loadingState.firstTracksDownloaded = v;
  int get _firstTracksTotal => _loadingState.firstTracksTotal;
  set _firstTracksTotal(int v) => _loadingState.firstTracksTotal = v;
  int _lastMegaPlaylistTracksCount = 0;

  LoadingStage get _currentLoadingStage => _loadingState.currentLoadingStage;
  set _currentLoadingStage(LoadingStage v) => _loadingState.currentLoadingStage = v;

  // Delegate timing/timers
  DateTime? get _skeletonStartTime => _loadingState.skeletonStartTime;
  set _skeletonStartTime(DateTime? v) => _loadingState.skeletonStartTime = v;
  Timer? get _skeletonTimer => _loadingState.skeletonTimer;
  set _skeletonTimer(Timer? v) => _loadingState.skeletonTimer = v;
  Timer? get _trackLoadingTimer => _loadingState.trackLoadingTimer;
  set _trackLoadingTimer(Timer? v) => _loadingState.trackLoadingTimer = v;
  Timer?
  _blacklistLimitCheckTimer; // Таймер для проверки разблокировки лимита черного списка

  AppProvider() {
    // Инициализируем ScheduleService
    _scheduleService = ScheduleService();
    _loadingState = LoadingStateManager(_scheduleService, notifyListeners);
    _authManager = AuthManager(
      scheduleService: _scheduleService,
      commercialService: _commercialService,
      loadingState: _loadingState,
      notifyListeners: notifyListeners,
    );

    // Настраиваем централизованную обработку UnauthorizedException
    _setupUnauthorizedHandler();

    // Подписываемся на изменения в ScheduleService
    _scheduleService.addListener(_onScheduleServiceChanged);
    // Подписываемся на изменения в BlacklistService
    _blacklistService.addListener(_onBlacklistServiceChanged);
    // Подписываемся на изменения в CommercialService
    _commercialService.addListener(_onCommercialServiceChanged);

    // Запускаем периодическую проверку разблокировки лимита черного списка
    _startBlacklistLimitCheckTimer();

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
      // Сбрасываем этапы загрузки при переключении треков (не при начальной загрузке)
      if (_currentLoadingStage != LoadingStage.none &&
          _currentScreen == AppScreen.player) {
        _currentLoadingStage = LoadingStage.none;
        _isLoadingFirstTracks = false;
      }

      notifyListeners();
    };

    // Подписываемся на прогресс загрузки треков для отображения прогресс-бара
    _scheduleService.downloadProgressStream.listen((progressMap) {
      if (_currentLoadingStage == LoadingStage.downloadingTracks ||
          _isLoadingFirstTracks) {
        int totalDownloaded = 0;
        progressMap.forEach((_, count) => totalDownloaded += count);
        _firstTracksDownloaded = totalDownloaded.clamp(0, _firstTracksTotal);
        notifyListeners();
      }
    });

    // Устанавливаем callback для уведомления о переключении плейлиста по расписанию
    _scheduleService.onPlaylistSwitchedBySchedule = () {
      debugPrint('[AppProvider] Playlist switched by schedule');
      if (_currentScreen == AppScreen.player) {
        _isPlaylistSwitching = true;
        notifyListeners();
        // Скрываем через 2 секунды
        Timer(const Duration(seconds: 2), () {
          _isPlaylistSwitching = false;
          notifyListeners();
        });
      }
    };

    // Устанавливаем callback для уведомления о готовности плейлиста с 2 треками
    _scheduleService.onPlaylistReadyWithTwoTracks = () {
      debugPrint('[AppProvider] Playlist ready with 2 tracks');
      _firstTracksDownloaded = _firstTracksTotal;
      _isLoadingFirstTracks = false;
      notifyListeners();
    };

    // Устанавливаем callback для уведомления о начале загрузки
    _scheduleService.onDownloadStarted = () {
      debugPrint('[AppProvider] Download started, setting loading to true');
      _setLoading(true);
    };
  }

  void _setupUnauthorizedHandler() =>
      _authManager.setupUnauthorizedHandler(
        performLogout: _performAutomaticLogout,
      );

  Future<void> _performAutomaticLogout() async {
    await _authManager.performAutomaticLogout(
      cancelTimers: [
        () => _trackLoadingTimer?.cancel(),
        () => _skeletonTimer?.cancel(),
      ],
      setPlaylists: (v) => _playlists = v,
      setCurrentPlaylist: (v) => _currentPlaylist = v,
    );
    // Переключаемся на экран авторизации после logout
    _currentScreen = AppScreen.auth;
    _isInitialLoading = false;
    _isLoadingFirstTracks = false;
    _currentLoadingStage = LoadingStage.none;
    _loadingState.setLoading(false);
    notifyListeners();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loadingState.dispose();
    _blacklistLimitCheckTimer?.cancel();
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _blacklistService.removeListener(_onBlacklistServiceChanged);
    _commercialService.removeListener(_onCommercialServiceChanged);
    super.dispose();
  }

  DateTime? _backgroundedAt;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _backgroundedAt = DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      _onSystemResumed();
    }
  }

  void _onSystemResumed() {
    if (_currentScreen != AppScreen.player) return;

    final backgroundSec = _backgroundedAt != null
        ? DateTime.now().difference(_backgroundedAt!).inSeconds
        : 999;
    _backgroundedAt = null;

    // Краткое открытие (< 15с) — уведомление, переключение приложений, etc.
    // Пересборка движка не нужна, это только мешает воспроизведению.
    if (backgroundSec < 15) {
      debugPrint('[AppProvider] System resumed after ${backgroundSec}s — skipping engine recovery (brief)');
      _scheduleService.syncNtpTime().catchError(
        (e) => debugPrint('[AppProvider] NTP re-sync after resume failed: $e'),
      );
      return;
    }

    debugPrint('[AppProvider] System resumed after ${backgroundSec}s — recovering player');
    _scheduleService.audioService.recoverAfterSystemResume();
    _scheduleService.syncNtpTime().catchError(
      (e) => debugPrint('[AppProvider] NTP re-sync after resume failed: $e'),
    );
  }

  // Запуск таймера для проверки разблокировки лимита черного списка
  void _startBlacklistLimitCheckTimer() {
    _blacklistLimitCheckTimer?.cancel();
    // Проверяем каждую минуту, чтобы кнопка разблокировалась сразу после истечения часа
    _blacklistLimitCheckTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      // Проверяем, был ли лимит заблокирован и разблокировался ли он
      // isBlockedByLimit() вызывает _cleanOldTimestamps() внутри, поэтому проверяем дважды
      final wasBlocked = _blacklistService.isBlockedByLimit();
      // Подождать немного, чтобы _cleanOldTimestamps успел обновиться
      Future.delayed(const Duration(milliseconds: 100), () {
        final isBlocked = _blacklistService.isBlockedByLimit();

        // Если лимит разблокировался, обновляем UI
        if (wasBlocked && !isBlocked) {
          debugPrint('[AppProvider] Blacklist limit unblocked, updating UI');
          notifyListeners();
        }
      });
    });
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;

    // Обновляем текущий плейлист из ScheduleService
    final newActivePlaylist = _scheduleService.currentActivePlaylist;

    // ВАЖНО: Проверяем не только наличие активных плейлистов,
    // но и наличие треков в мега-плейлисте (минимум 2)
    // чтобы не показывать схлопнутый плеер без данных
    final megaPlaylistTracks = _scheduleService.megaPlaylistTracks;
    final currentTracksCount = megaPlaylistTracks.length;
    final hasActivePlaylists = newActivePlaylist != null;
    final hasEnoughTracks = currentTracksCount >= 2;
    final hasActiveNow = hasActivePlaylists && hasEnoughTracks;

    // ВАЖНО: Отслеживаем изменение количества треков для обновления состояния кнопки черного списка
    // Если количество треков изменилось и пересекло порог 15, принудительно обновляем UI
    final tracksCountChanged =
        currentTracksCount != _lastMegaPlaylistTracksCount;
    final previousCanAdd = _lastMegaPlaylistTracksCount > 15;
    final currentCanAdd = currentTracksCount > 15;
    final blacklistButtonStateChanged = previousCanAdd != currentCanAdd;

    // Сохраняем новое количество треков
    _lastMegaPlaylistTracksCount = currentTracksCount;

    // Если появились активные плейлисты И есть треки, сбрасываем флаги
    // НЕ сбрасываем флаг пока нет треков, чтобы не показывать пустой плеер
    if (hasActiveNow && (_hasNoActivePlaylists || _hasEmptyPlaylists)) {
      debugPrint(
        '[AppProvider] Active playlists with tracks detected, resetting flags',
      );
      final wasEmpty = _hasEmptyPlaylists;
      final wasNoActivePlaylists = _hasNoActivePlaylists;
      _hasNoActivePlaylists = false;
      _hasEmptyPlaylists = false;
      // Убеждаемся, что текущий плейлист обновлен
      if (_currentPlaylist == null ||
          _currentPlaylist!.id != newActivePlaylist.id) {
        _currentPlaylist = newActivePlaylist;
        debugPrint(
          '[AppProvider] Updated current playlist to: ${newActivePlaylist.name}',
        );
      }
      // Если плейлисты были пустыми ИЛИ не было активных по расписанию — перезапускаем воспроизведение
      // Это покрывает случай утреннего запуска: плейлисты есть, но ни один не был активен до начала расписания
      if ((wasEmpty || wasNoActivePlaylists) && megaPlaylistTracks.isNotEmpty) {
        debugPrint('[AppProvider] Playlists became active (wasEmpty=$wasEmpty, wasNoActive=$wasNoActivePlaylists) — restarting audio');
        unawaited(_restartAudioAfterEmpty(megaPlaylistTracks));
      }
    } else if (!hasActivePlaylists && _playlists.isNotEmpty) {
      // Если есть плейлисты с сервера, но нет активных - это нормально
      final wasNoActivePlaylists = _hasNoActivePlaylists;
      _hasNoActivePlaylists = true;
      debugPrint(
        '[AppProvider] No active playlists by schedule - setting no active playlists flag',
      );
      
      // ВАЖНО: Скрываем skeleton когда показалось, что нет активных плейлистов
      if (!wasNoActivePlaylists && _isSkeletonLoading) {
        _isSkeletonLoading = false;
        _setLoading(false);
        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (no active playlists shown) - Duration: ${skeletonDuration.inMilliseconds}ms',
          );
          _skeletonStartTime = null;
        }
      }
    } else if (hasActivePlaylists && !hasEnoughTracks) {
      // Если есть активные плейлисты, но еще нет треков - не сбрасываем флаг
      // чтобы не показывать схлопнутый плеер
      // Оставляем _hasNoActivePlaylists как есть (не меняем)
    }

    // Обновляем текущий плейлист
    _currentPlaylist = newActivePlaylist;

    // ВАЖНО: Всегда вызываем notifyListeners() для обновления UI,
    // особенно если изменилось состояние кнопки черного списка
    notifyListeners();

    // Дополнительно уведомляем, если изменилось состояние кнопки черного списка
    // Это гарантирует обновление кнопки даже если другие изменения не произошли
    if (blacklistButtonStateChanged) {
      debugPrint(
        '[AppProvider] Blacklist button state changed, forcing UI update',
      );
      // Небольшая задержка для гарантированного обновления UI
      Future.delayed(const Duration(milliseconds: 100), () {
        notifyListeners();
      });
    }
  }


  void _onBlacklistServiceChanged() {
    // ВАЖНО: При работе с черным списком НИКОГДА не показываем экраны онбординга
    // Принудительно устанавливаем loading stage в none перед обработкой изменения черного списка
    if (_currentLoadingStage != LoadingStage.none && !_isInitialLoading) {
      debugPrint(
        '[AppProvider] Blacklist changed: forcing loading stage to none (was: $_currentLoadingStage)',
      );
      _currentLoadingStage = LoadingStage.none;
    }

    // Перефильтровываем треки в текущем плейлисте при изменении черного списка
    // Только если онбординг не идет (isInitialLoading = false)
    if (_currentPlaylist != null && !_isInitialLoading) {
      debugPrint('[AppProvider] Blacklist changed, refiltering playlist');
      _scheduleService.audioService.refilterCurrentPlaylist();
    } else {
      debugPrint(
        '[AppProvider] Blacklist changed, but skipping refilter (initial loading: $_isInitialLoading, playlist: ${_currentPlaylist != null})',
      );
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
      // debugPrint(
      //   '[AppProvider] Checking playlist: ${playlist.name} (ID: ${playlist.id})',
      // );
      // debugPrint(
      //   '[AppProvider] Is different from current: ${playlist.id != currentPlaylist.id}',
      // );
      // debugPrint(
      //   '[AppProvider] Has available tracks: ${_hasAvailableTracks(playlist)}',
      // );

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
  bool get isLoading => _loadingState.isLoading;
  bool get isAuthorized => _isAuthorized;
  bool get isInitialLoading => _isInitialLoading;
  bool get isApiLoading => _loadingState.isApiLoading;
  bool get isPlaylistLoading => _isSkeletonLoading;
  bool get isPlaylistSwitching => _isPlaylistSwitching;
  bool get isRefreshingPlaylists => _isRefreshingPlaylists;
  bool get isMegaPlaylistRefreshing => _isMegaPlaylistRefreshing;
  bool get isAuthenticated => _isAuthorized;
  String? get authCode => _authCode;
  String? get pointName => _pointName;
  String? get orgAddress => _orgAddress;
  String? get errorMessage => _loadingState.errorMessage;
  List<Playlist> get playlists => _playlists;
  List<Track> get megaPlaylistTracks =>
      List.unmodifiable(_scheduleService.megaPlaylistTracks);
  Future<void> refreshMegaPlaylist() async {
    if (_isMegaPlaylistRefreshing) {
      debugPrint(
        '[AppProvider] Mega playlist refresh already in progress, skipping manual request',
      );
      return;
    }

    _isMegaPlaylistRefreshing = true;
    notifyListeners();

    try {
      debugPrint('[AppProvider] Manual mega playlist refresh started');
      await _scheduleService.refreshMegaPlaylistManually();
      await _scheduleService.audioService.refreshDownloadedTracks();
      debugPrint(
        '[AppProvider] Manual mega playlist refresh completed (${_scheduleService.megaPlaylistTracks.length} tracks)',
      );
    } catch (e, stackTrace) {
      debugPrint('[AppProvider] Error refreshing mega playlist manually: $e');
      debugPrint(stackTrace.toString());
    } finally {
      _isMegaPlaylistRefreshing = false;
      notifyListeners();
    }
  }

  List<Track> get playbackHistory {
    final historyIds = _scheduleService.audioService.playedTracksHistoryIds;
    final historyPosition =
        _scheduleService.audioService.currentHistoryPosition;

    if (historyIds.isEmpty) return const <Track>[];

    // ВАЖНО: Возвращаем историю в обратном порядке (последние треки первыми)
    // и не фильтруем повторяющиеся треки - каждый раз когда трек играл,
    // он должен быть отдельной записью в истории
    final historyTracks = <Track>[];

    for (final trackId in historyIds.reversed) {
      final track = _scheduleService.getTrackById(trackId);
      if (track != null) {
        // Добавляем все треки, включая повторяющиеся - это реальная история воспроизведения
        historyTracks.add(track);
      }
    }

    final currentTrack = _scheduleService.audioService.currentTrack;
    final hasActiveHistoryNavigation = historyPosition != null;

    // ВАЖНО: Текущий трек добавляем только если мы не в режиме навигации по истории
    // и только если он еще не был добавлен в историю через playedTracksHistoryIds
    if (currentTrack != null && !hasActiveHistoryNavigation) {
      // Проверяем, был ли текущий трек уже добавлен в историю
      // (он должен быть первым в истории, если только что начал играть)
      final isCurrentAlreadyInHistory =
          historyTracks.isNotEmpty && historyTracks.first.id == currentTrack.id;

      if (!isCurrentAlreadyInHistory) {
        // Добавляем текущий трек в начало истории только если его там еще нет
        historyTracks.insert(0, currentTrack);
      }
    }

    return List.unmodifiable(historyTracks);
  }

  // Получение только активных плейлистов (для интерфейса)
  List<Playlist> get activePlaylists {
    final now = _scheduleService.getNowSynced();
    return _playlists.where((playlist) => playlist.isActiveAt(now)).toList();
  }

  Playlist? get currentPlaylist => _currentPlaylist;
  Track? get currentTrack => _scheduleService.audioService.currentTrack;

  // Получение названия текущего плейлиста с поддержкой множественных плейлистов
  String get currentPlaylistName =>
      _scheduleService.audioService.currentPlaylistName;
  ScheduleService get scheduleService => _scheduleService;
  BlacklistService get blacklistService => _blacklistService;

  /// Скорость последнего скачивания в байт/сек (0 = ещё не измерена)
  int get downloadSpeedBytesPerSecond =>
      _scheduleService.cacheService.downloadSpeedBytesPerSecond;

  /// true = медленный интернет (< 100 KB/s), влияет на порог треков
  bool get isSlowNetwork =>
      downloadSpeedBytesPerSecond > 0 &&
      downloadSpeedBytesPerSecond < 100 * 1024;
  CommercialService get commercialService => _commercialService;
  // Удален геттер isUserSelectedPlaylist - плейлисты переключаются только по расписанию
  bool get isSkeletonLoading => _isSkeletonLoading;
  bool get isAddingToBlacklist => _isAddingToBlacklist;
  bool get hasEmptyPlaylists => _hasEmptyPlaylists;
  bool get hasNoActivePlaylists => _hasNoActivePlaylists;
  bool get isLoadingFirstTracks => _isLoadingFirstTracks;
  int get firstTracksDownloaded => _firstTracksDownloaded;
  int get firstTracksTotal => _firstTracksTotal;
  LoadingStage get currentLoadingStage => _currentLoadingStage;

  // Получение количества треков в мега-плейлисте (для проверки возможности добавления в черный список)
  int get megaPlaylistTracksCount {
    return _scheduleService.megaPlaylistTracks.length;
  }

  // Проверка, можно ли добавлять в черный список (нужно больше 15 треков в мега-плейлисте)
  // Проверяем мега-плейлист, так как это основной источник треков
  // Также проверяем лимит добавлений за час
  bool get canAddToBlacklist {
    const minTracksRequired = 15;
    final hasEnoughTracks = megaPlaylistTracksCount > minTracksRequired;
    final isNotBlockedByLimit = !_blacklistService.isBlockedByLimit();
    return hasEnoughTracks && isNotBlockedByLimit;
  }

  // Получение сообщения об ошибке лимита (для отображения в UI)
  String? get blacklistLimitMessage {
    if (_blacklistService.isBlockedByLimit()) {
      return _blacklistService.getLimitErrorMessage();
    }
    return null;
  }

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
  Future<bool> checkAuthorization(String code) =>
      _authManager.checkAuthorization(code);

  // ══════════════════════════════════════════════════════════════════
  // ИНИЦИАЛИЗАЦИЯ — Новый упрощённый flow:
  // Splash (1.5с) → Auth (если нужно) → Loading (прогресс) → Player
  // ══════════════════════════════════════════════════════════════════

  /// Главная точка входа — вызывается при создании AppProvider.
  Future<void> initialize() async {
    debugPrint('[AppProvider] ===== INITIALIZE STARTED =====');
    WidgetsBinding.instance.addObserver(this);
    _clearError();

    // 1. Показываем splash screen
    _currentScreen = AppScreen.splash;
    _isInitialLoading = true;
    notifyListeners();

    // 2. Загружаем blacklist + NTP (параллельно с показом splash)
    await _loadBlacklistAndSyncTime();
    debugPrint('[AppProvider] NTP+blacklist done, reading prefs...');

    // 4. Проверяем сохранённый код и токен
    final prefs = await SharedPreferences.getInstance();
    debugPrint('[AppProvider] SharedPreferences ready');
    final savedCode = prefs.getString('auth_code');
    debugPrint('[AppProvider] savedCode=${savedCode != null ? "present" : "null"}');

    // Загружаем сохранённые данные организации
    _pointName = prefs.getString('point_name');
    _orgAddress = prefs.getString('org_address');

    // Autostart: читаем кешированное значение из prefs — без вызова schtasks/reg при каждом старте.
    // schtasks на слабом железе (Atom+eMMC) вызывает дедлок если запускается параллельно.
    // Реальная проверка делается лениво при открытии настроек через refreshAutostartState().
    if (Platform.isWindows) {
      _autostartEnabled = prefs.getBool('autostart_enabled') ?? false;
    }
    if (Platform.isAndroid) {
      await _loadAndroidAutostart();
    }

    // Восстанавливаем токен и устанавливаем его в ApiService
    final savedToken = prefs.getString('auth_token');
    if (savedToken != null) {
      _authManager.token = savedToken;
      _scheduleService.apiService.setToken(savedToken);
      debugPrint('[AppProvider] Restored auth token from prefs');
    }
    debugPrint('[AppProvider] Prefs read done, token=${savedToken != null ? "present" : "null"}');

    if (savedCode == null) {
      // Первый запуск без кода — показываем splash минимум 1.5с для брендинга
      await Future.delayed(const Duration(milliseconds: 1500));
    }

    if (savedCode != null) {
      debugPrint('[AppProvider] Found saved code, starting initialization');
      // Если нет токена (обновление с старой версии) — получаем новый токен по сохранённому коду
      if (savedToken == null) {
        debugPrint('[AppProvider] No saved token (old app version?), re-authenticating...');
        try {
          final success = await _authManager.checkAuthorization(savedCode);
          if (success && _authManager.token != null) {
            await prefs.setString('auth_token', _authManager.token!);
            debugPrint('[AppProvider] New token obtained and saved');
          }
        } catch (e) {
          debugPrint('[AppProvider] Could not obtain token for saved code: $e');
        }
      }
      await _initializeApp(savedCode, isSavedCode: true);
    } else {
      // Нет кода — показываем экран авторизации
      debugPrint('[AppProvider] No saved code, showing auth screen');
      _currentScreen = AppScreen.auth;
      _isInitialLoading = false;
      notifyListeners();
    }
    debugPrint('[AppProvider] ===== INITIALIZE FINISHED =====');
  }

  /// Вызывается из AuthScreen после ввода кода пользователем.
  Future<bool> authenticateAndInitialize(String code) async {
    _clearError();
    _setLoading(true);

    try {
      // 1. Проверяем авторизацию через API
      final isAuth = await checkAuthorization(code);
      if (!isAuth) {
        _setLoading(false);
        return false;
      }

      // 2. Запускаем основную инициализацию
      final result = await _initializeApp(code, isSavedCode: false);
      return result;
    } catch (e) {
      debugPrint('[AppProvider] Error in authenticateAndInitialize: $e');
      if (_isDisposalError(e)) return false;
      _setError('Ошибка авторизации. Проверьте код и соединение');
      _currentScreen = AppScreen.auth;
      _setLoading(false);
      notifyListeners();
      return false;
    }
  }

  /// Получает информацию об организации с сервера и сохраняет локально.
  /// Вызывается после успешной авторизации, не блокирует основной поток.
  Future<void> _fetchAndSaveOrgInfo() async {
    try {
      final data = await _scheduleService.apiService.getSettings();
      if (data == null) return;

      final prefs = await SharedPreferences.getInstance();
      bool changed = false;

      // org_name (название точки вещания)
      for (final key in ['org_name', 'name', 'channel_name', 'point_name', 'shop_name', 'title']) {
        final value = data[key];
        if (value is String && value.isNotEmpty) {
          _pointName = value;
          await prefs.setString('point_name', value);
          changed = true;
          debugPrint('[AppProvider] org_name saved: $value');
          break;
        }
      }

      // org_address (адрес точки)
      final address = data['org_address'];
      if (address is String && address.isNotEmpty) {
        _orgAddress = address;
        await prefs.setString('org_address', address);
        changed = true;
        debugPrint('[AppProvider] org_address saved: $address');
      }

      if (changed) notifyListeners();
    } catch (e) {
      debugPrint('[AppProvider] Failed to fetch org info: $e');
    }
  }

  /// Единый метод инициализации (заменяет initializeWithSavedCode + initializeWithCode).
  Future<bool> _initializeApp(String code, {required bool isSavedCode}) async {
    try {
      debugPrint('[AppProvider] _initializeApp started (isSavedCode: $isSavedCode)');

      // 1. Показать экран загрузки.
      // При перезапуске с сохранённым кодом (isSavedCode=true) оставляем splash — загрузка
      // из кеша занимает 1-2с, loading screen при этом выглядит как лишний шаг для пользователя.
      if (!isSavedCode) {
        _currentScreen = AppScreen.loading;
        _currentLoadingStage = LoadingStage.checkingPlaylists;
        _isInitialLoading = true;
        notifyListeners();
      }

      // 2. Инициализировать ScheduleService
      final success = await _scheduleService.initialize(
        code,
        checkAuth: !isSavedCode,
      );

      if (!success) {
        debugPrint('[AppProvider] ScheduleService init failed');
        if (isSavedCode) {
          // Нет кэша и нет интернета — показываем auth с понятным сообщением
          _setError('Нет кэшированных данных. Подключитесь к интернету для загрузки плейлистов');
        } else {
          _setError('Не удалось загрузить плейлисты, проверьте подключение');
        }
        _isAuthorized = false;
        _currentScreen = AppScreen.auth;
        _isInitialLoading = false;
        _setLoading(false);
        notifyListeners();
        return false;
      }

      // 3. Сохранить код + авторизацию
      _authCode = code;
      _isAuthorized = true;
      _playlists = _scheduleService.playlists;
      _scheduleService.finishInitialization();

      if (!isSavedCode) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);
        // Сохраняем токен, полученный при авторизации
        if (_authManager.token != null) {
          await prefs.setString('auth_token', _authManager.token!);
          debugPrint('[AppProvider] Token saved to prefs');
        }
      }

      // Получаем информацию об организации с сервера в фоне (не блокирует загрузку)
      _fetchAndSaveOrgInfo();

      // 4. Ждём пока мега-плейлист построится из кеша (фоновый процесс в ScheduleService).
      // Это предотвращает 30-секундный freeze на экране загрузки при перезапуске приложения.
      // Устанавливаем total заранее чтобы прогресс-бар показывался уже на этом этапе.
      _currentLoadingStage = LoadingStage.checkingPlaylists;
      _isLoadingFirstTracks = true;
      _firstTracksDownloaded = 0;
      _firstTracksTotal = _scheduleService.minTracksBeforePlay;
      notifyListeners();
      await _scheduleService.buildMegaPlaylistFromCache();

      // 5. Скачивание первых треков
      _currentLoadingStage = LoadingStage.downloadingTracks;
      notifyListeners();

      // 5. Настройка плеера (скачивание, мега-плейлист, и т.д.)
      await _setupPlayerAfterAuth();

      // 6. Готово — показываем плеер
      // Проверяем: мог сработать auto-logout во время инициализации (race condition)
      if (!_isAuthorized) {
        debugPrint('[AppProvider] Auth revoked during init (auto-logout), aborting screen transition');
        return false;
      }
      _currentScreen = AppScreen.player;
      _currentLoadingStage = LoadingStage.none;
      _isLoadingFirstTracks = false;
      _isInitialLoading = false;
      _setLoading(false);
      notifyListeners();

      // 7. Автозапуск ПОСЛЕ смены экрана — плеер уже виден пользователю
      if (!_hasNoActivePlaylists && !_scheduleService.audioService.isPausedByUser) {
        await _autoStartPlayer();
      }

      // 8. Проверяем и мигрируем автозапуск в фоне — уже после показа плеера.
      // Не блокирует старт, не конкурирует с другими schtasks-вызовами.
      if (Platform.isWindows) {
        unawaited(fixAutostartPathIfNeeded().then((_) => refreshAutostartState()));
      }

      // 9. Удаляем устаревшую папку audio_cache (старая структура, одноразово).
      unawaited(_scheduleService.cacheService.cleanOldAudioCache());

      debugPrint('[AppProvider] _initializeApp completed successfully');
      return true;
    } catch (e) {
      debugPrint('[AppProvider] Error in _initializeApp: $e');
      if (_isDisposalError(e)) return false;

      if (isSavedCode) {
        // Проверяем, является ли ошибка связанной с недействительным кодом
        if (e.toString().contains('401') ||
            e.toString().contains('403') ||
            e.toString().contains('404') ||
            e.toString().contains('Неверный код') ||
            e.toString().contains('код доступа')) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove('auth_code');
          _setError('Код доступа недействителен, введите новый код');
        } else {
          _setError('Ошибка загрузки данных, проверьте интернет и попробуйте войти заново');
        }
      } else {
        _setError('Ошибка инициализации приложения. Попробуйте позже');
      }

      _isAuthorized = false;
      _currentScreen = AppScreen.auth;
      _isInitialLoading = false;
      _setLoading(false);
      notifyListeners();
      return false;
    }
  }

  /// Загрузка blacklist и NTP-синхронизация (вызывается из initialize).
  Future<void> _loadBlacklistAndSyncTime() async {
    await _blacklistService.loadBlacklist();
    try {
      await _scheduleService.syncNtpTime().timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          throw TimeoutException('NTP sync timeout', const Duration(seconds: 10));
        },
      );
    } catch (e) {
      debugPrint('[AppProvider] NTP sync failed: $e, using device time');
    }
  }

  /// Проверяет, является ли ошибка "app disposal" (закрытие приложения).
  bool _isDisposalError(Object e) {
    final msg = e.toString();
    return msg.contains('Cannot add new events after calling close') ||
        msg.contains('StateError') ||
        msg.contains('disposed') ||
        msg.contains('closed');
  }

  // Обратная совместимость: старый публичный метод
  Future<bool> initializeWithCode(String code, {bool showErrors = true}) =>
      authenticateAndInitialize(code);

  // Настройка плеера после инициализации (упрощённая версия)
  Future<void> _setupPlayerAfterAuth() async {
    debugPrint('[AppProvider] _setupPlayerAfterAuth started');

    // 1. Выбираем и настраиваем плейлист (мега-плейлист)
    await _selectAndSetupPlaylist();

    // Если нет активных плейлистов — завершаем (плеер покажет "нет активных плейлистов")
    if (_hasEmptyPlaylists || _hasNoActivePlaylists) {
      debugPrint('[AppProvider] No active playlists, finishing setup');
      return;
    }

    // 2. Ждём скачивания первых N треков (макс 10 минут)
    await _waitForFirstTracks();

    // 3. "Подготавливаем плеер" — ждём инициализации трека в аудио-движке
    _currentLoadingStage = LoadingStage.mixingTracks;
    _isLoadingFirstTracks = false;
    notifyListeners();

    await _waitForTrackInitialization();

    debugPrint('[AppProvider] _setupPlayerAfterAuth completed');
  }

  /// Ждёт скачивания первых N треков, обновляя прогресс на экране загрузки.
  /// Таймаут: 10 минут (достаточно даже при очень медленном интернете ~50 KB/s).
  /// Порог N берётся из [_scheduleService.minTracksBeforePlay] и может измениться
  /// после замера скорости первого скачивания.
  Future<void> _waitForFirstTracks() async {
    const maxWaitMs = 600000; // 10 минут
    const pollIntervalMs = 200;
    final maxAttempts = maxWaitMs ~/ pollIntervalMs;

    // Если fast-path уже завершил загрузку (треки были в кеше) — выходим сразу
    if (!_isLoadingFirstTracks) {
      debugPrint('[AppProvider] _waitForFirstTracks: уже готово (fast-path), пропускаем');
      return;
    }

    // Если мега-плейлист уже построен из кеша (fallback после таймаута API/сети),
    // не задерживаем сплеш — начинаем с тем что есть, остальное докачается в фоне
    final cachedMegaTracks = _scheduleService.megaPlaylistTracks;
    if (cachedMegaTracks.isNotEmpty) {
      debugPrint('[AppProvider] _waitForFirstTracks: кеш готов (${cachedMegaTracks.length} треков), пропускаем ожидание сети');
      return;
    }

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      // Если сброшен извне (onPlaylistReadyWithTwoTracks, hideDownloadingTracksStageIfReady) — выходим
      if (!_isLoadingFirstTracks) {
        debugPrint('[AppProvider] _waitForFirstTracks: флаг сброшен на итерации $attempt, выходим досрочно');
        return;
      }

      // Обновляем целевое значение — оно может измениться после замера скорости
      final target = _scheduleService.minTracksBeforePlay;
      _firstTracksTotal = target;

      final downloaded = _countDownloadedTracks();
      _firstTracksDownloaded = downloaded.clamp(0, target);
      notifyListeners();

      if (_firstTracksDownloaded >= target) {
        debugPrint('[AppProvider] First tracks ready ($_firstTracksDownloaded/$target)');
        return;
      }

      await Future.delayed(const Duration(milliseconds: pollIntervalMs));
    }

    debugPrint('[AppProvider] First tracks download timeout after 10 minutes');
  }

  /// Подсчитывает количество скачанных треков для текущего/активных плейлистов.
  int _countDownloadedTracks() {
    final target = _scheduleService.minTracksBeforePlay;

    // Мега-плейлист — наиболее точный источник: построен только из реально
    // закешированных файлов. Если он уже заполнен (даже пока крутится
    // _waitForFirstTracks), используем его длину напрямую.
    final megaTracks = _scheduleService.megaPlaylistTracks;
    if (megaTracks.isNotEmpty) return megaTracks.length;

    // id == -1 это виртуальный мега-плейлист — счётчик скачивания для него не ведётся,
    // поэтому для него используем активные плейлисты (как для случая без текущего плейлиста)
    if (_currentPlaylist != null && _currentPlaylist!.id != -1) {
      return _scheduleService.getPlaylistDownloadedCount(_currentPlaylist!.id);
    }
    int total = 0;
    final active = _playlists
        .where((p) => p.isActiveAt(_scheduleService.getNowSynced()))
        .toList();
    for (final p in active) {
      total += _scheduleService.getPlaylistDownloadedCount(p.id);
      if (total >= target) break;
    }
    return total;
  }

  /// Ждёт инициализации трека в аудио-движке (макс 10 секунд).
  Future<void> _waitForTrackInitialization() async {
    final audioService = _scheduleService.audioService;
    const maxWaitMs = 10000;
    const pollIntervalMs = 100;
    final maxAttempts = maxWaitMs ~/ pollIntervalMs;

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      final track = audioService.currentTrack;
      final state = audioService.playerState;
      if (track != null &&
          (state.processingState == ProcessingState.ready ||
              state.processingState == ProcessingState.completed)) {
        return;
      }
      await Future.delayed(const Duration(milliseconds: pollIntervalMs));
    }
    debugPrint('[AppProvider] Track initialization timeout (10s)');
  }

  /// Перезапускает воспроизведение после того как плейлисты были полностью удалены и добавлены заново.
  Future<void> _restartAudioAfterEmpty(List<Track> megaPlaylistTracks) async {
    try {
      final megaPlaylist = Playlist(
        id: -1,
        name: 'Mega Playlist',
        startTime: '00:00',
        endTime: '23:59',
        days: [1, 2, 3, 4, 5, 6, 7],
        startDate: '',
        endDate: '',
        tracks: megaPlaylistTracks,
      );
      _currentPlaylist = megaPlaylist;
      await _scheduleService.audioService.setPlaylist(
        megaPlaylist,
        isInitialization: true,
        useExistingShuffle: true,
      );
      // Ждём инициализации трека
      await _waitForTrackInitialization();
      if (_scheduleService.audioService.currentTrack != null) {
        // Сбрасываем isPausedByUser: переход "нет расписания → активно" —
        // это системное событие, старая пауза пользователя относилась к другому контексту
        _scheduleService.audioService.clearPausedByUser();
        await _scheduleService.audioService.play();
        debugPrint('[AppProvider] Audio restarted after playlists restored');
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[AppProvider] Error restarting audio after empty: $e');
    }
  }

  /// Автозапуск плеера.
  Future<void> _autoStartPlayer() async {
    final audioService = _scheduleService.audioService;

    // Ждём инициализации трека (макс 5с)
    for (int i = 0; i < 50; i++) {
      if (audioService.currentTrack != null) break;
      await Future.delayed(const Duration(milliseconds: 100));
    }

    if (audioService.currentTrack != null) {
      try {
        await audioService.play();
        debugPrint('[AppProvider] Player auto-started');
        notifyListeners();
      } catch (e) {
        debugPrint('[AppProvider] Error auto-starting player: $e');
      }
    }
  }

  // Выбор и настройка плейлиста (теперь используем мега-плейлист)
  Future<void> _selectAndSetupPlaylist() async {

    if (_playlists.isNotEmpty) {
      // Сбрасываем флаги
      _hasEmptyPlaylists = false;
      // ВАЖНО: НЕ ставим _hasNoActivePlaylists = false здесь, потому что
      // если есть плейлисты с сервера, но они не активны по расписанию - это нормально
      // _hasNoActivePlaylists должен быть true ТОЛЬКО если плейлистов нет с сервера вообще

      // Проверяем, есть ли активные плейлисты
      final activePlaylists = _playlists
          .where(
            (playlist) => playlist.isActiveAt(_scheduleService.getNowSynced()),
          )
          .toList();

      if (activePlaylists.isEmpty) {
        // Если нет активных по расписанию, устанавливаем флаг
        // Это нормальная ситуация - плейлисты есть с сервера, но не активны сейчас по расписанию
        _hasNoActivePlaylists = true;
        debugPrint(
          '[AppProvider] No active playlists by schedule - setting no active playlists flag',
        );
      } else {
        debugPrint(
          '[AppProvider] Found ${activePlaylists.length} active playlists for mega playlist',
        );

        // Мега-плейлист уже должен быть готов (buildMegaPlaylistFromCache ждал его).
        // Короткое ожидание только как страховка на случай гонки.
        debugPrint('[AppProvider] Checking mega playlist...');

        int attempts = 0;
        const maxAttempts = 20; // 20 попыток * 100ms = 2 секунды (страховка)
        List<Track> megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

        while (megaPlaylistTracks.isEmpty && attempts < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
          megaPlaylistTracks = _scheduleService.megaPlaylistTracks;
          attempts++;

          if (attempts % 10 == 0) {
            debugPrint(
              '[AppProvider] Still waiting for mega playlist... (${attempts * 100}ms)',
            );
          }
        }

        // Проверяем, сколько треков уже есть в кеше для активных плейлистов
        // Используем количество треков в мега-плейлисте (они уже проверены на наличие в кеше)
        int totalDownloadedTracks = megaPlaylistTracks.length;

        // Если мега-плейлист пустой, проверяем напрямую через кеш-сервис
        if (totalDownloadedTracks == 0) {
          for (final playlist in activePlaylists) {
            // Проверяем каждый трек плейлиста на наличие в кеше
            int cachedCount = 0;
            for (final track in playlist.tracks) {
              final isCached = await _scheduleService.cacheService
                  .isTrackCached(track.id);
              if (isCached) {
                cachedCount++;
              }
              // Ограничиваем проверку до 2 треков для ускорения
              if (cachedCount >= 2) break;
            }
            totalDownloadedTracks += cachedCount;
            if (totalDownloadedTracks >= 2) break;
          }
        }

        debugPrint(
          '[AppProvider] Total downloaded tracks across all active playlists: $totalDownloadedTracks',
        );

        // Обновляем прогресс загрузки (этап 2 уже активен в _setupPlayerAfterAuth)
        _firstTracksDownloaded = totalDownloadedTracks.clamp(
          0,
          _firstTracksTotal,
        );
        notifyListeners();

        debugPrint(
          '[AppProvider] Track download progress: $totalDownloadedTracks/$_firstTracksTotal',
        );

        // Если уже есть минимум 2 трека в кеше - можем завершить этап загрузки быстрее
        if (totalDownloadedTracks >= 2 && megaPlaylistTracks.isNotEmpty) {
          debugPrint(
            '[AppProvider] Already have $totalDownloadedTracks tracks in cache',
          );
          // Обновляем прогресс на максимум
          _firstTracksDownloaded = _firstTracksTotal;
          _isLoadingFirstTracks = false;
          notifyListeners();
        }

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
          // ВАЖНО: НЕ запускаем плеер здесь - это будет сделано в onPlaylistReadyWithTwoTracks
          // после того, как первые треки будут загружены и трек инициализирован в плеере
          debugPrint(
            '[AppProvider] Mega playlist setup completed with ${megaPlaylistTracks.length} tracks',
          );

          // Если треки уже были в кеше и мы пропустили этап загрузки,
          // сразу переходим к финальному этапу и запускаем плеер
          if (!_isLoadingFirstTracks && totalDownloadedTracks >= 2) {
            debugPrint(
              '[AppProvider] Tracks already in cache ($totalDownloadedTracks tracks), proceeding to player immediately',
            );

            // ВАЖНО: Сразу скрываем экран загрузки, если треки уже в кеше
            _currentLoadingStage = LoadingStage.none;
            _isLoadingFirstTracks = false;
            _firstTracksDownloaded = _firstTracksTotal;
            notifyListeners();
            debugPrint(
              '[AppProvider] Loading screen hidden immediately (tracks from cache)',
            );

            // Ждем инициализации трека в плеере
            await _waitForTrackInitialization();
          }
        } else {
          // Мега-плейлист пустой - проверяем, есть ли треки в кеше
          // Если есть - показываем плеер, если нет - показываем прогресс загрузки
          debugPrint(
            '[AppProvider] Mega playlist is empty, checking cache for tracks...',
          );

          if (totalDownloadedTracks >= 2) {
            // Треки есть в кеше, но мега-плейлист не создался - создаем его заново
            debugPrint(
              '[AppProvider] Found $totalDownloadedTracks tracks in cache, recreating mega playlist...',
            );
            // Принудительно обновляем прогресс плейлистов чтобы мега-плейлист мог обновиться
            // Вызываем refreshAllPlaylistsCacheStatus который обновит все плейлисты
            await _scheduleService.refreshAllPlaylistsCacheStatus();
            // Затем обновляем мега-плейлист через refreshDownloadedTracks
            await _scheduleService.audioService.refreshDownloadedTracks();
            // Даем время на обновление
            await Future.delayed(const Duration(milliseconds: 300));
            megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

            if (megaPlaylistTracks.isNotEmpty) {
              // Создаем виртуальный плейлист для мега-треков
              final megaPlaylist = Playlist(
                id: -1,
                name: 'Mega Playlist',
                startTime: '00:00',
                endTime: '23:59',
                days: [1, 2, 3, 4, 5, 6, 7],
                startDate: '',
                endDate: '',
                tracks: megaPlaylistTracks,
              );

              _currentPlaylist = megaPlaylist;
              await _scheduleService.audioService.setPlaylist(
                megaPlaylist,
                isInitialization: true,
                useExistingShuffle: true,
              );

              // Переходим к финальному этапу
              _isLoadingFirstTracks = false;
              _firstTracksDownloaded = _firstTracksTotal;
              _currentLoadingStage = LoadingStage.ready;
              notifyListeners();
              await Future.delayed(const Duration(milliseconds: 500));
              _currentLoadingStage = LoadingStage.none;
              notifyListeners();

              // Ждем инициализации трека в плеере
              await _waitForTrackInitialization();
            } else {
              // Треки не нашлись даже после пересоздания - продолжаем показывать прогресс
              // Этап downloadingTracks уже установлен в _setupPlayerAfterAuth
              _firstTracksDownloaded = totalDownloadedTracks.clamp(
                0,
                _firstTracksTotal,
              );
              _isLoadingFirstTracks =
                  _firstTracksDownloaded < _firstTracksTotal;
              notifyListeners();
            }
          } else {
            // Треков нет в кеше - продолжаем показывать прогресс загрузки
            // Этап downloadingTracks уже установлен в _setupPlayerAfterAuth
            _firstTracksDownloaded = totalDownloadedTracks.clamp(
              0,
              _firstTracksTotal,
            );
            _isLoadingFirstTracks = _firstTracksDownloaded < _firstTracksTotal;
            notifyListeners();
          }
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

      // Очищаем черный список
      try {
        await _blacklistService.clearBlacklist();
        debugPrint('[AppProvider] Blacklist cleared during logout');
      } catch (e) {
        debugPrint('[AppProvider] Error clearing blacklist: $e');
      }

      // Сбрасываем состояние добавления в черный список
      _isAddingToBlacklist = false;

      // Затем очищаем состояние AppProvider
      _isAuthorized = false;
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;

      // Переключаем экран на авторизацию
      _currentScreen = AppScreen.auth;

      // Отменяем все таймеры
      _trackLoadingTimer?.cancel();
      _skeletonTimer?.cancel();

      // Очищаем ошибки при logout
      _clearError();

      // Очищаем токен из ApiService
      _authManager.token = null;
      _scheduleService.apiService.setToken(null);

      // Удаляем сохранённые данные
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');
      await prefs.remove('auth_token');
      await prefs.remove('point_name');
      await prefs.remove('org_address');
      _pointName = null;
      _orgAddress = null;

      notifyListeners();
    } catch (e) {
      _setError('Ошибка выхода: $e');
    } finally {
      _setLoading(false);
    }
  }

  // ===== АВТОЗАПУСК (только Windows, через Task Scheduler с задержкой) =====

  // Task Scheduler: задержка 60с даёт Windows время полностью загрузиться.
  // На слабом железе (Atom, eMMC) без задержки реестр/аудио ещё не готовы.
  static const _taskName = 'SoundService';
  static const _startupDelaySec = 60; // ISO 8601: PT60S

  // Обратная совместимость: старый ключ реестра (для миграции старых установок)
  static const _regRunKey =
      r'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';
  static const _regValueName = 'Sound Service';

  bool _autostartEnabled = false;

  // ── Cache size ──────────────────────────────────────────────────────────
  int _cacheSizeBytes = 0;
  int get cacheSizeBytes => _cacheSizeBytes;

  Future<void> refreshCacheSize() async {
    final size = await _scheduleService.cacheService.getCacheSizeBytes();
    if (size != _cacheSizeBytes) {
      _cacheSizeBytes = size;
      notifyListeners();
    }
  }
  bool get autostartEnabled => _autostartEnabled;

  /// Проверяет, включён ли автозапуск (читает реестр напрямую).
  static const _regTimeout = Duration(seconds: 5);

  /// Реальная проверка наличия задачи — вызывается лениво из Settings, не при старте.
  Future<bool> isAutostartEnabled() async {
    if (!Platform.isWindows) return false;
    try {
      final task = await Process.run(
        'schtasks', ['/query', '/tn', _taskName],
      ).timeout(_regTimeout);
      if (task.exitCode == 0) return true;
      // Обратная совместимость: старый ключ реестра
      final reg = await Process.run(
        'reg', ['query', _regRunKey, '/v', _regValueName],
      ).timeout(_regTimeout);
      return reg.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Обновляет _autostartEnabled через реальную проверку (для Settings-экрана).
  Future<void> refreshAutostartState() async {
    if (!Platform.isWindows) return;
    final enabled = await isAutostartEnabled();
    if (_autostartEnabled != enabled) {
      _autostartEnabled = enabled;
      // Синхронизируем кеш
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('autostart_enabled', enabled);
      notifyListeners();
    }
  }

  /// Создаёт задачу Task Scheduler через schtasks (не PowerShell — нет прав на некоторых машинах).
  Future<bool> enableAutostart() async {
    if (!Platform.isWindows) return false;
    try {
      final exePath = Platform.resolvedExecutable;
      final result = await Process.run('schtasks', [
        '/create',
        '/tn', _taskName,
        '/tr', '"$exePath"',
        '/sc', 'onlogon',
        '/delay', '0000:${_startupDelaySec ~/ 60 == 0 ? '01' : (_startupDelaySec ~/ 60).toString().padLeft(2, '0')}',
        '/f',
      ]).timeout(const Duration(seconds: 10));

      debugPrint('[AppProvider] enableAutostart exit=${result.exitCode}');
      if (result.stderr.toString().trim().isNotEmpty) {
        debugPrint('[AppProvider] enableAutostart stderr: ${result.stderr}');
      }

      if (result.exitCode == 0) {
        // Удаляем старый ключ реестра если остался
        await Process.run(
          'reg', ['delete', _regRunKey, '/v', _regValueName, '/f'],
        ).timeout(_regTimeout).catchError((_) => ProcessResult(0, 1, '', ''));
        _autostartEnabled = true;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('autostart_enabled', true);
        notifyListeners();
      }
      return result.exitCode == 0;
    } catch (e) {
      debugPrint('[AppProvider] enableAutostart error: $e');
      return false;
    }
  }

  /// Удаляет задачу Task Scheduler и старый ключ реестра.
  Future<bool> disableAutostart() async {
    if (!Platform.isWindows) return false;
    bool success = false;
    try {
      final result = await Process.run(
        'schtasks', ['/delete', '/tn', _taskName, '/f'],
      ).timeout(_regTimeout);
      debugPrint('[AppProvider] disableAutostart exit=${result.exitCode}');
      success = result.exitCode == 0;
    } catch (e) {
      debugPrint('[AppProvider] disableAutostart error: $e');
    }
    try {
      await Process.run(
        'reg', ['delete', _regRunKey, '/v', _regValueName, '/f'],
      ).timeout(_regTimeout);
    } catch (_) {}
    if (success) {
      _autostartEnabled = false;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('autostart_enabled', false);
      notifyListeners();
    }
    return success;
  }

  /// Больше не вызывается при старте — только из Settings после инициализации.
  Future<void> fixAutostartPathIfNeeded() async {
    if (!Platform.isWindows) return;
    try {
      final exePath = Platform.resolvedExecutable;
      final taskQuery = await Process.run(
        'schtasks', ['/query', '/tn', _taskName, '/fo', 'LIST', '/v'],
      ).timeout(_regTimeout);
      if (taskQuery.exitCode == 0) {
        if (!taskQuery.stdout.toString().contains(exePath)) {
          debugPrint('[AppProvider] Task path outdated, updating...');
          await enableAutostart();
        }
        return;
      }
      // Нет задачи — проверяем старый реестр и мигрируем
      final regQuery = await Process.run(
        'reg', ['query', _regRunKey, '/v', _regValueName],
      ).timeout(_regTimeout);
      if (regQuery.exitCode == 0) {
        debugPrint('[AppProvider] Migrating autostart: registry → Task Scheduler');
        await enableAutostart();
      }
    } catch (_) {}
  }

  /// Нужно ли показать диалог автозапуска (один раз при первом запуске).
  Future<bool> shouldAskAboutAutostart() async {
    if (!Platform.isWindows) return false;
    final prefs = await SharedPreferences.getInstance();
    // Если уже спрашивали (в т.ч. старый ключ desktop_shortcut_asked) — не спрашиваем
    if (prefs.getBool('autostart_asked') == true) return false;
    if (prefs.getBool('desktop_shortcut_asked') == true) return false;
    return true;
  }

  /// Сохранить что вопрос про автозапуск уже задавался.
  Future<void> markAutostartAsked() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('autostart_asked', true);
  }

  // ===== АВТОЗАПУСК (Android) =====

  static const _androidAutostartKey = 'android_autostart_enabled';

  bool _androidAutostartEnabled = false;
  bool get androidAutostartEnabled => _androidAutostartEnabled;

  Future<void> _loadAndroidAutostart() async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    _androidAutostartEnabled = prefs.getBool(_androidAutostartKey) ?? false;
    notifyListeners();
  }

  Future<void> enableAndroidAutostart() async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_androidAutostartKey, true);
    _androidAutostartEnabled = true;
    notifyListeners();
  }

  Future<void> disableAndroidAutostart() async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_androidAutostartKey, false);
    _androidAutostartEnabled = false;
    notifyListeners();
  }

  // ===== ЯРЛЫК НА РАБОЧЕМ СТОЛЕ (только Windows) =====

  /// Создать ярлык на рабочем столе (вызывается вместе с включением автозапуска).
  Future<bool> createDesktopShortcut() async {
    if (!Platform.isWindows) return false;
    try {
      final exePath = Platform.resolvedExecutable;
      final desktop = '${Platform.environment['USERPROFILE']}\\Desktop';
      final script = '''
\$WScriptShell = New-Object -ComObject WScript.Shell
\$Shortcut = \$WScriptShell.CreateShortcut("$desktop\\Sound Service.lnk")
\$Shortcut.TargetPath = "$exePath"
\$Shortcut.Save()
''';
      final result = Process.runSync('powershell', ['-Command', script]);
      return result.exitCode == 0;
    } catch (e) {
      debugPrint('[AppProvider] Error creating desktop shortcut: $e');
      return false;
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
      // Ручное переключение плейлиста убрано - плейлисты переключаются только по расписанию
      debugPrint(
        '[AppProvider] Manual playlist switching is disabled - playlists switch only by schedule',
      );
      return;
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

  String? _blacklistError; // Сообщение об ошибке при добавлении в черный список

  String? get blacklistError => _blacklistError;

  void clearBlacklistError() {
    _blacklistError = null;
    notifyListeners();
  }

  // Добавление текущего трека в черный список
  Future<bool> addCurrentTrackToBlacklist() async {
    // Очищаем предыдущую ошибку
    _blacklistError = null;

    // Защита от множественных вызовов на уровне AppProvider
    if (_isAddingToBlacklist) {
      debugPrint(
        '[AppProvider] Already adding to blacklist, skipping duplicate call',
      );
      return false;
    }

    _isAddingToBlacklist = true;
    notifyListeners();

    try {
      // ВАЖНО: Запускаем операцию добавления в черный список в фоне
      // Основная работа (переключение трека, fade) происходит быстро,
      // но сбрасываем лоадер только после минимального времени (чтобы пользователь увидел отклик)
      final startTime = DateTime.now();

      await _scheduleService.audioService.addCurrentTrackToBlacklist();

      // Минимальное время показа лоадера (для визуального отклика)
      final elapsed = DateTime.now().difference(startTime);
      if (elapsed.inMilliseconds < 300) {
        await Future.delayed(
          Duration(milliseconds: 300 - elapsed.inMilliseconds),
        );
      }

      // ВАЖНО: Сбрасываем флаг перед обновлением UI, чтобы кнопка вернулась в нормальное состояние
      _isAddingToBlacklist = false;
      
      // ВАЖНО: Немедленно обновляем UI после добавления в черный список
      // чтобы кнопка ЧС обновилась сразу
      notifyListeners();

      return true; // Успешно добавлено
    } on BlacklistLimitExceededException catch (e) {
      // Обрабатываем исключение лимита
      _blacklistError = e.message;
      debugPrint('[AppProvider] Blacklist limit exceeded: ${e.message}');
      notifyListeners();
      return false; // Не удалось добавить из-за лимита
    } on BlacklistNotEnoughTracksException catch (e) {
      // Обрабатываем исключение недостаточного количества треков
      _blacklistError = e.message;
      debugPrint('[AppProvider] Not enough tracks for blacklist: ${e.message}');
      notifyListeners();
      return false; // Не удалось добавить из-за недостатка треков
    } catch (e) {
      _blacklistError = 'Ошибка при добавлении трека в черный список';
      debugPrint('[AppProvider] Error adding track to blacklist: $e');
      notifyListeners();
      return false; // Ошибка
    } finally {
      // Сбрасываем флаг после завершения операции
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
  void setLoading(bool loading) => _loadingState.setLoading(loading);

  // Приватные методы
  void _setLoading(bool loading) => _loadingState.setLoading(loading);
  void _setError(String error) => _loadingState.setError(error);
  void _clearError() => _loadingState.clearError();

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
