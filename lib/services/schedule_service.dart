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

class ScheduleService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  final CacheService _cacheService = CacheService();
  final AudioPlayerService _audioService = AudioPlayerService();

  VoidCallback? onPlaylistFullyDownloaded;

  List<Playlist> _playlists = [];
  Playlist? _currentActivePlaylist;
  Timer? _scheduleTimer;
  Timer? _syncTimer;
  String? _authCode;

  // Прогресс скачивания
  int? _downloadTotal;
  int? _downloadCurrent;
  bool _isDownloading = false;
  Playlist? _currentDownloadingPlaylist;

  // Прогресс скачивания по каждому плейлисту
  final Map<int, int> _playlistDownloadedCount = {}; // playlistId -> count
  final Map<int, int> _playlistTotalCount = {}; // playlistId -> total
  bool _isDisposed = false;

  int getPlaylistDownloadedCount(int playlistId) {
    // Сначала проверяем кэшированное значение
    if (_playlistDownloadedCount.containsKey(playlistId)) {
      final cachedCount = _playlistDownloadedCount[playlistId] ?? 0;
      debugPrint(
        '[ScheduleService] Using cached count for playlist ID $playlistId: $cachedCount',
      );
      return cachedCount;
    }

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

    debugPrint(
      '[ScheduleService] getPlaylistDownloadedCount called for playlist ${playlist.name} (ID: $playlistId)',
    );
    debugPrint(
      '[ScheduleService] Playlist has ${playlist.tracks.length} tracks',
    );

    int count = 0;
    for (final track in playlist.tracks) {
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        count++;
        debugPrint(
          '[ScheduleService] Track ${track.title} has localPath: ${track.localPath}',
        );
      } else {
        debugPrint('[ScheduleService] Track ${track.title} has NO localPath');
      }
    }

    // Сохраняем результат в кэш
    _playlistDownloadedCount[playlistId] = count;

    debugPrint(
      '[ScheduleService] getPlaylistDownloadedCount for playlist ${playlist.name}: $count/${playlist.tracks.length}',
    );
    return count;
  }

  int getPlaylistTotalCount(int playlistId) {
    // Сначала проверяем кэшированное значение
    if (_playlistTotalCount.containsKey(playlistId)) {
      return _playlistTotalCount[playlistId] ?? 0;
    }

    // Если кэш пустой, берем реальное количество треков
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

    final total = playlist.tracks.length;
    _playlistTotalCount[playlistId] = total;
    return total;
  }

  // Правильный метод для подсчета реально скачанных треков
  Future<int> getRealDownloadedCount(int playlistId) async {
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

    int count = 0;
    for (final track in playlist.tracks) {
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        if (await File(track.localPath!).exists()) {
          count++;
        }
      }
    }
    return count;
  }

  int? get downloadTotal => _downloadTotal;
  int? get downloadCurrent => _downloadCurrent;
  bool get isDownloading => _isDownloading;
  Playlist? get currentDownloadingPlaylist => _currentDownloadingPlaylist;

  Duration? _serverTimeDelta;

  StreamSubscription<ConnectivityResult>? _connectivitySubscription;

  void _downloadAllNotFullyDownloadedPlaylists() async {
    for (final playlist in _playlists) {
      final downloaded = getPlaylistDownloadedCount(playlist.id);
      final total = getPlaylistTotalCount(playlist.id);
      if (total > 0 && downloaded < total) {
        await _downloadPlaylistTracksInBackground(playlist);
      }
    }
  }

  Future<void> _downloadPlaylistTracksInBackground(Playlist playlist) async {
    int downloadedCount = 0;
    List<Track> updatedTracks = [];
    for (final track in playlist.tracks) {
      String? localPath;
      try {
        localPath = await _cacheService.downloadAndCacheAudio(
          track.url,
          track.id,
        );
        if (localPath != null) {
          final file = File(localPath);
          if (await file.exists()) {}
        }
      } catch (_) {}
      updatedTracks.add(track.copyWith(localPath: localPath));
      downloadedCount++;
      _playlistDownloadedCount[playlist.id] = downloadedCount;
      notifyListeners();
    }
    // Обновляем только этот плейлист в кэше
    final updatedPlaylists = _playlists.map((pl) {
      if (pl.id == playlist.id) {
        return Playlist(
          id: pl.id,
          name: pl.name,
          startTime: pl.startTime,
          endTime: pl.endTime,
          days: pl.days,
          startDate: pl.startDate,
          endDate: pl.endDate,
          tracks: updatedTracks,
        );
      }
      return pl;
    }).toList();
    _playlists = updatedPlaylists;
    await _cacheService.cachePlaylists(_playlists);
    notifyListeners();
  }

  ScheduleService() {
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      result,
    ) {
      if (result != ConnectivityResult.none) {
        // При появлении интернета — докачать все недозагруженные плейлисты
        _downloadAllNotFullyDownloadedPlaylists();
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
      List<Playlist> apiPlaylists = await _apiService.getPlaylists(_authCode!);

      // Восстанавливаем локальные пути к уже скачанным файлам
      List<Playlist> playlistsWithLocalPaths = [];
      for (final playlist in apiPlaylists) {
        List<Track> tracksWithLocalPaths = [];
        for (final track in playlist.tracks) {
          // Проверяем, есть ли локальный аудиофайл
          String? localPath;
          try {
            final dir = await getApplicationDocumentsDirectory();
            final audioPath = join(dir.path, 'audio_cache', '${track.id}.mp3');
            if (await File(audioPath).exists()) {
              localPath = audioPath;
            }
          } catch (e) {
            // Игнорируем ошибки проверки файлов
          }

          // Проверяем, есть ли локальная обложка
          String? localCoverPath;
          try {
            final dir = await getApplicationDocumentsDirectory();
            final coverPath = join(dir.path, 'cover_cache', '${track.id}.jpg');
            if (await File(coverPath).exists()) {
              localCoverPath = coverPath;
            }
          } catch (e) {
            // Игнорируем ошибки проверки файлов
          }

          tracksWithLocalPaths.add(
            Track(
              id: track.id,
              title: track.title,
              artist: track.artist,
              url: track.url,
              coverUrl: track.coverUrl,
              duration: track.duration,
              localPath: localPath,
              localCoverPath: localCoverPath,
            ),
          );
        }

        playlistsWithLocalPaths.add(
          Playlist(
            id: playlist.id,
            name: playlist.name,
            startTime: playlist.startTime,
            endTime: playlist.endTime,
            days: playlist.days,
            startDate: playlist.startDate,
            endDate: playlist.endDate,
            tracks: tracksWithLocalPaths,
          ),
        );
      }

      // Сохраняем плейлисты с восстановленными локальными путями
      _playlists = playlistsWithLocalPaths;
      await _cacheService.cachePlaylists(_playlists);

      // Обновляем прогресс скачивания для уже скачанных файлов
      for (final playlist in _playlists) {
        int downloadedCount = 0;
        for (final track in playlist.tracks) {
          if (track.localPath != null && track.localPath!.isNotEmpty) {
            downloadedCount++;
          }
        }
        _playlistTotalCount[playlist.id] = playlist.tracks.length;
        _playlistDownloadedCount[playlist.id] = downloadedCount;
      }

      // Запускаем фоновое скачивание всех плейлистов
      downloadAllPlaylistsInBackground();
    } catch (e) {
      // Передаем ошибку вверх для правильной обработки
      debugPrint('[ScheduleService] Ошибка в _loadPlaylistsFromApi: $e');
      debugPrint('[ScheduleService] Тип ошибки в API: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> _downloadActivePlaylistTracksInBackground() async {
    if (_isDisposed) return;

    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;
    if (activePlaylist == null) {
      debugPrint(
        '[ScheduleService] Нет активного плейлиста для фонового скачивания.',
      );
      return;
    }
    debugPrint(
      '[ScheduleService] Начинаем скачивание треков плейлиста: ${activePlaylist.name}',
    );
    int totalBytes = 0;
    _downloadTotal = activePlaylist.tracks.length;
    _downloadCurrent = 0;
    _isDownloading = true;
    notifyListeners();
    List<Track> updatedTracks = [];
    for (final track in activePlaylist.tracks) {
      // Проверяем, не был ли сервис уничтожен
      if (_isDisposed) {
        debugPrint(
          '[ScheduleService] Active playlist download cancelled - service disposed',
        );
        return;
      }

      debugPrint(
        '[ScheduleService] Скачиваем трек: ${track.title} (${track.id})',
      );
      String? localPath;
      try {
        localPath = await _cacheService.downloadAndCacheAudio(
          track.url,
          track.id,
        );
        if (localPath != null) {
          final file = File(localPath);
          if (await file.exists()) {
            totalBytes += await file.length();
          }
        }
        debugPrint(
          '[ScheduleService] localPath для ${track.title}: $localPath',
        );
      } catch (e) {
        debugPrint(
          '[ScheduleService] Ошибка скачивания трека ${track.title}: $e',
        );
      }
      updatedTracks.add(
        Track(
          id: track.id,
          title: track.title,
          artist: track.artist,
          url: track.url,
          coverUrl: track.coverUrl,
          duration: track.duration,
          localPath: localPath,
        ),
      );
      _downloadCurrent = (_downloadCurrent ?? 0) + 1;
      notifyListeners();
    }
    // Обновляем только активный плейлист в кэше
    final updatedPlaylists = _playlists.map((pl) {
      if (pl.id == activePlaylist.id) {
        return Playlist(
          id: pl.id,
          name: pl.name,
          startTime: pl.startTime,
          endTime: pl.endTime,
          days: pl.days,
          startDate: pl.startDate,
          endDate: pl.endDate,
          tracks: updatedTracks,
        );
      }
      return pl;
    }).toList();
    _playlists = updatedPlaylists;
    await _cacheService.cachePlaylists(_playlists);
    debugPrint(
      '[ScheduleService] Скачивание завершено. Общий размер файлов: ${(totalBytes / (1024 * 1024)).toStringAsFixed(2)} MB',
    );
    _isDownloading = false;
    notifyListeners();
    // После полной загрузки активного плейлиста — автозапуск
    if (updatedTracks.length == activePlaylist.tracks.length) {
      await _audioService.setPlaylist(activePlaylist);
      await _audioService.play();
      if (onPlaylistFullyDownloaded != null) {
        onPlaylistFullyDownloaded!();
      }
    }
  }

  // Загрузка плейлистов из кэша
  Future<void> _loadPlaylistsFromCache() async {
    _playlists = await _cacheService.getCachedPlaylists();
  }

  // Запуск таймера расписания (проверка каждую минуту)
  void _startScheduleTimer() {
    _scheduleTimer?.cancel();
    _scheduleTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkAndSwitchPlaylist();
    });
  }

  // Запуск таймера синхронизации (каждые 10 минут)
  void _startSyncTimer() {
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(const Duration(minutes: 10), (timer) async {
      await _syncPlaylists();
    });
  }

  // Проверка и переключение плейлиста
  void _checkAndSwitchPlaylist() {
    // --- ВРЕМЕННЫЙ КОД ДЛЯ ТЕСТИРОВАНИЯ ---
    // Чтобы проверить работу плеера, раскомментируйте следующую строку
    // и закомментируйте строку с 'DateTime.now()'.
    // Это заставит приложение думать, что сейчас 11:05.
    final now = getNowSynced(); // Реальное время
    // -----------------------------------------

    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != _currentActivePlaylist) {
      _switchToPlaylist(activePlaylist);
    }
  }

  // Переключение на плейлист
  void _switchToPlaylist(Playlist? playlist) {
    _currentActivePlaylist = playlist;

    if (playlist != null) {
      _audioService.setPlaylist(playlist);
    } else {
      _audioService.pause();
    }
  }

  // Синхронизация плейлистов
  Future<void> _syncPlaylists() async {
    if (_authCode == null) return;

    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult == ConnectivityResult.none) return;

    try {
      // Загружаем новые плейлисты с сервера
      await _loadPlaylistsFromApi();
      _checkAndSwitchPlaylist();
    } catch (e) {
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
    _audioService.dispose();
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  // Принудительная синхронизация
  Future<void> forceSync() async {
    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult == ConnectivityResult.none) {
      return;
    }

    // Очищаем кеш плейлистов для принудительной загрузки из API
    await _cacheService.clearCache();

    // Очищаем текущие плейлисты
    _playlists = [];
    notifyListeners();

    await _syncPlaylists();
  }

  // Проверка авторизации
  bool get isAuthenticated => _authCode != null;

  // Фоновое скачивание треков и обложек для всех плейлистов
  Future<void> downloadAllPlaylistsInBackground() async {
    if (_isDisposed || _playlists.isEmpty) return;

    final activePlaylist = getActivePlaylistForTime(DateTime.now());
    if (activePlaylist != null) {
      final isFullyDownloaded = await isPlaylistFullyDownloaded(activePlaylist);
      if (!isFullyDownloaded) {
        await downloadPlaylistWithProgress(activePlaylist);
      }
      await _downloadRemainingPlaylistsInBackground();
    } else {
      await _downloadRemainingPlaylistsInBackground();
    }
  }

  // Скачивание остальных плейлистов в фоне
  Future<void> _downloadRemainingPlaylistsInBackground() async {
    if (_isDisposed) return;

    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    for (final playlist in _playlists) {
      // Проверяем, не был ли сервис уничтожен
      if (_isDisposed) {
        debugPrint(
          '[ScheduleService] Background download cancelled - service disposed',
        );
        return;
      }

      // Пропускаем активный плейлист (он уже скачан)
      if (activePlaylist != null && playlist.id == activePlaylist.id) continue;

      bool isFullyDownloaded = await isPlaylistFullyDownloaded(playlist);
      if (!isFullyDownloaded) {
        await downloadPlaylistWithProgress(playlist);
      }
    }
  }

  Future<void> downloadPlaylistWithProgress(Playlist playlist) async {
    if (_isDisposed) return;

    _isDownloading = true;
    _downloadTotal = playlist.tracks.length;
    _downloadCurrent = 0;
    _currentDownloadingPlaylist = playlist;
    notifyListeners();

    List<Track> updatedTracks = [];

    for (int i = 0; i < playlist.tracks.length; i++) {
      // Проверяем, не был ли сервис уничтожен
      if (_isDisposed) {
        debugPrint('[ScheduleService] Download cancelled - service disposed');
        return;
      }

      final track = playlist.tracks[i];
      String? localPath = track.localPath;
      String? localCoverPath = track.localCoverPath;

      // Скачиваем аудио, если еще не скачано
      if (localPath == null || localPath.isEmpty) {
        try {
          localPath = await _cacheService.downloadAndCacheAudio(
            track.url,
            track.id,
          );
        } catch (e) {
          debugPrint('[ScheduleService] Error downloading audio: $e');
        }
      }

      // Скачиваем обложку, если еще не скачана
      if (localCoverPath == null || localCoverPath.isEmpty) {
        if (track.coverUrl != null && track.coverUrl!.isNotEmpty) {
          try {
            localCoverPath = await _cacheService.downloadAndCacheCover(
              track.coverUrl!,
              track.id,
            );
          } catch (e) {
            debugPrint('[ScheduleService] Error downloading cover: $e');
          }
        }
      }

      updatedTracks.add(
        Track(
          id: track.id,
          title: track.title,
          artist: track.artist,
          url: track.url,
          coverUrl: track.coverUrl,
          duration: track.duration,
          localPath: localPath,
          localCoverPath: localCoverPath,
        ),
      );

      // Обновляем прогресс после каждого трека
      _downloadCurrent = i + 1;
      _playlistDownloadedCount[playlist.id] = _downloadCurrent!;

      debugPrint(
        '[ScheduleService] Progress: $_downloadCurrent/$_downloadTotal for ${playlist.name}',
      );

      notifyListeners();
    }

    // Обновляем плейлист в списке только после завершения всех треков
    final updatedPlaylists = _playlists.map((pl) {
      if (pl.id == playlist.id) {
        return Playlist(
          id: pl.id,
          name: pl.name,
          startTime: pl.startTime,
          endTime: pl.endTime,
          days: pl.days,
          startDate: pl.startDate,
          endDate: pl.endDate,
          tracks: updatedTracks,
        );
      }
      return pl;
    }).toList();

    _playlists = updatedPlaylists;

    // Сбрасываем состояние скачивания
    _isDownloading = false;
    _downloadTotal = null;
    _downloadCurrent = null;
    _currentDownloadingPlaylist = null;

    // Сохраняем финальное состояние в кеш
    await _cacheService.cachePlaylists(_playlists);
    notifyListeners();
  }

  Future<void> authorize(String code) async {
    if (_isDisposed) return;

    _authCode = code;
    await _loadPlaylistsFromApi();
    await _downloadActivePlaylistTracksInBackground();
    // После докачки активного плейлиста — автозапуск
    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;
    if (activePlaylist != null) {
      final downloaded = getPlaylistDownloadedCount(activePlaylist.id);
      final total = getPlaylistTotalCount(activePlaylist.id);
      if (total > 0 && downloaded == total) {
        await audioService.setPlaylist(activePlaylist);
        await audioService.play();
      }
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
    _playlistTotalCount.clear();
    audioService.stop();
    notifyListeners();
  }

  Future<void> loadFromCache() async {
    debugPrint('[ScheduleService] loadFromCache called');
    _playlists = await _cacheService.getCachedPlaylists();
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache',
    );

    // Восстанавливаем локальные пути к уже скачанным файлам
    List<Playlist> playlistsWithLocalPaths = [];
    for (final playlist in _playlists) {
      debugPrint('[ScheduleService] Processing playlist: ${playlist.name}');
      List<Track> tracksWithLocalPaths = [];
      for (final track in playlist.tracks) {
        // Проверяем, есть ли локальный аудиофайл
        String? localPath = track.localPath;
        if (localPath == null || localPath.isEmpty) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final audioPath = join(dir.path, 'audio_cache', '${track.id}.mp3');
            if (await File(audioPath).exists()) {
              localPath = audioPath;
              debugPrint(
                '[ScheduleService] Found audio file for track ${track.title}: $localPath',
              );
            } else {
              debugPrint(
                '[ScheduleService] Audio file not found for track ${track.title}: $audioPath',
              );
            }
          } catch (e) {
            debugPrint('[ScheduleService] Ошибка проверки аудиофайла: $e');
          }
        } else {
          debugPrint(
            '[ScheduleService] Track ${track.title} already has localPath: $localPath',
          );
        }

        // Проверяем, есть ли локальная обложка
        String? localCoverPath = track.localCoverPath;
        if (localCoverPath == null || localCoverPath.isEmpty) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final coverPath = join(dir.path, 'cover_cache', '${track.id}.jpg');
            if (await File(coverPath).exists()) {
              localCoverPath = coverPath;
              debugPrint(
                '[ScheduleService] Found cover file for track ${track.title}: $localCoverPath',
              );
            }
          } catch (e) {
            debugPrint('[ScheduleService] Ошибка проверки обложки: $e');
          }
        }

        tracksWithLocalPaths.add(
          Track(
            id: track.id,
            title: track.title,
            artist: track.artist,
            url: track.url,
            coverUrl: track.coverUrl,
            duration: track.duration,
            localPath: localPath,
            localCoverPath: localCoverPath,
          ),
        );
      }

      playlistsWithLocalPaths.add(
        Playlist(
          id: playlist.id,
          name: playlist.name,
          startTime: playlist.startTime,
          endTime: playlist.endTime,
          days: playlist.days,
          startDate: playlist.startDate,
          endDate: playlist.endDate,
          tracks: tracksWithLocalPaths,
        ),
      );
    }

    _playlists = playlistsWithLocalPaths;
    debugPrint('[ScheduleService] Updated playlists with local paths');

    // Обновляем прогресс скачивания для уже скачанных файлов
    for (final playlist in _playlists) {
      int downloadedCount = 0;
      for (final track in playlist.tracks) {
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          downloadedCount++;
        }
      }
      _playlistTotalCount[playlist.id] = playlist.tracks.length;
      _playlistDownloadedCount[playlist.id] = downloadedCount;
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name}: $downloadedCount/${playlist.tracks.length} tracks downloaded',
      );
    }

    // Проверяем и устанавливаем активный плейлист
    _checkAndSwitchPlaylist();

    notifyListeners();
  }

  /// Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) async {
    // Если у плейлиста нет треков, он не считается скачанным
    if (playlist.tracks.isEmpty) {
      return false;
    }

    for (final track in playlist.tracks) {
      if (track.localPath == null || track.localPath!.isEmpty) return false;
      if (!await File(track.localPath!).exists()) return false;
    }
    return true;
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
    } catch (e) {
      debugPrint('[NTP] Error syncing time: $e');
      _serverTimeDelta = null;
    }
  }

  DateTime getNowSynced() =>
      DateTime.now().add(_serverTimeDelta ?? Duration.zero);
}
