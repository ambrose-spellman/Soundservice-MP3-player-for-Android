import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../services/schedule_service.dart' hide debugPrint;
import '../services/blacklist_service.dart'
    show BlacklistLimitExceededException, BlacklistOfflineException;
import '../services/cache_service.dart' hide debugPrint;
import '../services/commercial_service.dart';
import '../services/update_service.dart';
import '../services/audio/startup_autoplay.dart';
import '../services/auth_backup_service.dart';
import '../exceptions/api_exceptions.dart';
import '../models/playlist.dart';
import '../models/loading_stage.dart';
export '../models/loading_stage.dart';
import 'package:just_audio/just_audio.dart';
import 'dart:io'; // Added for File
import 'dart:async'; // Added for Timer
import 'managers/loading_state_manager.dart';
import 'managers/auth_manager.dart';

class AppProvider extends ChangeNotifier with WidgetsBindingObserver {
  // Pre-warmed SharedPreferences instance set by main() before runApp().
  // Eliminates the second blocking getInstance() call on slow eMMC hardware.
  static SharedPreferences? _prewarmedPrefs;
  static void setPrewarmedPrefs(SharedPreferences prefs) => _prewarmedPrefs = prefs;

  final CommercialService _commercialService = CommercialService();
  late final ScheduleService _scheduleService;
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;

  // ── App screen state (единый enum вместо 15+ boolean-флагов) ──
  AppScreen _currentScreen = AppScreen.splash;
  AppScreen get currentScreen => _currentScreen;

  // Экран "Подготовка плейлиста" (прогресс докачки первых треков) должен
  // показываться ТОЛЬКО на самом первом входе (код введён заново, кеша ещё
  // нет вообще). На рестарте с уже тёплым кэшем — сразу на плеер, даже если
  // докачка части треков ещё продолжается в фоне; сплэш уже покрывает
  // ожидание при слабом интернете, а этот экран только зависал.
  bool _isFreshLogin = false;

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
  bool _isMegaPlaylistRefreshing = false;
  bool _isAddingToBlacklist = false;
  bool _isOfflineNoTracks = false;
  // Активный плейлист есть, но треков в нём ноль — отдельный экран, не
  // «нет интернета» (раньше любой «треков нет и качать нечего» = офлайн).
  bool _hasEmptyActivePlaylists = false;
  bool _isRetryingSetup = false;

  // ── Обновление приложения ──
  final UpdateService _updateService = UpdateService();
  UpdateInfo? _pendingUpdate;
  bool _updateDismissed = false;
  bool _isUpdating = false;
  double _updateProgress = 0.0;
  String? _updateError;
  String? _appVersion;

  bool get hasUpdate => _pendingUpdate != null && !_updateDismissed;
  UpdateInfo? get pendingUpdate => _pendingUpdate;
  bool get isUpdating => _isUpdating;
  double get updateProgress => _updateProgress;
  String? get updateError => _updateError;
  String get appVersion => _appVersion ?? '...';

  void dismissUpdate() {
    _updateDismissed = true;
    notifyListeners();
  }

  Future<void> startUpdate() async {
    if (_pendingUpdate == null || _isUpdating) return;
    _isUpdating = true;
    _updateProgress = 0.0;
    _updateError = null;
    notifyListeners();
    try {
      await _updateService.downloadAndInstall(
        _pendingUpdate!,
        onProgress: (p) {
          _updateProgress = p;
          notifyListeners();
        },
      );
      // On Windows exit(0) is called inside downloadAndInstall — this never runs.
      _isUpdating = false;
      _updateDismissed = true;
      notifyListeners();
    } catch (e) {
      debugPrint('[AppProvider] startUpdate error: $e');
      _isUpdating = false;
      final msg = e.toString();
      if (msg.contains('SocketException') || msg.contains('Connection refused') || msg.contains('Network')) {
        _updateError = 'Нет соединения с интернетом';
      } else if (msg.contains('HTTP 403')) {
        _updateError = 'Ошибка доступа (403)';
      } else if (msg.contains('HTTP 404')) {
        _updateError = 'Файл не найден (404)';
      } else {
        _updateError = msg.length > 90 ? '${msg.substring(0, 90)}...' : msg;
      }
      notifyListeners();
    }
  }

  Future<void> _checkForUpdate() async {
    try {
      final info = await PackageInfo.fromPlatform();
      _appVersion = info.version;
      notifyListeners();
      final update = await _updateService.checkForUpdate(info.version);
      if (update != null) {
        _pendingUpdate = update;
        _updateDismissed = false;
        notifyListeners();
        debugPrint('[AppProvider] Update available: v${update.version}');
      }
    } catch (e) {
      debugPrint('[AppProvider] _checkForUpdate error: $e');
    }
  }

  // Completers для event-driven ожидания (без polling-циклов)
  Completer<void>? _tracksReadyCompleter;
  Completer<void>? _trackInitCompleter;

  // Bug 3: событийный автостарт при первом запуске. Старый автостарт был
  // одноразовым (Completer + 10с таймаут) и сдавался, если трек не готов
  // вовремя → плеер оставался на паузе. Этот контроллер держит intent и
  // запускает play ровно один раз, когда трек становится готов (в т.ч. после
  // докачки), пока пользователь сам не поставил паузу.
  final StartupAutoplay _startupAutoplay = StartupAutoplay();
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
    // Подписываемся на изменения в CommercialService
    _commercialService.addListener(_onCommercialServiceChanged);

    // Подписываемся на уведомления
    _scheduleService.notificationStream.listen(_onNotificationReceived);

    // Устанавливаем связь между ScheduleService и CommercialService
    _scheduleService.setCommercialService(_commercialService);
    debugPrint('[AppProvider] CommercialService wired into ScheduleService');

    // Устанавливаем сервис кеша в аудиосервис
    _scheduleService.audioService.setCacheService(
      _scheduleService.cacheService,
    );

    // Устанавливаем фоновый обработчик (удалено)
    // _scheduleService.audioService.setBackgroundHandler(_backgroundHandler);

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
      // Сбрасываем промежуточный loading-stage (например "playlistSwitching")
      // при переключении треков. ВАЖНО: НЕ трогаем isLoadingFirstTracks здесь —
      // _currentScreen уже равен AppScreen.player ВО ВРЕМЯ самой первой закачки
      // (экран "Подготовка плейлиста" — это тело player-скрина), поэтому этот
      // callback раньше гасил экран загрузки по первому же onTrackChanged от
      // движка (когда setPlaylist() выставляет первый трек), ещё до реальной
      // готовности — отсюда баг "звук уже играет, а экран подготовки висит".
      // isLoadingFirstTracks гасится только _waitForFirstTracks()/
      // onPlaylistReadyWithTwoTracks, когда треков реально достаточно.
      if (_currentLoadingStage != LoadingStage.none) {
        _currentLoadingStage = LoadingStage.none;
      }

      // Синхронизируем currentPlaylist с состоянием AudioService, чтобы
      // UI сразу отражал фактический проигрываемый плейлист (иногда
      // AudioService переключает плейлист асинхронно после фоновой
      // загрузки треков).
      final audioPlaylist = _scheduleService.audioService.currentPlaylist;
      if (audioPlaylist != null) {
        _currentPlaylist = audioPlaylist;
        debugPrint('[AppProvider] Synced currentPlaylist from AudioService: ${audioPlaylist.name}');
      }

