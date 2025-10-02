import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import 'api_service.dart';
import 'cache_service.dart';
import 'audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:ntp/ntp.dart';
import 'timezone_service.dart';

class ScheduleService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  final CacheService _cacheService = CacheService();
  final AudioPlayerService _audioService = AudioPlayerService();

  VoidCallback? onPlaylistFullyDownloaded;
  VoidCallback? onPlaylistReady;

  List<Playlist> _playlists = [];
  List<Playlist> _syncedPlaylists = []; // Единое синхронизированное место
  Playlist? _currentActivePlaylist;
  Timer? _scheduleTimer;
  Timer? _syncTimer;
  Timer? _cacheStatusTimer;
  String? _authCode;

  // Флаг для отслеживания пользовательского выбора плейлиста
  bool _isUserSelectedPlaylist = false;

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
  bool get isUserSelectedPlaylist => _isUserSelectedPlaylist;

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

  // Геттеры
  List<Playlist> get playlists => _playlists;
  Playlist? get currentActivePlaylist => _currentActivePlaylist;
  AudioPlayerService get audioService => _audioService;
  CacheService get cacheService => _cacheService;

  // Инициализация с кодом авторизации
  Future<bool> initialize(String authCode) async {
    _isDisposed = false;
    _authCode = authCode;

    try {
      // Загружаем плейлисты из API
      await _loadPlaylistsFromApi();

      // Запускаем таймеры
      _startScheduleTimer();
      _startSyncTimer();

      // Определяем активный плейлист
      _checkAndSwitchPlaylist();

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
      _playlists = await _apiService.getPlaylists(_authCode!);
      await _cacheService.cachePlaylists(_playlists);

      // Обновляем прогресс скачивания для всех плейлистов
      for (final playlist in _playlists) {
        await _updatePlaylistDownloadProgress(playlist.id);
      }

      debugPrint(
        '[ScheduleService] Loaded ${_playlists.length} playlists from API',
      );

      // После загрузки плейлистов проверяем активный плейлист только если пользователь не выбрал плейлист
      if (!_isUserSelectedPlaylist) {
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
      } else {
        debugPrint(
          '[ScheduleService] Skipping automatic playlist switch - user has selected playlist',
        );
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error loading playlists from API: $e');
      // При ошибке загружаем из кэша
      await loadFromCache();
    }
  }

  // Загрузка плейлистов из кэша
  Future<void> _loadPlaylistsFromCache() async {
    _playlists = await _cacheService.getCachedPlaylists();
  }

  // Запуск таймера расписания (ОТКЛЮЧЕНО - переключение только при запуске/обновлении)
  void _startScheduleTimer() {
    // УБРАНО: Автоматическое переключение по таймеру
    // Теперь расписание проверяется только:
    // 1. При запуске приложения (initialize)
    // 2. При обновлении пользователем (refreshPlaylists)
    _scheduleTimer?.cancel();
    debugPrint(
      '[ScheduleService] Schedule timer disabled - no automatic switching',
    );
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
    // Не переключаем автоматически, если пользователь выбрал плейлист вручную
    if (_isUserSelectedPlaylist) {
      debugPrint(
        '[ScheduleService] Skipping automatic playlist switch - user selected playlist',
      );
      return;
    }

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

  // Переключение на плейлист
  Future<void> _switchToPlaylist(Playlist? playlist) async {
    debugPrint(
      '[ScheduleService] _switchToPlaylist called for: ${playlist?.name}',
    );

    // Сразу останавливаем воспроизведение при переключении плейлиста
    _audioService.pause();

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
              '[ScheduleService] Found cached tracks, starting playback',
            );
            await _audioService.setPlaylist(playlist);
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

  // Проверка и обновление прогресса скачивания плейлиста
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

    int downloadedCount = 0;
    List<Track> updatedTracks = [];

    for (final track in playlist.tracks) {
      // Проверяем, есть ли локальный файл
      String? localPath;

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
      String? localCoverPath = track.localCoverPath;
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
    _playlistReadyToPlay[playlistId] = downloadedCount >= 2;

    debugPrint(
      '[ScheduleService] Updated progress for playlist ${playlist.name}: $downloadedCount/${playlist.tracks.length}',
    );
  }

  // Проверка готовности плейлиста к воспроизведению
  Future<void> _checkPlaylistReadiness(Playlist playlist) async {
    // Сначала обновляем прогресс скачивания
    await _updatePlaylistDownloadProgress(playlist.id);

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
      } else {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} needs more tracks (has $downloadedCount tracks)',
        );
        // Помечаем как не готовый к воспроизведению
        _playlistReadyToPlay[playlist.id] = false;
        notifyListeners();

        // Запускаем прогрессивную загрузку
        debugPrint(
          '[ScheduleService] Starting progressive download for ${playlist.name}',
        );
        await startProgressiveDownload(playlist);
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

  int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  // Очистка ресурсов
  @override
  void dispose() {
    _isDisposed = true;
    _isDownloading = false;
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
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
      return;
    }

    debugPrint(
      '[ScheduleService] Refreshing data from API without clearing cache...',
    );

    try {
      // Загружаем свежие данные с API
      await _loadPlaylistsFromApi();

      debugPrint('[ScheduleService] Data refreshed successfully');
    } catch (e) {
      debugPrint('[ScheduleService] Error refreshing data: $e');
      // При ошибке продолжаем работать с текущими данными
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
    _isDisposed = true;
    _isDownloading = false;
    _authCode = null;
    _playlists = [];
    _currentActivePlaylist = null;
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();
    audioService.stop();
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
    if (_isDisposed) return;

    debugPrint(
      '[ScheduleService] startProgressiveDownload called for ${playlist.name}',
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

    // Сначала обновляем прогресс скачивания
    await _updatePlaylistDownloadProgress(playlist.id);

    // Рандомизируем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    _currentDownloadingPlaylist = playlist;
    _currentDownloadingTrackIndex = 0;
    _isDownloading = true;
    _isDownloadPaused = false;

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
    }
  }

  // Скачивание следующего трека
  Future<void> _downloadNextTrack(int playlistId) async {
    if (_isDisposed || _isDownloadPaused) return;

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
        notifyListeners();
        return;
      }
    }

    debugPrint(
      '[ScheduleService] Скачиваем трек ${_currentDownloadingTrackIndex + 1}/${shuffledTracks.length}: ${track.title}',
    );

    // Скачиваем трек (аудио)
    String? localPath;
    int retryCount = 0;
    const maxRetries = 2;

    while (retryCount < maxRetries && localPath == null) {
      try {
        localPath = await _cacheService.downloadAndCacheAudio(
          track.url,
          track.id,
        );
        if (localPath != null) {
          final file = File(localPath);
          if (await file.exists() && await file.length() > 0) {
            debugPrint('[ScheduleService] Трек ${track.title} успешно скачан');
            break;
          } else {
            localPath = null;
          }
        }
      } catch (e) {
        debugPrint(
          '[ScheduleService] Ошибка скачивания трека ${track.title}: $e',
        );
      }

      retryCount++;
      if (retryCount < maxRetries) {
        debugPrint(
          '[ScheduleService] Повторная попытка скачивания трека ${track.title}',
        );
        await Future.delayed(Duration(seconds: 2));
      }
    }

    if (localPath == null) {
      debugPrint(
        '[ScheduleService] Не удалось скачать трек ${track.title}, переходим к следующему',
      );
    }

    // Скачиваем обложку трека
    if (track.coverUrl != null && track.coverUrl!.isNotEmpty) {
      try {
        debugPrint('[ScheduleService] Скачиваем обложку для ${track.title}');
        await _cacheService.downloadAndCacheCover(track.coverUrl!, track.id);
        debugPrint(
          '[ScheduleService] Обложка для ${track.title} успешно скачана',
        );
      } catch (e) {
        debugPrint(
          '[ScheduleService] Ошибка скачивания обложки для ${track.title}: $e',
        );
      }
    }

    _currentDownloadingTrackIndex++;
    _playlistDownloadedCount[playlistId] =
        (_playlistDownloadedCount[playlistId] ?? 0) + 1;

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

      if (downloadedCount >= 2 && !_playlistReadyToPlay[playlistId]!) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} is now ready with $downloadedCount tracks',
        );
        _playlistReadyToPlay[playlistId] = true;

        // Устанавливаем плейлист в аудиосервис если это активный плейлист
        if (_currentActivePlaylist?.id == playlistId) {
          await _audioService.setPlaylist(playlist);
        }

        // Уведомляем что плейлист готов
        _notificationController.add('playlist_ready');
        notifyListeners();
      }
    }
  }

  // Скачивание нескольких треков подряд
  Future<void> _downloadNextTracks(int playlistId, int count) async {
    for (int i = 0; i < count; i++) {
      if (_isDisposed || _isDownloadPaused) break;
      await _downloadNextTrack(playlistId);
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
  void onTrackStarted(int trackId) {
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

    // Проверяем, нужно ли продолжить загрузку
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    final totalCount = playlist.tracks.length;

    debugPrint('[ScheduleService] Downloaded: $downloadedCount/$totalCount');

    // Если еще не все треки скачаны, продолжаем загрузку
    if (downloadedCount < totalCount) {
      debugPrint('[ScheduleService] Continuing progressive download');

      // Устанавливаем текущий загружаемый плейлист
      _currentDownloadingPlaylist = playlist;
      _isDownloading = true;
      _isDownloadPaused = false;

      // Скачиваем следующий трек в фоне
      _downloadNextTrack(playlist.id);
    } else {
      debugPrint(
        '[ScheduleService] All tracks downloaded (${downloadedCount}/${totalCount})',
      );
      _isDownloading = false;
      _currentDownloadingPlaylist = null;
      notifyListeners();
    }
  }

  // Публичный метод для переключения на плейлист (вызывается из AppProvider)
  void switchToPlaylist(Playlist playlist) {
    debugPrint(
      '[ScheduleService] switchToPlaylist called for: ${playlist.name}',
    );
    _isUserSelectedPlaylist =
        true; // Устанавливаем флаг пользовательского выбора
    _switchToPlaylist(playlist);
  }

  // Метод для сброса пользовательского выбора (возврат к автоматическому режиму)
  void resetUserSelection() {
    debugPrint(
      '[ScheduleService] Resetting user selection - returning to automatic mode',
    );
    _isUserSelectedPlaylist = false;
    // Сразу проверяем и переключаемся на активный по расписанию
    _checkAndSwitchPlaylist();
  }

  // Синхронизация плейлистов между API и кешем
  Future<void> _syncPlaylistsData() async {
    try {
      // Загружаем из кеша (всегда актуальные треки с localPath)
      final cachedPlaylists = await _cacheService.getCachedPlaylists();

      // Обновляем прогресс скачивания для всех плейлистов
      for (final playlist in cachedPlaylists) {
        await _updatePlaylistDownloadProgress(playlist.id);
      }

      // Синхронизируем с API если есть интернет
      final connectivityResult = await Connectivity().checkConnectivity();
      if (!connectivityResult.contains(ConnectivityResult.none)) {
        try {
          final apiPlaylists = await _apiService.getPlaylists(_authCode!);

          // Обновляем метаданные плейлистов из API, но сохраняем треки из кеша
          for (final apiPlaylist in apiPlaylists) {
            final cachedPlaylist = cachedPlaylists.firstWhere(
              (p) => p.id == apiPlaylist.id,
              orElse: () => apiPlaylist,
            );

            // Создаем синхронизированный плейлист
            final syncedPlaylist = Playlist(
              id: apiPlaylist.id,
              name: apiPlaylist.name,
              startTime: apiPlaylist.startTime,
              endTime: apiPlaylist.endTime,
              days: apiPlaylist.days,
              startDate: apiPlaylist.startDate,
              endDate: apiPlaylist.endDate,
              tracks: cachedPlaylist.tracks, // Используем треки из кеша
            );

            _syncedPlaylists.add(syncedPlaylist);
          }
        } catch (e) {
          debugPrint('[ScheduleService] Error syncing with API: $e');
          // Если API недоступен, используем только кеш
          _syncedPlaylists = cachedPlaylists;
        }
      } else {
        // Офлайн режим - используем только кеш
        _syncedPlaylists = cachedPlaylists;
      }

      // Обновляем основной список плейлистов
      _playlists = _syncedPlaylists;

      // Сохраняем в кеш
      await _cacheService.cachePlaylists(_playlists);

      debugPrint('[ScheduleService] Synced ${_playlists.length} playlists');
    } catch (e) {
      debugPrint('[ScheduleService] Error syncing playlists: $e');
    }
  }

  // Убираем метод clearCacheAndSync - он больше не нужен
  // Future<void> clearCacheAndSync() async { ... }
}