      // Периодический пинг current_song + channel status на каждую смену
      // трека — самовосстанавливающийся, чтобы разовый сетевой сбой не
      // оставлял точку "оффлайн" навсегда (см. ScheduleService.notifyCurrentTrackChanged).
      _scheduleService.notifyCurrentTrackChanged();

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
      _isOfflineNoTracks = false;
      notifyListeners();
      // Bug 1: новый плейлист (например после свопа миксов) докачался — если
      // плеер простаивает и пользователь не ставил паузу, возобновляем
      // воспроизведение СОБЫТИЙНО, не дожидаясь 10-мин таймера.
      _resumePlaybackIfIdle();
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
    _resetNoTracksScreens();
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
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _commercialService.removeListener(_onCommercialServiceChanged);
    super.dispose();
  }

  DateTime? _backgroundedAt;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // ВАЖНО для диагностики: логируем ЛЮБОЙ переход состояния, не только
    // resumed. AppLifecycleState.detached — это тот самый сигнал, который
    // Flutter шлёт прямо перед разрушением engine/окна (закрытие окна,
    // завершение сессии Windows, WM_QUERYENDSESSION) — если плеер "сам
    // закрывается" без единой ошибки в логе, эта строка — первое, что
    // отличит управляемое закрытие ОС от тихого нативного краша.
    debugPrint('[AppProvider] AppLifecycleState changed: $state');
    // ВАЖНО: на Windows этот билд, судя по логам с реальных сессий, никогда
    // не доходит до paused/detached при обычной потере фокуса (alt-tab,
    // клик по другому окну) — только inactive→resumed. Раньше здесь
    // отслеживались только paused/detached, из-за чего _backgroundedAt
    // всегда оставался null, а _onSystemResumed() ВСЕГДА уходил в ветку
    // sentinel-значения 999s ("System resumed after 999s" на КАЖДЫЙ ресюм
    // без исключений — видно в логах) — то есть проверка "< 15s, короткое
    // открытие, не нужен forceReinit()" была мертва на практике, и
    // forceReinit() дёргался на каждую даже мимолётную потерю фокуса.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _backgroundedAt = DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      _onSystemResumed();
    }
  }

  /// Чистая логика вычисления "сколько приложение было в фоне" — вынесена
  /// отдельно для тестируемости (AppProvider целиком тяжело поднять в
  /// тесте — тянет ScheduleService/CommercialService и настоящий I/O).
  /// backgroundedAt == null → sentinel 999 (считаем паузу долгой, пусть
  /// лучше recovery отработает зря, чем не отработает, когда нужен).
  /// Отрицательный разрыв — часы ушли назад, пока приложение было в фоне
  /// (тот же класс бага, что и в ScheduleService._checkAndUpdatePlaylists)
  /// — измеренному разрыву доверять нельзя, тоже откатываемся на sentinel.
  @visibleForTesting
  static int resolveBackgroundSeconds(DateTime? backgroundedAt, DateTime now) {
    final backgroundSec = backgroundedAt != null
        ? now.difference(backgroundedAt).inSeconds
        : 999;
    return backgroundSec < 0 ? 999 : backgroundSec;
  }

  void _onSystemResumed() {
    if (_currentScreen != AppScreen.player) return;

    final backgroundSec = resolveBackgroundSeconds(
      _backgroundedAt,
      DateTime.now(),
    );
    _backgroundedAt = null;

    // Краткое открытие (< 15с) — уведомление, переключение приложений, etc.
    // Пересборка движка не нужна, это только мешает воспроизведению.
    if (backgroundSec < 15) {
      debugPrint('[AppProvider] System resumed after ${backgroundSec}s — skipping engine recovery (brief)');
      _scheduleService.refreshServerTime().catchError(
        (e) => debugPrint('[AppProvider] Time re-sync after resume failed: $e'),
      );
      return;
    }

    debugPrint('[AppProvider] System resumed after ${backgroundSec}s — recovering player');
    _scheduleService.audioService.recoverAfterSystemResume();
    _scheduleService.refreshServerTime().catchError(
      (e) => debugPrint('[AppProvider] Time re-sync after resume failed: $e'),
    );
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;

    // Экран «в плейлисте нет треков»: как только сервер вернул треки
    // (добавили в кабинете / сменили расписание) — сами перезапускаем
    // настройку плеера, без кнопки «Повторить».
    //
    // ВАЖНО: условие — «в активном плейлисте есть что играть», а не
    // «!activePlaylistsHaveNoTracks»: второе true и когда плейлистов нет
    // вовсе. Сразу после logout/во время нового входа _playlists пуст, и
    // этот авто-ретрай стартовал параллельно с настройкой плеера при входе
    // — два setPlaylist() гонялись, в UI один трек, играет другой.
    if (_hasEmptyActivePlaylists &&
        !_isRetryingSetup &&
        _scheduleService.activePlaylistsHavePlayableTracks) {
      debugPrint(
        '[AppProvider] Active playlists got tracks — leaving empty-playlist screen',
      );
      _hasEmptyActivePlaylists = false;
      unawaited(retryPlayerSetup());
    }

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
    } else if (!hasActivePlaylists && _playlists.isNotEmpty && !_isInitialLoading) {
      // Если есть плейлисты с сервера, но нет активных - это нормально.
      // Guard !_isInitialLoading: во время инициализации currentActivePlaylist ещё null,
      // что создавало ложное срабатывание и блокировало автозапуск.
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
      // Есть активные плейлисты, но мало треков — значит идёт скачивание.
      // Сбрасываем "нет активных плейлистов": показываем loading-экран, а не
      // заглушку "нет плейлистов". Флаг _hasNoActivePlaylists должен быть true
      // ТОЛЬКО когда плейлистов нет по расписанию, не когда они ещё грузятся.
      if (_hasNoActivePlaylists) {
        _hasNoActivePlaylists = false;
      }
    }

    // Обновляем текущий плейлист — но только если реально есть активный по
    // расписанию плейлист. Раньше это было безусловное присваивание, которое
    // затирало _currentPlaylist в null всякий раз, когда currentActivePlaylist
    // ещё не определён (типично в офлайне) — даже если реально уже играет
    // валидный Mega Playlist, выставленный в _selectAndSetupPlaylist(). Из-за
    // этого CurrentTrackInfo видел currentPlaylist=null и не показывал ни
    // обложку, ни название трека, пока расписание не подтягивалось с сервера.
    _currentPlaylist = resolveCurrentPlaylist(
      current: _currentPlaylist,
      newActive: newActivePlaylist,
    );

    // Уведомляем Completer-ы об изменении состояния (event-driven ожидание)
    _notifyCompletors(megaPlaylistTracks: megaPlaylistTracks);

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


  /// Проверяет и завершает Completer-ы на основе текущего состояния.
  /// Вызывается из _onScheduleServiceChanged() — без polling, только по событию.
  void _notifyCompletors({required List<Track> megaPlaylistTracks}) {
    // --- _tracksReadyCompleter: ждём скачивания первых N треков ---
    final tc = _tracksReadyCompleter;
    if (tc != null && !tc.isCompleted) {
      // Внешняя отмена (onPlaylistReadyWithTwoTracks сбросил флаг)
      if (!_isLoadingFirstTracks) {
        tc.complete();
        return;
      }

      final target = _scheduleService.minTracksBeforePlay;
      _firstTracksTotal = target;
      _firstTracksDownloaded = _countDownloadedTracks().clamp(0, target);

      if (_firstTracksDownloaded >= target) {
        // Нужное количество треков готово
        tc.complete();
      } else if (!_scheduleService.isPreloading && !_scheduleService.isDownloading) {
        // Предзагрузка завершилась, но треков нет → выясняем почему
        _resolveNoTracksReason();
        tc.complete();
      }
    }

    // --- _trackInitCompleter: ждём установки currentTrack ---
    final ic = _trackInitCompleter;
    if (ic != null && !ic.isCompleted) {
      if (_scheduleService.audioService.currentTrack != null) {
        ic.complete();
      }
    }

    // Bug 3: событийный автостарт. Это уведомление приходит при готовности
    // трека (в т.ч. после докачки) — пробуем запустить, если intent ещё жив.
    _tryStartupAutoplay();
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
        if (_isOfflineNoTracks && !_isRetryingSetup) {
          debugPrint('[AppProvider] internet_restored: нет треков — автоматический повтор настройки плеера');
          retryPlayerSetup();
        }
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

  // Геттеры
  bool get isLoading => _loadingState.isLoading;
  bool get isAuthorized => _isAuthorized;
  bool get isInitialLoading => _isInitialLoading;
  bool get isApiLoading => _loadingState.isApiLoading;
  bool get isPlaylistLoading => _isSkeletonLoading;
  bool get isPlaylistSwitching => _isPlaylistSwitching;
  bool get isMegaPlaylistRefreshing => _isMegaPlaylistRefreshing;
  bool get isAuthenticated => _isAuthorized;
  String? get authCode => _authCode;
  String? get pointName => _pointName;
  String? get orgAddress => _orgAddress;
  String? get errorMessage => _loadingState.errorMessage;
  String get errorTitle => _loadingState.errorTitle;
  bool get isCodeError => _loadingState.isCodeError;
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
  bool get isOfflineNoTracks => _isOfflineNoTracks;
  bool get hasEmptyActivePlaylists => _hasEmptyActivePlaylists;

  /// Флаги экранов «нет треков» относятся к прошлой сессии — при выходе
  /// сбрасываем, иначе _hasEmptyActivePlaylists перетекал в следующий вход
  /// и запускал там лишний retryPlayerSetup() (см. _onScheduleServiceChanged).
  void _resetNoTracksScreens() {
    _hasEmptyActivePlaylists = false;
    _hasNoActivePlaylists = false;
    _isOfflineNoTracks = false;
  }

  /// Закачка остановилась, а мега-плейлист пуст. Раньше это всегда считалось
  /// офлайном — и при живом интернете показывался экран «Нет подключения»,
  /// хотя на деле в активном плейлисте просто не было треков (все в ЧС).
  /// Разводим причины по фактическому состоянию.
  void _resolveNoTracksReason() {
    if (_scheduleService.megaPlaylistTracks.isNotEmpty) {
      _isOfflineNoTracks = false;
      _hasEmptyActivePlaylists = false;
      return;
    }
    if (_scheduleService.activePlaylistsHaveNoTracks) {
      _hasEmptyActivePlaylists = true;
      _isOfflineNoTracks = false;
      debugPrint(
        '[AppProvider] No tracks: active playlists are empty on server '
        '(online=${_scheduleService.isNetworkAvailable}) → empty-playlist screen',
      );
      return;
    }
    if (_scheduleService.getAllActivePlaylists().isEmpty &&
        _scheduleService.playlists.isNotEmpty) {
      _hasNoActivePlaylists = true;
      _isOfflineNoTracks = false;
      debugPrint('[AppProvider] No tracks: nothing active by schedule');
      return;
    }
    _hasEmptyActivePlaylists = false;
    _isOfflineNoTracks = true;
    debugPrint(
      '[AppProvider] No tracks: download stalled '
      '(online=${_scheduleService.isNetworkAvailable}) → offline screen',
    );
  }
  bool get isRetryingSetup => _isRetryingSetup;
  bool get isLoadingFirstTracks => _isLoadingFirstTracks;
  int get firstTracksDownloaded => _firstTracksDownloaded;
  int get firstTracksTotal => _firstTracksTotal;
  LoadingStage get currentLoadingStage => _currentLoadingStage;

  // Проверка, можно ли добавлять в черный список (anti-abuse лимит на банов
  // в час, а не порог по оставшимся трекам — см. AudioPlayerService).
  bool get canAddToBlacklist =>
      !_scheduleService.audioService.isBlacklistRateLimited;

  // Сколько минут осталось до сброса лимита банов, или null если лимит не достигнут.
  int? get blacklistRateLimitMinutesRemaining {
    final resetAt = _scheduleService.audioService.blacklistRateLimitResetAt;
    if (resetAt == null) return null;
    final remaining = resetAt.difference(DateTime.now());
    if (remaining.isNegative) return null;
    return (remaining.inSeconds / 60).ceil().clamp(1, 60);
  }

  // Текст тултипа кнопки ЧС, когда лимит банов исчерпан — общий для всех
  // трёх мест, где показывается кнопка (плеер, попап плейлиста, старый экран).
  String get blacklistLimitTooltip {
    final minutes = blacklistRateLimitMinutesRemaining;
    return minutes != null
        ? 'Лимит банов исчерпан. Попробуйте через $minutes мин.'
        : 'Добавить в черный список';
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

    // Время синхронизируется автоматически через заголовок Date на первом же
    // HTTP-ответе после авторизации (см. ScheduleService._onServerDateReceived)
    // — до этого момента (только auth-экран) точное время нигде не нужно.

    // 4. Проверяем сохранённый код и токен.
    // Используем предзагруженный экземпляр (set by main() pre-warm) чтобы не
    // блокировать инициализацию ожиданием того же зависшего Completer.
    // Если предзагрузка не удалась (slow eMMC), пробуем с тайм-аутом 60 с;
    // при повторном тайм-ауте показываем экран авторизации вместо вечного лоадера.
    SharedPreferences prefs;
    if (_prewarmedPrefs != null) {
      prefs = _prewarmedPrefs!;
      debugPrint('[AppProvider] SharedPreferences ready (pre-warmed)');
    } else {
      try {
        prefs = await SharedPreferences.getInstance().timeout(
          const Duration(seconds: 60),
          onTimeout: () {
            debugPrint('[AppProvider] SharedPreferences TIMEOUT (60 s) — показываем экран авторизации');
            throw TimeoutException('SharedPreferences timeout');
          },
        );
        debugPrint('[AppProvider] SharedPreferences ready');
      } on TimeoutException {
        _currentScreen = AppScreen.auth;
        _isInitialLoading = false;
        notifyListeners();
        return;
      } catch (e) {
        // FormatException (corrupt file) или другая ошибка — показываем авторизацию
        debugPrint('[AppProvider] SharedPreferences error: $e — going to auth');
        _currentScreen = AppScreen.auth;
        _isInitialLoading = false;
        notifyListeners();
        return;
      }
    }
    var savedCode = prefs.getString('auth_code');
    debugPrint('[AppProvider] savedCode=${savedCode != null ? "present" : "null"}');

    // ВАЖНО: shared_preferences.json — один JSON-файл, перезаписываемый
    // целиком при каждом prefs.setString(). Прерывание процесса ровно в
    // момент записи (kill/перезагрузка) оставляет его битым — выше это уже
    // ловится (FormatException → удаляем и пересоздаём пустым), но вместе с
    // файлом теряется и код авторизации. Если prefs не знают код — пробуем
    // резервную копию (см. AuthBackupService) прежде чем показывать экран
    // входа: реальный кейс из лога клиента, который выглядел как "выкинуло
    // код безопасности" на двух точках, хотя сервер ни разу не ответил 401.
    if (savedCode == null) {
      final backup = await AuthBackupService.load();
      if (backup != null) {
        debugPrint('[AppProvider] No code in prefs, but found auth backup — restoring');
        savedCode = backup.code;
        await prefs.setString('auth_code', backup.code);
        if (backup.token != null) {
          await prefs.setString('auth_token', backup.token!);
        }
      }
    }

    // Загружаем сохранённые данные организации
    _pointName = prefs.getString('point_name');
    _orgAddress = prefs.getString('org_address');

    if (Platform.isAndroid) {
      await _loadAndroidAutostart();
    }
    await _loadAdVolumeBoostLevel();
    await _loadCacheLimitGb();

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
            await AuthBackupService.save(code: savedCode, token: _authManager.token);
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
      debugPrint('[AppProvider] ===== INIT STEP 0: _initializeApp started (isSavedCode: $isSavedCode) =====');

      _isInitialLoading = true;

      debugPrint('[AppProvider] INIT STEP 1: staying on ${isSavedCode ? "splash" : "auth"} screen during network init');

      _isFreshLogin = !isSavedCode;

      // ВАЖНО: canAutoStart очереди гасим на всё время входа, а не только на
      // _selectAndSetupPlaylist(). Фоновый прелоад внутри initialize() докачивает
      // первые треки и дёргает _reconcileQueue() ещё ДО STEP 5 (пока сохраняем
      // токен в prefs) — на реальном телефоне это давало два play() подряд
      // (каждый вытаскивал из очереди свой трек), а следом setPlaylist() ставил
      // третий: в UI один трек, в динамике — другой. Снимаем после STEP 5 (или
      // в finally при любой ошибке/раннем выходе).
      _scheduleService.suppressAutoStartOnInit = true;

      // STEP 2: инициализация ScheduleService
      debugPrint('[AppProvider] INIT STEP 2: ScheduleService.initialize() START');
      final success = await _scheduleService.initialize(
        code,
        checkAuth: !isSavedCode,
      );
      debugPrint('[AppProvider] INIT STEP 2: ScheduleService.initialize() DONE, success=$success, playlists=${_scheduleService.playlists.length}');

      if (!success) {
        if (isSavedCode) {
          _showSavedSessionStartupFailure(code);
          return false;
        }
        debugPrint('[AppProvider] INIT STEP 2: FAILED → showing auth screen');
        if (isSavedCode) {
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

      // STEP 3: сохраняем код + авторизацию
      debugPrint('[AppProvider] INIT STEP 3: saving auth, playlists=${_scheduleService.playlists.length}');
      _authCode = code;
      _isAuthorized = true;
      _playlists = _scheduleService.playlists;
      _scheduleService.finishInitialization();

      if (!isSavedCode) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);
        if (_authManager.token != null) {
          await prefs.setString('auth_token', _authManager.token!);
          debugPrint('[AppProvider] INIT STEP 3: token saved to prefs');
        }
        await AuthBackupService.save(code: code, token: _authManager.token);
      }

      _fetchAndSaveOrgInfo();

      // STEP 3.5: для нового входа — сразу показываем плеер с прогресс-баром внутри
      if (!isSavedCode) {
        _isLoadingFirstTracks = true;
        _firstTracksTotal = _scheduleService.minTracksBeforePlay;
        _firstTracksDownloaded = 0;
        _currentScreen = AppScreen.player;
        _currentLoadingStage = LoadingStage.downloadingTracks;
        notifyListeners();
        debugPrint('[AppProvider] INIT STEP 3.5: → AppScreen.player (isLoadingFirstTracks=true, progress bar inside player)');
      }

      // STEP 5: настройка плеера (мега-плейлист, скачивание, ожидание треков)
      debugPrint('[AppProvider] INIT STEP 5: _setupPlayerAfterAuth() START');
      await _setupPlayerAfterAuth();
      _scheduleService.suppressAutoStartOnInit = false;
      debugPrint('[AppProvider] INIT STEP 5: _setupPlayerAfterAuth() DONE, isLoadingFirstTracks=$_isLoadingFirstTracks, stage=$_currentLoadingStage');

      // STEP 6: переходим на плеер (оба пути: saved и new code)
      if (!_isAuthorized) {
        debugPrint('[AppProvider] INIT STEP 6: auth revoked during init → abort');
        return false;
      }
      debugPrint('[AppProvider] INIT STEP 6: switching to AppScreen.player ← PLAYER NOW VISIBLE');
      _currentScreen = AppScreen.player;
      _currentLoadingStage = LoadingStage.none;
      _isLoadingFirstTracks = false;
      _isInitialLoading = false;
      _setLoading(false);
      notifyListeners();

      // STEP 7: автозапуск
      // Свежий вход (код введён заново) = новая сессия: старая пауза от предыдущей
      // сессии не должна блокировать автозапуск.
      if (!isSavedCode) {
        _scheduleService.audioService.clearPausedByUser();
        debugPrint('[AppProvider] INIT STEP 7: fresh login — cleared isPausedByUser');
      }
      debugPrint('[AppProvider] INIT STEP 7: autostart check, hasNoActive=$_hasNoActivePlaylists, pausedByUser=${_scheduleService.audioService.isPausedByUser}');
      if (!_hasNoActivePlaylists && !_scheduleService.audioService.isPausedByUser) {
        debugPrint('[AppProvider] INIT STEP 7: calling _autoStartPlayer()');
        await _autoStartPlayer();
        debugPrint('[AppProvider] INIT STEP 7: _autoStartPlayer() DONE, playing=${_scheduleService.audioService.playing}');
      } else {
        debugPrint('[AppProvider] INIT STEP 7: skipping autostart');
      }

      // Обновляем счётчики скачанных треков по фактическому состоянию диска,
      // чтобы экран плейлистов сразу показывал настоящие данные.
      unawaited(_scheduleService.refreshAllPlaylistsCacheStatus());

      // Проверяем обновления в фоне — не блокируем запуск
      unawaited(_checkForUpdate());

      debugPrint('[AppProvider] ===== INIT DONE =====');
      return true;
    } catch (e) {
      debugPrint('[AppProvider] Error in _initializeApp: $e');
      if (_isDisposalError(e)) return false;

      if (isSavedCode && !isAuthorizationFailure(e)) {
        _showSavedSessionStartupFailure(code);
        return false;
      }

      if (isSavedCode) {
        // Проверяем, является ли ошибка связанной с недействительным кодом
        if (e.toString().contains('401') ||
            e.toString().contains('403') ||
            e.toString().contains('404') ||
            e.toString().contains('Неверный код') ||
            e.toString().contains('код доступа')) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove('auth_code');
          await prefs.remove('auth_token');
          await AuthBackupService.clear();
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
    } finally {
      _scheduleService.suppressAutoStartOnInit = false;
    }
  }

  /// A saved session survives startup failures that are not explicit server
  /// authorization rejections. The player screen provides a retry action.
  void _showSavedSessionStartupFailure(String code) {
    _authCode = code;
    _isAuthorized = true;
    _isOfflineNoTracks = true;
    _isRetryingSetup = false;
    _isLoadingFirstTracks = false;
    _isInitialLoading = false;
    _currentLoadingStage = LoadingStage.none;
    _currentScreen = AppScreen.player;
    _setError('Не удалось загрузить данные. Проверьте интернет и повторите попытку');
    _setLoading(false);
    notifyListeners();
  }

  @visibleForTesting
  static bool isAuthorizationFailure(Object error) {
    if (error is UnauthorizedException) return true;
    final message = error.toString();
    return message.contains('401') ||
        message.contains('403') ||
        message.contains('404');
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
    debugPrint('[AppProvider] SETUP A: _setupPlayerAfterAuth started');

    // ВАЖНО (Windows): в офлайн-сценарии треки уже в кеше — весь путь ниже
    // резолвится через await на уже готовых Future (microtasks), которые НЕ
    // отдают поток нативному message loop Windows. В онлайн-сценарии те же
    // await упираются в реальный сетевой I/O, который сам по себе отдаёт
    // поток на время ожидания. Из-за этой асимметрии офлайн-путь мог не
    // давать Windows шанс отрисовать/спамповать сообщения достаточно долго,
    // чтобы окно "зависало" на последнем кадре (лечится только ручным
    // resize/minimize) — хотя Dart-состояние (isLoadingFirstTracks и т.д.)
    // всё это время уже корректно. Явный yield здесь даёт движку и Windows
    // шанс отрисовать кадр/спампить очередь ДО тяжёлой синхронной серии.
    await Future.delayed(Duration.zero);

    // 1. Выбираем и настраиваем плейлист (мега-плейлист)
    // ВАЖНО: suppressAutoStartOnInit гасит canAutoStart (см. ScheduleService.
    // _reconcileQueue) на время этого вызова — фоновый прелоад, запущенный
    // внутри ScheduleService.initialize(), может докачать треки и
    // параллельно дёрнуть play()/forceReinit() ровно в момент, когда
    // _selectAndSetupPlaylist() сама строит Mega Playlist и зовёт
    // setPlaylist() — гонка двух независимых путей оставляла движок
    // играющим трек из одного вызова, а UI — показывающим трек из другого
    // (особенно на первом запуске после перезагрузки ПК/после сна).
    debugPrint('[AppProvider] SETUP A1: _selectAndSetupPlaylist() START');
    final suppressWasSet = _scheduleService.suppressAutoStartOnInit;
    _scheduleService.suppressAutoStartOnInit = true;
    try {
      await _selectAndSetupPlaylist();
    } finally {
      _scheduleService.suppressAutoStartOnInit = suppressWasSet;
    }
    debugPrint('[AppProvider] SETUP A1: _selectAndSetupPlaylist() DONE, isLoadingFirstTracks=$_isLoadingFirstTracks, stage=$_currentLoadingStage, megaTracks=${_scheduleService.megaPlaylistTracks.length}');

    // Второй yield: _selectAndSetupPlaylist() САМА содержит основную тяжёлую
    // синхронную серию для офлайн-кейса (сборка мега-плейлиста из кэша,
    // сопоставление путей файлов) — даём Windows шанс отрисовать кадр сразу
    // после неё, а не только в начале функции.
    await Future.delayed(Duration.zero);

    // Если нет активных плейлистов — завершаем (плеер покажет "нет активных плейлистов")
    if (_hasEmptyPlaylists || _hasNoActivePlaylists) {
      debugPrint('[AppProvider] SETUP A1: no active playlists → early exit');
      return;
    }

    // 2. Ждём скачивания первых N треков (макс 10 минут)
    debugPrint('[AppProvider] SETUP A2: _waitForFirstTracks() START, isLoadingFirstTracks=$_isLoadingFirstTracks');
    await _waitForFirstTracks();
    debugPrint('[AppProvider] SETUP A2: _waitForFirstTracks() DONE');

    // ВАЖНО: гасим экран "Подготовка плейлиста" СРАЗУ здесь, а не в конце
    // функции (после блока 2b). _waitForFirstTracks() уже определился с
    // исходом (треки готовы ИЛИ подтверждённый офлайн-стоп) — дальнейший
    // setPlaylist() в 2b может незаметно запустить звук (движок стартует
    // воспроизведение как часть инициализации), а track-init ниже может
    // занять время. Раньше isLoadingFirstTracks гасился только в самом
    // конце (после этих шагов), из-за чего на офлайн-рестарте пользователь
    // слышал музыку при всё ещё видимом экране "Подготовка плейлиста" —
    // setPlaylist() успевал стартовать звук раньше, чем этот флаг сбрасывался.
    _currentLoadingStage = LoadingStage.mixingTracks;
    _isLoadingFirstTracks = false;
    notifyListeners();

    // 2b. Если мега-плейлист стал непустым в фоне (треки скачались), но setPlaylist()
    // ещё не вызывался (currentTrack == null) — инициализируем плеер сейчас.
    // Это происходит при первом запуске с 0 треков в кеше: _selectAndSetupPlaylist
    // пропускает setPlaylist() потому что megaPlaylistTracks ещё пустой, а к этому
    // моменту фоновая загрузка уже скачала нужное количество треков.
    final megaTracksNow = _scheduleService.megaPlaylistTracks;
    if (megaTracksNow.isNotEmpty && _scheduleService.audioService.currentTrack == null) {
      debugPrint('[AppProvider] SETUP A2b: мега-плейлист готов (${megaTracksNow.length} тр.) но плеер не инициализирован — вызываем setPlaylist()');
      final megaPlaylist = Playlist(
        id: -1,
        name: 'Mega Playlist',
        startTime: '00:00',
        endTime: '23:59',
        days: [1, 2, 3, 4, 5, 6, 7],
        startDate: '',
        endDate: '',
        tracks: megaTracksNow,
      );
      _currentPlaylist = megaPlaylist;
      await _scheduleService.audioService.setPlaylist(
        megaPlaylist,
        isInitialization: true,
        useExistingShuffle: true,
      );
      debugPrint('[AppProvider] SETUP A2b: setPlaylist() DONE, currentTrack=${_scheduleService.audioService.currentTrack?.id}');
    }

    // 3. "Подготавливаем плеер" — ждём инициализации трека в аудио-движке
    debugPrint('[AppProvider] SETUP A3: waiting for track init...');

    await _waitForTrackInitialization();
    debugPrint('[AppProvider] SETUP A3: track init DONE, currentTrack=${_scheduleService.audioService.currentTrack?.id}');

    debugPrint('[AppProvider] SETUP A: _setupPlayerAfterAuth DONE');
  }

  /// Повторная попытка настройки плеера после офлайн-старта без кеша.
  /// Вызывается кнопкой «Повторить» или автоматически при восстановлении интернета.
  Future<void> retryPlayerSetup() async {
    if (_isRetryingSetup) return;
    debugPrint('[AppProvider] retryPlayerSetup() started');

    _isOfflineNoTracks = false;
    _hasEmptyActivePlaylists = false;
    _isRetryingSetup = true;
    _isLoadingFirstTracks = true;
    // Ручной повтор после "нет кэша вообще" — показываем прогресс так же,
    // как на первом входе (иначе _selectAndSetupPlaylist сразу сбросит флаг
    // обратно, считая это рестартом с гейтом на _isFreshLogin).
    _isFreshLogin = true;
    _firstTracksDownloaded = 0;
    _firstTracksTotal = _scheduleService.minTracksBeforePlay;
    notifyListeners();

    // ВАЖНО: как и при входе (_initializeApp, STEP 2–5), гасим canAutoStart
    // на ВСЮ настройку, а не только на A1 внутри _setupPlayerAfterAuth.
    // Иначе во время A2 (_waitForFirstTracks) первый докачанный трек
    // запускал play() из _reconcileQueue, а A2b тут же звал setPlaylist() —
    // в UI один трек, играет другой. Теперь, когда ретрай стартует сам (экран
    // «нет треков» → треки появились), это стало частым путём.
    final suppressWasSet = _scheduleService.suppressAutoStartOnInit;
    _scheduleService.suppressAutoStartOnInit = true;
    try {
      // A startup network failure can happen before ScheduleService has any
      // playlists. In that case retry the complete schedule initialization,
      // rather than only retrying audio setup against an empty playlist list.
      if (_playlists.isEmpty && _authCode != null) {
        final initialized = await _scheduleService.initialize(
          _authCode!,
          checkAuth: true,
        );
        if (!initialized) {
          throw StateError('Schedule initialization did not return playlists');
        }
        _playlists = _scheduleService.playlists;
        _scheduleService.finishInitialization();
      }
      await _setupPlayerAfterAuth();
      _scheduleService.suppressAutoStartOnInit = suppressWasSet;
      if (!_hasNoActivePlaylists && !_scheduleService.audioService.isPausedByUser) {
        await _autoStartPlayer();
      }
    } catch (e) {
      debugPrint('[AppProvider] retryPlayerSetup error: $e');
      _isOfflineNoTracks = true;
    } finally {
      _scheduleService.suppressAutoStartOnInit = suppressWasSet;
      _isRetryingSetup = false;
      _isLoadingFirstTracks = false;
      notifyListeners();
    }
  }

  /// Watchdog-интервал для _waitForFirstTracks(): если событие из
  /// _notifyCompletors() потерялось (race), перепроверяем реальное
  /// состояние напрямую не реже этого периода — вместо того чтобы
  /// зависнуть навсегда без ручного перезапуска.
  static const _waitForFirstTracksWatchdogInterval = Duration(seconds: 15);

  /// Итог одной итерации watchdog-цикла _waitForFirstTracks().
  /// Публичный (без "_") и @visibleForTesting — используется в
  /// test/providers/wait_for_first_tracks_decision_test.dart, чтобы
  /// проверить логику цикла без поднятия AppProvider/ScheduleService
  /// (у ScheduleService нативная аудио-зависимость, непригодная для юнит-тестов).
  @visibleForTesting
  static bool evaluateWaitForFirstTracksReady({
    required int downloaded,
    required int target,
  }) =>
      downloaded >= target;

  /// true если по [isPreloading]/[isDownloading] закачка реально остановилась
  /// (значит трек не хватает не потому что "ещё качаем", а потому что делать
  /// нечего — офлайн или нет активных плейлистов).
  @visibleForTesting
  static bool evaluateWaitForFirstTracksStalled({
    required bool isPreloading,
    required bool isDownloading,
  }) =>
      !isPreloading && !isDownloading;

  /// На рестарте с пустым мега-плейлистом помечает офлайн-фоллбек ТОЛЬКО
  /// если закачка реально остановилась (см. evaluateWaitForFirstTracksStalled).
  /// Пустой мега-плейлист сам по себе ничего не значит — он может быть просто
  /// временно не пересобран, пока докачка идёт полным ходом при живом интернете.
  void _markOfflineIfTrulyStalled() {
    if (_scheduleService.megaPlaylistTracks.isNotEmpty) return;
    if (!evaluateWaitForFirstTracksStalled(
      isPreloading: _scheduleService.isPreloading,
      isDownloading: _scheduleService.isDownloading,
    )) {
      return;
    }
    _resolveNoTracksReason();
  }

  /// Экран "Подготовка плейлиста" (прогресс докачки) должен показываться
  /// ТОЛЬКО на первом входе — на рестарте с уже тёплым кэшем идём сразу на
  /// плеер, даже если часть треков ещё докачивается в фоне (см. _isFreshLogin).
  @visibleForTesting
  static bool shouldShowDownloadingScreen({
    required bool isFreshLogin,
    required int downloaded,
    required int total,
  }) =>
      isFreshLogin && downloaded < total;

  /// Обновляет currentPlaylist ТОЛЬКО когда реально есть активный по
  /// расписанию плейлист. Раньше это было безусловное присваивание —
  /// затирало валидный Mega Playlist (выставленный в _selectAndSetupPlaylist)
  /// в null всякий раз, когда currentActivePlaylist ещё не определён (типично
  /// в офлайне), из-за чего пропадала обложка/название трека в UI.
  @visibleForTesting
  static Playlist? resolveCurrentPlaylist({
    required Playlist? current,
    required Playlist? newActive,
  }) =>
      newActive ?? current;

  /// Ждёт скачивания первых N треков. Основной путь — событие из
  /// _notifyCompletors(), вызываемое при любом изменении состояния
  /// ScheduleService, без искусственного обрыва (медленный, но живой
  /// интернет ждём сколько нужно — currentActivity проверяется явно).
  /// Подстраховка: если это конкретное событие ни разу не пришло (race),
  /// каждые [_waitForFirstTracksWatchdogInterval] перепроверяем состояние
  /// напрямую, а не полагаемся только на уведомление.
  Future<void> _waitForFirstTracks() async {
    // Fast-path: флаг уже сброшен (треки были в кеше, нет нужды ждать)
    if (!_isLoadingFirstTracks) {
      debugPrint('[AppProvider] WAIT-TRACKS: fast-path (треки уже в кеше), пропускаем');
      return;
    }

    if (_scheduleService.audioService.currentTrack != null) {
      debugPrint('[AppProvider] WAIT-TRACKS: currentTrack already initialized, clearing loading state');
      _isLoadingFirstTracks = false;
      _currentLoadingStage = LoadingStage.none;
      notifyListeners();
      return;
    }

    while (true) {
      // Внешняя отмена (onPlaylistReadyWithTwoTracks сбросил флаг)
      if (!_isLoadingFirstTracks) {
        debugPrint('[AppProvider] WAIT-TRACKS: флаг сброшен извне, выходим');
        return;
      }

      final target = _scheduleService.minTracksBeforePlay;
      _firstTracksTotal = target;
      _firstTracksDownloaded = _countDownloadedTracks().clamp(0, target);
      if (evaluateWaitForFirstTracksReady(
        downloaded: _firstTracksDownloaded,
        target: target,
      )) {
        debugPrint('[AppProvider] WAIT-TRACKS: треки готовы ($_firstTracksDownloaded/$target)');
        return;
      }

      if (evaluateWaitForFirstTracksStalled(
        isPreloading: _scheduleService.isPreloading,
        isDownloading: _scheduleService.isDownloading,
      )) {
        // Активности нет, треков не хватает — офлайн, пустой активный
        // плейлист или нет активных по расписанию.
        _resolveNoTracksReason();
        debugPrint(
          '[AppProvider] WAIT-TRACKS: активности нет ($_firstTracksDownloaded/$target) → offline=$_isOfflineNoTracks, emptyActive=$_hasEmptyActivePlaylists',
        );
        return;
      }

      debugPrint(
        '[AppProvider] WAIT-TRACKS: ждём $_firstTracksDownloaded/$target треков '
        '(watchdog ${_waitForFirstTracksWatchdogInterval.inSeconds}s, закачка активна)...',
      );

      _tracksReadyCompleter = Completer<void>();
      try {
        await _tracksReadyCompleter!.future.timeout(
          _waitForFirstTracksWatchdogInterval,
          onTimeout: () {
            debugPrint('[AppProvider] WAIT-TRACKS: watchdog-тик — перепроверяю состояние напрямую');
          },
        );
      } finally {
        _tracksReadyCompleter = null;
      }
      // Цикл: следующая итерация перепроверит реальное состояние заново —
      // не важно, пришло ли настоящее событие или сработал watchdog.
    }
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

  /// Ждёт установки currentTrack в AudioService без polling-цикла.
  /// Завершается по событию из _notifyCompletors().
  /// Сохраняет 10с safety-timeout: если setPlaylist() тихо упал, не висим вечно.
  Future<void> _waitForTrackInitialization() async {
    final audioService = _scheduleService.audioService;
    if (audioService.currentTrack != null) return;

    _trackInitCompleter = Completer<void>();
    try {
      await _trackInitCompleter!.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          debugPrint('[AppProvider] Track initialization timeout (10s) — setPlaylist silent fail?');
        },
      );
    } finally {
      _trackInitCompleter = null;
    }
  }

  /// Перезапускает воспроизведение после того как плейлисты были полностью удалены и добавлены заново.
  Future<void> _restartAudioAfterEmpty(List<Track> megaPlaylistTracks) async {
    try {
      // Если трек уже играет — не прерываем его. Это случается на границе расписания:
      // окно [T-30, T] заканчивается → кратковременно «нет активных», затем сразу
      // начинается следующее окно [T, T+30] — но трек всё это время шёл непрерывно.
      if (_scheduleService.audioService.playing) {
        debugPrint('[AppProvider] _restartAudioAfterEmpty: трек уже играет — пропускаем перезапуск');
        notifyListeners();
        return;
      }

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

    // Bug 3: вооружаем событийный автостарт. Дальше он сработает РОВНО ОДИН раз,
    // как только трек станет готов — либо здесь сразу (быстрый путь), либо позже
    // из _notifyCompletors, когда придёт уведомление о готовности/докачке.
    _startupAutoplay.arm(
      hasActivePlaylists: !_hasNoActivePlaylists,
      isPausedByUser: audioService.isPausedByUser,
    );

    // Быстрый путь: трек уже выставлен setPlaylist — играем сразу.
    _tryStartupAutoplay();

    // Подстраховка: если трек ещё не готов, ждём событие инициализации (как
    // раньше). Если за это окно не успеет — intent остаётся живым, и play()
    // выполнит _tryStartupAutoplay() из _notifyCompletors при готовности.
    if (_startupAutoplay.pending) {
      await _waitForTrackInitialization();
      _tryStartupAutoplay();
    }
  }

  /// Запускает воспроизведение, если событийный автостарт «созрел». Безопасно
  /// вызывать многократно — StartupAutoplay гарантирует ровно один запуск.
  void _tryStartupAutoplay() {
    final audioService = _scheduleService.audioService;
    final shouldPlay = _startupAutoplay.onStateChanged(
      trackReady: audioService.currentTrack != null,
      isPausedByUser: audioService.isPausedByUser,
    );
    if (!shouldPlay) return;
    audioService.play().then((_) {
      debugPrint('[AppProvider] Player auto-started (StartupAutoplay)');
      notifyListeners();
    }).catchError((e) {
      debugPrint('[AppProvider] Error auto-starting player: $e');
    });
  }

  /// Bug 1: возобновляет воспроизведение после докачки нового плейлиста, если
  /// плеер простаивает. Армит событийный автозапуск (как при старте) — он
  /// сработает ровно один раз, когда трек станет готов (в т.ч. чуть позже, когда
  /// мега-плейлист допишется), и НЕ перебьёт ручную паузу пользователя.
  void _resumePlaybackIfIdle() {
    final audio = _scheduleService.audioService;
    if (audio.playing || audio.isPausedByUser || _hasNoActivePlaylists) return;
    _startupAutoplay.arm(
      hasActivePlaylists: !_hasNoActivePlaylists,
      isPausedByUser: audio.isPausedByUser,
    );
    _tryStartupAutoplay();
  }

  // Выбор и настройка плейлиста (теперь используем мега-плейлист)
  Future<void> _selectAndSetupPlaylist() async {
    debugPrint('[AppProvider] SELECT-PLAYLIST: start, playlists=${_playlists.length}, megaTracks=${_scheduleService.megaPlaylistTracks.length}');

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

        // Мега-плейлист строится в фоне ScheduleService. Ждём до 2 с — страховка.
        debugPrint('[AppProvider] SELECT-PLAYLIST: ждём мега-плейлист (max 2 с)...');

        int attempts = 0;
        const maxAttempts = 20; // 20 попыток * 100ms = 2 секунды (страховка)
        List<Track> megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

        while (megaPlaylistTracks.isEmpty && attempts < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
          megaPlaylistTracks = _scheduleService.megaPlaylistTracks;
          attempts++;

          if (attempts % 10 == 0) {
            debugPrint('[AppProvider] SELECT-PLAYLIST: мега-плейлист ещё пустой (${attempts * 100}мс)...');
          }
        }
        debugPrint('[AppProvider] SELECT-PLAYLIST: мега-плейлист после ожидания: ${megaPlaylistTracks.length} треков');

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
          debugPrint('[AppProvider] SELECT-PLAYLIST: мега-плейлист готов (${megaPlaylistTracks.length} треков), передаём в аудиосервис...');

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

          await _scheduleService.audioService.setPlaylist(
            megaPlaylist,
            isInitialization: true,
            useExistingShuffle: true,
          );
          debugPrint('[AppProvider] SELECT-PLAYLIST: setPlaylist() DONE, currentTrack=${_scheduleService.audioService.currentTrack?.id}');

          if (_scheduleService.audioService.currentTrack != null && _isLoadingFirstTracks) {
            debugPrint('[AppProvider] SELECT-PLAYLIST: currentTrack initialized from cache, clearing loading state');
            _isLoadingFirstTracks = false;
            _currentLoadingStage = LoadingStage.none;
            _firstTracksDownloaded = _firstTracksTotal;
            notifyListeners();
          }

          // ВАЖНО: НЕ запускаем прогрессивную загрузку при инициализации
          // Это будет сделано автоматически через callback onPlaylistReadyWithTwoTracks
          // ВАЖНО: НЕ запускаем плеер здесь - это будет сделано в onPlaylistReadyWithTwoTracks
          // после того, как первые треки будут загружены и трек инициализирован в плеере
          debugPrint(
            '[AppProvider] Mega playlist setup completed with ${megaPlaylistTracks.length} tracks',
          );

          // Если треки уже были в кеше — нет нужды ждать скачивания
          if (!_isLoadingFirstTracks && totalDownloadedTracks >= 2) {
            debugPrint('[AppProvider] SELECT-PLAYLIST: треки уже в кеше ($totalDownloadedTracks шт.) — пропускаем скачивание');
            _currentLoadingStage = LoadingStage.none;
            _isLoadingFirstTracks = false;
            _firstTracksDownloaded = _firstTracksTotal;
            notifyListeners();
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
              // Треки не нашлись даже после пересоздания — показываем прогресс
              // скачивания, но только на первом входе (см. _isFreshLogin)
              _firstTracksDownloaded = totalDownloadedTracks.clamp(0, _firstTracksTotal);
              _isLoadingFirstTracks = shouldShowDownloadingScreen(
                isFreshLogin: _isFreshLogin,
                downloaded: _firstTracksDownloaded,
                total: _firstTracksTotal,
              );
              if (_isLoadingFirstTracks) {
                _currentLoadingStage = LoadingStage.downloadingTracks;
              } else if (!_isFreshLogin) {
                _markOfflineIfTrulyStalled();
              }
              notifyListeners();
            }
          } else {
            // Треков нет в кеше — показываем экран скачивания, но только на
            // первом входе; на рестарте сразу переходим на плеер, докачка
            // продолжится в фоне (см. _isFreshLogin)
            _firstTracksDownloaded = totalDownloadedTracks.clamp(0, _firstTracksTotal);
            _isLoadingFirstTracks = shouldShowDownloadingScreen(
              isFreshLogin: _isFreshLogin,
              downloaded: _firstTracksDownloaded,
              total: _firstTracksTotal,
            );
            if (_isLoadingFirstTracks) {
              _currentLoadingStage = LoadingStage.downloadingTracks;
            } else if (!_isFreshLogin) {
              _markOfflineIfTrulyStalled();
            }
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

      // Сбрасываем состояние добавления в черный список
      _isAddingToBlacklist = false;

      // Затем очищаем состояние AppProvider
      _isAuthorized = false;
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;

      // Переключаем экран на авторизацию
      _currentScreen = AppScreen.auth;
      _resetNoTracksScreens();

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
      await AuthBackupService.clear();
      _pointName = null;
      _orgAddress = null;

      notifyListeners();
    } catch (e) {
      _setError('Ошибка выхода: $e');
    } finally {
      _setLoading(false);
    }
  }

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

  // ===== ЛИМИТ ОБЪЁМА КЭША =====
  //
  // Режимы: без ограничений (gb=0 — кнопка не нажата ни одна) / 2 / 4 / 6 /
  // 16 ГБ. У многих клиентских точек меньше 5 ГБ свободного места (мини-ПК
  // с маленьким накопителем) — для них 2/4/6. 16 ГБ — для точек с большим
  // диском и большой библиотекой (Тоймарт ~800 треков ≈ 8 ГБ): треки
  // расписания не вытесняются, так что при лимите меньше библиотеки часть
  // песен просто не скачается. По умолчанию — 6 ГБ (defaultCacheLimitGb). Кнопки-переключатели: повторный тап на активную
  // возвращает "без ограничений". CacheService.cacheLimitBytes — static
  // (см. комментарий в cache_service.dart), поэтому достаточно выставить
  // его один раз здесь, а не пробрасывать через весь стек вызовов.
  static const _cacheLimitKey = 'cache_limit_gb';
  static const _cacheLimitPromptSeenKey = 'cache_limit_prompt_seen';
  static const List<int> cacheLimitGbOptions = [2, 4, 6, 16];
  static const int defaultCacheLimitGb = 6;

  int _cacheLimitGb = defaultCacheLimitGb;
  int get cacheLimitGb => _cacheLimitGb;

  bool _hasSeenCacheLimitPrompt = false;
  /// Показать диалог выбора лимита кэша один раз, до первой закачки —
  /// NavigationPanel проверяет это при первом построении и вызывает
  /// showCacheLimitPromptDialog(), затем dismissCacheLimitPrompt().
  bool get shouldShowCacheLimitPrompt => !_hasSeenCacheLimitPrompt;

  Future<void> dismissCacheLimitPrompt() async {
    _hasSeenCacheLimitPrompt = true;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_cacheLimitPromptSeenKey, true);
  }

  /// Текущий известный размер кэша — из лёгкого счётчика CacheService
  /// (без полного обхода диска), в отличие от cacheSizeBytes/refreshCacheSize
  /// выше (старый путь для ProfileScreen, специально дорогой и точный).
  int get cacheUsedBytesLive => _scheduleService.cacheService.cachedTotalBytes;

  int? _cacheLimitBytesFor(int gb) => gb <= 0 ? null : gb * 1024 * 1024 * 1024;

  /// Не null, когда лимит кэша не даёт скачать часть песен расписания:
  /// (сколько скачано, сколько всего). Для предупреждения в настройках —
  /// без него техники не узнают, что часть библиотеки точки не звучит.
  ({int cached, int total})? get cacheLimitShortfall {
    if (CacheService.cacheLimitBytes == null) return null;
    if (!CacheService.downloadsBlockedByLimit) return null;
    final coverage = CacheService.scheduleCacheCoverage();
    if (coverage == null || coverage.cached >= coverage.total) return null;
    return coverage;
  }

  /// Сохранённое значение лимита → допустимое. 0 — валидное значение ("без
  /// ограничений" выбрали явно через toggle-off), отдельно от "ключа в prefs
  /// нет" (null → по умолчанию). 15 ГБ заменили на 16 — сохранённые 15
  /// переносим на 16, а не сбрасываем на 6 (иначе точка с большим диском
  /// после обновления молча потеряла бы 9 ГБ лимита).
  @visibleForTesting
  static int normalizeSavedCacheLimitGb(int? saved) {
    if (saved == null) return defaultCacheLimitGb;
    if (saved == 0 || cacheLimitGbOptions.contains(saved)) return saved;
    if (saved == 15) return 16;
    return defaultCacheLimitGb;
  }

  Future<void> _loadCacheLimitGb() async {
    final prefs = await SharedPreferences.getInstance();
    _cacheLimitGb = normalizeSavedCacheLimitGb(prefs.getInt(_cacheLimitKey));
    CacheService.cacheLimitBytes = _cacheLimitBytesFor(_cacheLimitGb);
    await _scheduleService.cacheService.ensureCacheSizeInitialized();

    // ВАЖНО: раньше здесь на каждом старте запускалась LRU-эвикция треков
    // расписания, если кэш был выше лимита. Теперь треки расписания
    // автоматически не удаляются никогда (см. CacheService.hasRoomForDownload):
    // кэш выше лимита просто означает, что новые загрузки остановлены.
    // Удаляются только треки, снятые со всех плейлистов (после загрузки
    // плейлистов, ScheduleService._evictInactiveTracksIfOverLimit), и
    // вытеснение при ручном уменьшении лимита (setCacheLimitGb).

    _hasSeenCacheLimitPrompt = prefs.getBool(_cacheLimitPromptSeenKey) ?? false;
    notifyListeners();
  }

  /// Тап по кнопке 2/4/6 ГБ. Повторный тап по уже активной кнопке снимает
  /// ограничение (возврат к "без ограничений").
  Future<void> setCacheLimitGb(int gb) async {
    final newGb = _cacheLimitGb == gb ? 0 : gb;
    _cacheLimitGb = newGb;
    CacheService.cacheLimitBytes = _cacheLimitBytesFor(newGb);
    CacheService.onCacheLimitChanged();
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_cacheLimitKey, newGb);

    // Лимит поставили/уменьшили — если кэш уже больше нового лимита,
    // вычищаем по LRU (давнее всего не игранное — первым), не трогая
    // трек, который играет прямо сейчас.
    final limitBytes = CacheService.cacheLimitBytes;
    if (limitBytes != null) {
      final currentTrackId = _scheduleService.audioService.currentTrack?.id;
      await _scheduleService.cacheService.evictLruUntilUnderLimit(
        limitBytes,
        protectedTrackId: currentTrackId,
      );
      notifyListeners();
    }
  }

  // Автозапуск на Windows прописывается установщиком в HKLM\Run
  // (см. installer.iss [Registry]). В рантайме плеер ничего не делает —
  // не пишет в реестр, не дёргает schtasks. Это убирает зависимость от
  // прав текущего пользователя и от COM-инициализации schtasks на слабом
  // железе (раньше были дедлоки на Atom+eMMC).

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

  // ===== ГРОМКОСТЬ РЕКЛАМНЫХ РОЛИКОВ =====
  //
  // 4 слота — буст громкости рекламы над громкостью музыки в НАСТОЯЩИХ dB
  // (мультипликативный коэффициент 10^(dB/20) на AudioServiceState.audioPlayer,
  // см. CommercialPlaybackManager._currentCommercialTargetVolume), не
  // аддитивная прибавка как было раньше. Значит "+6 dB" — это ровно +6 dB,
  // без разрыва между ярлыком и фактической громкостью. Ровный шаг 6 dB
  // (стандарт в аудио — на слух примерно вдвое тише/громче на каждый шаг);
  // раньше было [-2, 3, 6, 9] — неровные шаги (5/3/3), а -2 dB почти не
  // читалось как "тише". Индекс 2 ("+6 dB") — дефолт: реклама заметно
  // громче музыки без резкого скачка (тот же смысл, что раньше был у
  // "+3 dB" в старой шкале).
  static const _adVolumeBoostKey = 'ad_volume_boost_level';
  static const List<double> adVolumeBoostDb = [-6.0, 0.0, 6.0, 12.0];

  /// Ярлыки генерируются из реальных значений — не могут разойтись с тем,
  /// что физически применяется (в отличие от старой отдельной строковой
  /// таблицы adVolumeBoostLabels).
  static List<String> get adVolumeBoostLabels => adVolumeBoostDb
      .map((db) => '${db >= 0 ? '+' : ''}${db.round()} dB')
      .toList(growable: false);

  int _adVolumeBoostLevel = 1; // 0 dB по умолчанию
  int get adVolumeBoostLevel => _adVolumeBoostLevel;

  Future<void> _loadAdVolumeBoostLevel() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt(_adVolumeBoostKey) ?? 1;
    _adVolumeBoostLevel = saved.clamp(0, adVolumeBoostDb.length - 1);
    _scheduleService.audioService.commercialVolumeBoostDb =
        adVolumeBoostDb[_adVolumeBoostLevel];
    notifyListeners();
  }

  Future<void> setAdVolumeBoostLevel(int level) async {
    final clamped = level.clamp(0, adVolumeBoostDb.length - 1);
    debugPrint('[AppProvider] setAdVolumeBoostLevel($level) -> clamped=$clamped');
    // Применяем к живому аудиосервису СРАЗУ, до записи в prefs — если реклама
    // играет прямо сейчас, звук должен измениться без задержки на диск-I/O.
    _adVolumeBoostLevel = clamped;
    _scheduleService.audioService.commercialVolumeBoostDb =
        adVolumeBoostDb[clamped];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_adVolumeBoostKey, clamped);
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
\$Shortcut = \$WScriptShell.CreateShortcut("$desktop\\Music Player.lnk")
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
      final loaded = await _commercialService.loadCommercials(_authCode!);
      if (!loaded) {
        _setError('Не удалось обновить рекламу: сервер недоступен');
        return;
      }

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
      // Anti-abuse лимит: не больше N банов в час
      _blacklistError = e.message;
      debugPrint('[AppProvider] Blacklist rate limit hit: ${e.message}');
      notifyListeners();
      return false;
    } on BlacklistOfflineException catch (e) {
      _blacklistError = e.message;
      debugPrint('[AppProvider] Offline, cannot add to blacklist: ${e.message}');
      notifyListeners();
      return false;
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

  // Добавление произвольного трека (по id) в черный список — для кнопки в
  // списке песен попапа плейлиста. Использует тот же общий флаг/ошибку, что
  // и addCurrentTrackToBlacklist(), так что пока идёт один запрос — кнопки
  // всех строк списка корректно показываются как занятые.
  Future<bool> addTrackToBlacklist(int trackId) async {
    _blacklistError = null;

    if (_isAddingToBlacklist) {
      debugPrint(
        '[AppProvider] Already adding to blacklist, skipping duplicate call',
      );
      return false;
    }

    _isAddingToBlacklist = true;
    notifyListeners();

    try {
      await _scheduleService.audioService.addTrackToBlacklist(trackId);
      return true;
    } on BlacklistLimitExceededException catch (e) {
      _blacklistError = e.message;
      debugPrint('[AppProvider] Blacklist rate limit hit: ${e.message}');
      return false;
    } on BlacklistOfflineException catch (e) {
      _blacklistError = e.message;
      debugPrint('[AppProvider] Offline, cannot add to blacklist: ${e.message}');
      return false;
    } catch (e) {
      _blacklistError = 'Ошибка при добавлении трека в черный список';
      debugPrint('[AppProvider] Error adding track to blacklist: $e');
      return false;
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
  void setLoading(bool loading) => _loadingState.setLoading(loading);

  // Приватные методы
  void _setLoading(bool loading) => _loadingState.setLoading(loading);
  void _setError(String error, {String title = 'Ошибка', bool isCodeError = false}) =>
      _loadingState.setError(error, title: title, isCodeError: isCodeError);
  void _clearError() => _loadingState.clearError();

  // Публичный метод для очистки ошибок
  void clearError() {
    _clearError();
  }

  // Публичный метод для установки ошибок
  void setError(String error, {String title = 'Ошибка', bool isCodeError = false}) {
    _setError(error, title: title, isCodeError: isCodeError);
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
