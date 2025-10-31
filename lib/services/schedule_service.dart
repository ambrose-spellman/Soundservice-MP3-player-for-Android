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

  // ========== МЕГА-ПЛЕЙЛИСТ ==========
  // Единый плейлист, содержащий треки из всех активных плейлистов
  List<Track> _megaPlaylistTracks = [];
  // Отложенное обновление мега‑плейлиста (применяется безопасно при смене трека)
  List<Track>? _pendingMegaPlaylistTracks;
  Timer? _megaPlaylistUpdateTimer;
  static const Duration _megaPlaylistUpdateInterval = Duration(minutes: 10);
  bool _songIsRandom = true; // режим построения мега-плейлиста по умолчанию
  final Map<int, String> _trackIdToPlaylistName =
      {}; // trackId -> playlist name

  bool _isDisposed = false;

  // Геттеры для новой логики
  bool get isDownloading => _isDownloading;
  Playlist? get currentDownloadingPlaylist => _currentDownloadingPlaylist;
  bool get isDownloadPaused => _isDownloadPaused;

  // Геттер для мега-плейлиста
  List<Track> get megaPlaylistTracks => _megaPlaylistTracks;
  bool get isSongRandomMode => _songIsRandom;
  String? getPlaylistNameForTrack(int trackId) =>
      _trackIdToPlaylistName[trackId];

  /// Переключение на следующий активный плейлист (упрощенная версия)
  Future<void> _switchToNextActivePlaylist() async {
    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist switch');
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist switch',
      );
      return;
    }

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint('[ScheduleService] No active playlists, stopping playback');
      _audioService.stop();
      _currentActivePlaylist = null;
      notifyListeners();
      return;
    }

    // Если только один активный плейлист, остаемся с ним
    if (activePlaylists.length == 1) {
      debugPrint(
        '[ScheduleService] Only one active playlist, staying with current',
      );
      return;
    }

    // Находим следующий плейлист после текущего
    Playlist? nextPlaylist;
    if (_currentActivePlaylist != null) {
      final currentIndex = activePlaylists.indexWhere(
        (p) => p.id == _currentActivePlaylist!.id,
      );

      if (currentIndex != -1) {
        // Переключаемся на следующий плейлист в списке
        final nextIndex = (currentIndex + 1) % activePlaylists.length;
        nextPlaylist = activePlaylists[nextIndex];
        debugPrint(
          '[ScheduleService] Switching from ${_currentActivePlaylist!.name} to ${nextPlaylist.name}',
        );
      } else {
        // Текущий плейлист не найден в активных, берем первый
        nextPlaylist = activePlaylists.first;
        debugPrint(
          '[ScheduleService] Current playlist not found in active, switching to ${nextPlaylist.name}',
        );
      }
    } else {
      // Нет текущего плейлиста, берем первый
      nextPlaylist = activePlaylists.first;
      debugPrint(
        '[ScheduleService] No current playlist, switching to ${nextPlaylist.name}',
      );
    }

    // Переключаемся на следующий плейлист (обычное переключение без fade)
    debugPrint(
      '[ScheduleService] 🔄 SWITCHING PLAYLIST: ${_currentActivePlaylist?.name ?? "None"} → ${nextPlaylist.name}',
    );
    debugPrint(
      '[ScheduleService] 🎲 New random track count will be generated for: ${nextPlaylist.name}',
    );
    await _switchToPlaylist(nextPlaylist);
    debugPrint(
      '[ScheduleService] ✅ Successfully switched to playlist: ${nextPlaylist.name}',
    );
  }

  /// Запуск таймера расписания (событийный подход)
  void _startScheduleTimer() {
    debugPrint('[ScheduleService] _startScheduleTimer() called');
    _scheduleTimer?.cancel();

    debugPrint('[ScheduleService] Event-based schedule timer started');
  }

  /// Предварительная подготовка следующего плейлиста для плавного переключения
  Future<void> _prepareNextPlaylist() async {
    if (_isDisposed || _authCode == null) {
      debugPrint(
        '[ScheduleService] Service disposed or no auth, skipping preparation',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] 🚀 PREPARING NEXT PLAYLIST for smooth switch...',
    );

    // Получаем все активные плейлисты
    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint('[ScheduleService] No active playlists for preparation');
      return;
    }

    // Находим следующий плейлист
    Playlist? nextPlaylist;
    if (_currentActivePlaylist != null) {
      final currentIndex = activePlaylists.indexWhere(
        (p) => p.id == _currentActivePlaylist!.id,
      );
      if (currentIndex != -1 && currentIndex < activePlaylists.length - 1) {
        nextPlaylist = activePlaylists[currentIndex + 1];
      } else {
        nextPlaylist = activePlaylists.first;
      }
    } else {
      nextPlaylist = activePlaylists.first;
    }

    if (nextPlaylist == null) {
      debugPrint('[ScheduleService] No next playlist found for preparation');
      return;
    }

    debugPrint('[ScheduleService] Preparing playlist: ${nextPlaylist.name}');

    // Проверяем готовность плейлиста
    await _updatePlaylistDownloadProgress(nextPlaylist.id);
    final downloadedCount = _playlistDownloadedCount[nextPlaylist.id] ?? 0;

    if (downloadedCount >= 2) {
      // Плейлист готов - подготавливаем перемешанные треки
      final shuffledTracks = _playlistShuffledTracks[nextPlaylist.id];
      if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
        // Устанавливаем подготовленный плейлист в AudioService
        _audioService.setPreparedPlaylist(nextPlaylist, shuffledTracks);
        debugPrint(
          '[ScheduleService] ✅ Playlist prepared successfully: ${nextPlaylist.name}',
        );
      } else {
        debugPrint(
          '[ScheduleService] No shuffled tracks available for preparation',
        );
      }
    } else {
      debugPrint(
        '[ScheduleService] Playlist not ready for preparation: $downloadedCount tracks',
      );
    }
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

  // ========== МЕГА-ПЛЕЙЛИСТ МЕТОДЫ ==========

  /// Создает мега-плейлист из всех активных плейлистов
  Future<void> _createMegaPlaylist() async {
    debugPrint('[ScheduleService] ===== CREATING MEGA PLAYLIST =====');

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists found for mega playlist',
      );
      _megaPlaylistTracks.clear();
      return;
    }

    // Собираем скачанные треки по плейлистам
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = await _getDownloadedTracksForPlaylist(playlist);
      // Локально перемешиваем внутри каждого плейлиста для разнообразия
      downloadedTracks.shuffle();
      perPlaylistTracks[playlist.id] = downloadedTracks;
      debugPrint(
        '[ScheduleService] Added ${downloadedTracks.length} tracks from ${playlist.name}',
      );
      // Маппим трек -> имя плейлиста
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    final result = <Track>[];
    if (_songIsRandom) {
      // Стабильная рандомизация: первое построение перемешиваем, дальше сохраняем порядок и добавляем новые
      if (_megaPlaylistTracks.isEmpty) {
        for (final list in perPlaylistTracks.values) {
          result.addAll(list);
        }
        result.shuffle();
      } else {
        // Оставляем существующие треки, которые все еще доступны
        final availableIds = perPlaylistTracks.values
            .expand((l) => l)
            .map((t) => t.id)
            .toSet();
        final preserved = _megaPlaylistTracks
            .where((t) => availableIds.contains(t.id))
            .toList();

        // Находим новые треки и добавляем их в конец в случайном порядке
        final currentIds = preserved.map((t) => t.id).toSet();
        final newlyAvailable = <Track>[];
        for (final list in perPlaylistTracks.values) {
          for (final t in list) {
            if (!currentIds.contains(t.id)) newlyAvailable.add(t);
          }
        }
        newlyAvailable.shuffle();

        result
          ..addAll(preserved)
          ..addAll(newlyAvailable);
      }
    } else {
      // Равные доли: round-robin по активным плейлистам
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      var remaining = perPlaylistTracks.values.fold<int>(
        0,
        (sum, l) => sum + l.length,
      );
      while (remaining > 0) {
        var progressed = false;
        for (final id in ids) {
          final list = perPlaylistTracks[id]!;
          final idx = indices[id] ?? 0;
          if (idx < list.length) {
            result.add(list[idx]);
            indices[id] = idx + 1;
            remaining--;
            progressed = true;
          }
        }
        if (!progressed) break; // на случай несоответствий
      }
    }
    _megaPlaylistTracks = result;

    debugPrint(
      '[ScheduleService] Mega playlist created with ${_megaPlaylistTracks.length} tracks',
    );
    debugPrint(
      '[ScheduleService] Active playlists: ${activePlaylists.map((p) => p.name).join(', ')}',
    );
  }

  /// Получает скачанные треки для плейлиста
  Future<List<Track>> _getDownloadedTracksForPlaylist(Playlist playlist) async {
    final downloadedTracks = <Track>[];

    for (final track in playlist.tracks) {
      final isDownloaded = await _cacheService.isTrackCached(track.id);
      if (isDownloaded) {
        downloadedTracks.add(track);
      }
    }

    return downloadedTracks;
  }

  /// Обновляет мега-плейлист (добавляет новые треки, убирает старые)
  Future<void> _updateMegaPlaylist() async {
    debugPrint('[ScheduleService] ===== UPDATING MEGA PLAYLIST =====');

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists, clearing mega playlist',
      );
      _megaPlaylistTracks.clear();
      return;
    }

    // Собираем скачанные треки по плейлистам
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = await _getDownloadedTracksForPlaylist(playlist);
      downloadedTracks.shuffle();
      perPlaylistTracks[playlist.id] = downloadedTracks;
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    // Формируем новый список в зависимости от режима
    final rebuilt = <Track>[];
    if (_songIsRandom) {
      for (final list in perPlaylistTracks.values) {
        rebuilt.addAll(list);
      }
      rebuilt.shuffle();
    } else {
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      var remaining = perPlaylistTracks.values.fold<int>(
        0,
        (sum, l) => sum + l.length,
      );
      while (remaining > 0) {
        var progressed = false;
        for (final id in ids) {
          final list = perPlaylistTracks[id]!;
          final idx = indices[id] ?? 0;
          if (idx < list.length) {
            rebuilt.add(list[idx]);
            indices[id] = idx + 1;
            remaining--;
            progressed = true;
          }
        }
        if (!progressed) break;
      }
    }

    // Безопасное обновление: во время воспроизведения — только append новых треков
    final prevIds = _megaPlaylistTracks.map((t) => t.id).toSet();
    final newIds = rebuilt.map((t) => t.id).toSet();
    final addedIds = newIds.difference(prevIds);

    if (_audioService.playing) {
      if (addedIds.isEmpty) {
        debugPrint(
          '[ScheduleService] Mega playlist unchanged during playback (no append)',
        );
      } else {
        final additions = <Track>[];
        for (final t in rebuilt) {
          if (addedIds.contains(t.id)) additions.add(t);
        }
        final appended = List<Track>.from(_megaPlaylistTracks)
          ..addAll(additions);
        _pendingMegaPlaylistTracks = appended;
        _megaPlaylistTracks = appended;
        for (final t in additions) {
          final fromPlaylist =
              _trackIdToPlaylistName[t.id] ?? 'Unknown playlist';
          debugPrint(
            '[ScheduleService] Mega playlist +append: "${t.title}" from "$fromPlaylist" (total: ${_megaPlaylistTracks.length})',
          );
        }
        debugPrint(
          '[ScheduleService] Queued append-only update until next track switch',
        );
      }
      return;
    }

    // Если не играет — можно перестроить полностью
    if (rebuilt.length != _megaPlaylistTracks.length ||
        !_tracksListsEqual(rebuilt, _megaPlaylistTracks)) {
      _megaPlaylistTracks = rebuilt;
      debugPrint(
        '[ScheduleService] Mega playlist rebuilt (idle) with ${_megaPlaylistTracks.length} tracks',
      );
      if (addedIds.isNotEmpty) {
        for (final id in addedIds) {
          final addedTrack = _megaPlaylistTracks.firstWhere(
            (t) => t.id == id,
            orElse: () => Track(
              id: id,
              title: 'Unknown',
              artist: '',
              url: '',
              duration: 0,
            ),
          );
          final fromPlaylist = _trackIdToPlaylistName[id] ?? 'Unknown playlist';
          debugPrint(
            '[ScheduleService] Mega playlist +1: "${addedTrack.title}" from "$fromPlaylist" (total: ${_megaPlaylistTracks.length})',
          );
        }
      }
      if (_megaPlaylistTracks.isNotEmpty) {
        _audioService.setShuffledTracks(_megaPlaylistTracks);
        debugPrint(
          '[ScheduleService] Updated AudioService with new mega playlist tracks (idle)',
        );
      }
    } else {
      debugPrint(
        '[ScheduleService] Mega playlist unchanged (idle), no update needed',
      );
    }
  }

  /// Сравнивает два списка треков
  bool _tracksListsEqual(List<Track> list1, List<Track> list2) {
    if (list1.length != list2.length) return false;

    final ids1 = list1.map((t) => t.id).toSet();
    final ids2 = list2.map((t) => t.id).toSet();

    return ids1.containsAll(ids2) && ids2.containsAll(ids1);
  }

  /// Запускает периодическое обновление мега-плейлиста
  void _startMegaPlaylistUpdateTimer() {
    _megaPlaylistUpdateTimer?.cancel();
    _megaPlaylistUpdateTimer = Timer.periodic(
      _megaPlaylistUpdateInterval,
      (_) => _updateMegaPlaylist(),
    );
    debugPrint(
      '[ScheduleService] Started mega playlist update timer (${_megaPlaylistUpdateInterval.inMinutes} min)',
    );
  }

  /// Останавливает таймер обновления мега-плейлиста
  void _stopMegaPlaylistUpdateTimer() {
    _megaPlaylistUpdateTimer?.cancel();
    _megaPlaylistUpdateTimer = null;
    debugPrint('[ScheduleService] Stopped mega playlist update timer');
  }

  Duration? _serverTimeDelta;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  ScheduleService() {
    // Подключаем callback для уведомления о начале воспроизведения трека
    _audioService.onTrackStarted = onTrackStarted;

    // Подключаем callback для смены трека: сразу обновляем UI
    _audioService.onTrackSwitched = () {
      debugPrint('[ScheduleService] Track switched - updating UI immediately');
      // Синхронизируем индекс трека с реально играющим
      _audioService.syncCurrentTrackWithPlayer();
      // Сразу обновляем UI, чтобы инфо о треке обновилось немедленно
      notifyListeners();
    };

    // Подключаем callback для уведомления о смене плейлиста
    _audioService.onPlaylistChanged = () {
      debugPrint(
        '[ScheduleService] Playlist changed, updating current active playlist',
      );
      // Обновляем текущий активный плейлист из AudioService
      _currentActivePlaylist = _audioService.currentPlaylist;
      notifyListeners();
    };

    // Подключаем callback для уведомления о готовности плейлиста
    _audioService.onPlaylistReady = () {
      debugPrint('[ScheduleService] Playlist ready, updating readiness status');
      // Помечаем текущий активный плейлист как готовый к воспроизведению
      if (_currentActivePlaylist != null) {
        _playlistReadyToPlay[_currentActivePlaylist!.id] = true;
        debugPrint(
          '[ScheduleService] Marked playlist ${_currentActivePlaylist!.name} as ready',
        );
        notifyListeners();
      }
    };

    // Подключаем callback для переключения на следующий плейлист
    _audioService.onSwitchToNextPlaylist = () async {
      debugPrint('[ScheduleService] ===== SWITCHING TO NEXT PLAYLIST =====');
      debugPrint(
        '[ScheduleService] Current active playlist: ${_currentActivePlaylist?.name ?? "None"}',
      );

      // ВАЖНО: Добавляем небольшую задержку для стабильности переключения
      await Future.delayed(const Duration(milliseconds: 100));

      // Если это предварительная подготовка, вызываем подготовку
      if (_audioService.isPreparingNextPlaylist) {
        debugPrint(
          '[ScheduleService] This is a preparation request, preparing next playlist...',
        );
        await _prepareNextPlaylist();
      } else {
        // Обычное переключение
        await _switchToNextActivePlaylist();
      }
    };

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
    debugPrint('[ScheduleService] initializeCommercialsIfReady() called');
    if (_commercialsInitialized) {
      debugPrint('[ScheduleService] Commercials already initialized, skip');
      return;
    }
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, cannot init commercials');
      return;
    }
    if (_commercialService == null) {
      debugPrint('[ScheduleService] CommercialService is null, not wired');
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

    debugPrint('[ScheduleService] hasReadyPlaylist: $hasReadyPlaylist');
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

      // Загружаем настройки воспроизведения (song_is_random)
      if (_authCode != null) {
        final setting = await _apiService.getSongIsRandomSetting(_authCode!);
        if (setting != null) {
          _songIsRandom = setting;
          debugPrint(
            '[ScheduleService] Loaded song_is_random from server: $_songIsRandom',
          );
        } else {
          debugPrint(
            '[ScheduleService] song_is_random not provided, using default: $_songIsRandom',
          );
        }
      }

      // Создаем мега-плейлист из всех активных плейлистов
      await _createMegaPlaylist();
      _startMegaPlaylistUpdateTimer(); // Запускаем периодическое обновление

      // НЕ переключаем плейлист автоматически при инициализации
      // Это будет сделано позже через AppProvider
      _isInitializing = true;
      debugPrint(
        '[ScheduleService] Initialization completed, skipping automatic playlist switch',
      );

      // Запускаем предварительную загрузку первых 2 треков всех плейлистов
      _preloadAllPlaylistsInBackground();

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

        // Обновляем список активных плейлистов в AudioPlayerService
        _audioService.updateActivePlaylists([activePlaylist]);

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

  /// Запуск таймера проверки плейлистов каждые 1 минуту
  void _startPlaylistCheckTimer() {
    _playlistCheckTimer?.cancel();

    if (_authCode == null) {
      debugPrint(
        '[ScheduleService] No auth code, playlist check timer not started',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] Starting playlist check timer (every 1 minute)',
    );

    _playlistCheckTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkAndUpdatePlaylists();
    });

    // Выполняем быструю проверку через 5 секунд после старта, чтобы UI быстрее увидел изменения
    Timer(const Duration(seconds: 5), () {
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

        // Проверяем текущий плейлист
        await _handleCurrentPlaylistChanges(oldCurrentPlaylistId);

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[ScheduleService] Playlists updated successfully');

        // Запускаем предварительную загрузку первых 2 треков всех плейлистов
        // Это поможет избежать зависаний при переключении плейлистов
        _preloadAllPlaylistsInBackground();

        // После обновления списка плейлистов пересобираем мега‑плейлист
        // и безопасно обновляем состояние аудиосервиса без прерывания текущего трека
        try {
          debugPrint(
            '[ScheduleService] Rebuilding mega playlist after server update...',
          );
          await _updateMegaPlaylist();

          // Обновляем список активных плейлистов в аудиосервисе
          final now = getNowSynced();
          final active = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(active);

          // Просим аудиосервис подтянуть новые скачанные треки в текущий порядок
          await _audioService.refreshDownloadedTracks();
          debugPrint(
            '[ScheduleService] AudioService refreshed after playlists update',
          );
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist/audio after server update: $e',
          );
        }
      } else {
        debugPrint('[ScheduleService] No changes in playlists');

        // Доп. сценарий: ранее не было активных плейлистов, сейчас появились —
        // инициализируем мега‑плейлист и аудиосервис, не мешая текущему состоянию
        final now = getNowSynced();
        final active = getAllActivePlaylists(now);
        if (active.isNotEmpty) {
          final hasAudioPlaylist = _audioService.currentPlaylist != null;
          final hasMegaTracks = _megaPlaylistTracks.isNotEmpty;
          if (!hasAudioPlaylist || !hasMegaTracks) {
            debugPrint(
              '[ScheduleService] Active playlists detected without initialized player – creating mega playlist',
            );
            await _createMegaPlaylist();

            if (_megaPlaylistTracks.isNotEmpty) {
              // Обновляем список активных плейлистов в аудиосервисе
              _audioService.updateActivePlaylists(active);

              // Создаем виртуальный Mega Playlist и устанавливаем в плеер (инициализация)
              final megaPlaylist = Playlist(
                id: -1,
                name: 'Mega Playlist',
                startTime: '00:00',
                endTime: '23:59',
                days: [1, 2, 3, 4, 5, 6, 7],
                startDate: '',
                endDate: '',
                tracks: _megaPlaylistTracks,
              );

              await _audioService.setPlaylist(
                megaPlaylist,
                isInitialization: true,
                useExistingShuffle: true,
              );

              debugPrint(
                '[ScheduleService] Mega playlist initialized after server check',
              );
            }
          }
        }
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

    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint(
        '[ScheduleService] No auth code, skipping playlist changes handling',
      );
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist changes handling',
      );
      return;
    }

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

  // Упрощенная проверка и переключение плейлиста (ОТКЛЮЧЕНО - используем новую логику)
  void _checkAndSwitchPlaylist() {
    debugPrint(
      '[ScheduleService] _checkAndSwitchPlaylist DISABLED - using new playlist switching logic',
    );
    return;

    // СТАРЫЙ КОД ОТКЛЮЧЕН:
    // Не переключаем автоматически во время инициализации
    // if (_isInitializing) {
    //   debugPrint(
    //     '[ScheduleService] Skipping automatic playlist switch - still initializing',
    //   );
    //   return;
    // }
    // ... остальной код отключен
  }

  // Переключение на объединенный список активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _switchToCombinedPlaylist(List<Playlist> activePlaylists) { ... } - УДАЛЕНО

  // Обновление объединенного списка треков при изменении активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _refreshCombinedPlaylistIfNeeded() { ... } - УДАЛЕНО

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
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for ready playlist: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);

        // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
        if (_currentActivePlaylist?.id != playlist.id) {
          _currentActivePlaylist = playlist;
          // Обновляем список активных плейлистов в AudioPlayerService
          _audioService.updateActivePlaylists([playlist]);
          debugPrint(
            '[ScheduleService] Active playlist updated to: ${playlist.name}',
          );
          // Уведомляем UI об изменении активного плейлиста
          notifyListeners();
        }

        // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
        // Пользователь должен сам нажать play
        debugPrint(
          '[ScheduleService] Playlist ready, but not starting playback automatically',
        );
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
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for offline playback: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              // Обновляем список активных плейлистов в AudioPlayerService
              _audioService.updateActivePlaylists([playlist]);
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
            debugPrint(
              '[ScheduleService] Offline playlist ready, but not starting playback automatically',
            );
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
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for online playback: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              // Обновляем список активных плейлистов в AudioPlayerService
              _audioService.updateActivePlaylists([playlist]);
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
            debugPrint(
              '[ScheduleService] Online playlist ready, but not starting playback automatically',
            );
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

    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist switch');
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist switch',
      );
      return;
    }

    debugPrint('[ScheduleService] ===== PLAYLIST SWITCH DETAILS =====');
    debugPrint(
      '[ScheduleService] 🔄 FROM: ${_currentActivePlaylist?.name ?? "None"}',
    );
    debugPrint('[ScheduleService] 🔄 TO: ${playlist?.name ?? "None"}');
    debugPrint(
      '[ScheduleService] 🎲 Random track count will be generated for new playlist',
    );
    debugPrint('[ScheduleService] ====================================');

    // Приостанавливаем текущую загрузку
    if (_currentDownloadingPlaylist != null) {
      debugPrint(
        '[ScheduleService] Pausing current download: ${_currentDownloadingPlaylist!.name}',
      );
      pauseDownload();
    }

    // Обновляем активный плейлист
    _currentActivePlaylist = playlist;

    // Обновляем список активных плейлистов в AudioPlayerService
    if (playlist != null) {
      _audioService.updateActivePlaylists([playlist]);

      // Уведомляем пользователя о переключении плейлиста
      _notificationController.add('playlist_switched');
      debugPrint(
        '[ScheduleService] Notified UI about playlist switch to: ${playlist.name}',
      );
    }

    if (playlist != null) {
      debugPrint('[ScheduleService] Switching to playlist: ${playlist.name}');

      // ВАЖНО: Убеждаемся, что предыдущий плейлист полностью остановлен
      try {
        await _audioService.stop();
        debugPrint('[ScheduleService] Ensured previous playlist is stopped');
        await Future.delayed(const Duration(milliseconds: 50));
      } catch (e) {
        debugPrint('[ScheduleService] Error stopping previous playlist: $e');
      }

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
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for schedule switch: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);

        // Логируем информацию о новом плейлисте
        debugPrint('[ScheduleService] ✅ PLAYLIST SET SUCCESSFULLY');
        debugPrint('[ScheduleService] 🎵 NEW PLAYLIST: ${playlist.name}');
        debugPrint(
          '[ScheduleService] 🎲 RANDOM LIMIT: Will be generated by AudioService',
        );

        // ВАЖНО: Автоматически воспроизводим после переключения плейлистов для естественности
        // Это нужно чтобы трек начал играть после установки нового плейлиста
        debugPrint(
          '[ScheduleService] Auto-playing after playlist switch for natural flow',
        );
        await _audioService.play(
          true,
        ); // Используем быстрый режим для плавности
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
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for offline schedule: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Проверяем, должен ли плеер автоматически воспроизводиться
            // ВАЖНО: НЕ вызываем play() здесь, чтобы избежать двойной инициализации
            debugPrint(
              '[ScheduleService] Offline playlist set successfully, ready for playback',
            );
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
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for online schedule: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Проверяем, должен ли плеер автоматически воспроизводиться
            if (_audioService.shouldAutoPlay) {
              debugPrint(
                '[ScheduleService] Auto-playing online playlist switch (was playing)',
              );
              await _audioService.play();
            } else {
              debugPrint(
                '[ScheduleService] Not auto-playing online playlist switch (was paused)',
              );
            }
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
    // ВАЖНО: НЕ сбрасываем флаг готовности, если плейлист уже готов
    // Это предотвращает сброс состояния кнопок при переключении
    final wasAlreadyReady = _playlistReadyToPlay[playlist.id] ?? false;
    if (!wasAlreadyReady) {
      _playlistReadyToPlay[playlist.id] = false;
      debugPrint(
        '[ScheduleService] Reset playlist readiness flag for ${playlist.name}',
      );
    } else {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} was already ready, keeping flag',
      );
    }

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
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for ready playlist: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);
      }

      // Инициализируем рекламу после готовности плеера
      initializeCommercialsIfReady();

      // ВАЖНО: Вызываем callback для AppProvider о готовности с 2 треками
      // даже если плейлист был готов с самого начала
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback (already ready)',
      );
      onPlaylistReadyWithTwoTracks?.call();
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
          // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
          final shuffledTracks = _playlistShuffledTracks[playlist.id];
          if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
            _audioService.setShuffledTracks(shuffledTracks);
            debugPrint(
              '[ScheduleService] Set shuffled tracks for final ready playlist: ${shuffledTracks.length} tracks',
            );
          }
          await _audioService.setPlaylist(playlist, useExistingShuffle: true);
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

      // Также подтягиваем настройки воспроизведения
      if (_authCode != null) {
        final setting = await _apiService.getSongIsRandomSetting(_authCode!);
        if (setting != null) {
          _songIsRandom = setting;
          debugPrint(
            '[ScheduleService] (sync) Updated song_is_random: $_songIsRandom',
          );
        }
      }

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

  // Получение всех активных плейлистов для текущего времени
  List<Playlist> getAllActivePlaylists([DateTime? time]) {
    final now = time ?? getNowSynced();
    final activePlaylists = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .toList();

    debugPrint(
      '[ScheduleService] Found ${activePlaylists.length} active playlists at ${now.hour}:${now.minute.toString().padLeft(2, '0')}',
    );

    for (final playlist in activePlaylists) {
      debugPrint('[ScheduleService] - Active: ${playlist.name}');
    }

    return activePlaylists;
  }

  // Получение активного плейлиста для текущего времени (для обратной совместимости)
  Playlist? getActivePlaylistForTime(DateTime time) {
    for (final playlist in _playlists) {
      if (playlist.isActiveAt(time)) {
        return playlist;
      }
    }
    return null;
  }

  // Создание объединенного списка треков из всех активных плейлистов (УДАЛЕНО - больше не используется)
  // List<Track> createCombinedTrackList([DateTime? time]) { ... } - УДАЛЕНО

  /// Конвертация времени в минуты
  int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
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
    _stopMegaPlaylistUpdateTimer(); // Останавливаем таймер мега-плейлиста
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

  Future<void> logout() async {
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

    // ВАЖНО: Останавливаем аудиосервис АСИНХРОННО и ждем завершения
    debugPrint('[ScheduleService] Stopping audio service...');
    await audioService.stop();
    debugPrint('[ScheduleService] Audio service stopped successfully');

    // Останавливаем CommercialService
    if (_commercialService != null) {
      debugPrint('[ScheduleService] Stopping CommercialService...');
      await _commercialService!.clearCache();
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
      // Обновляем список активных плейлистов в AudioPlayerService
      _audioService.updateActivePlaylists([activePlaylist]);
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

  // Запуск предварительной загрузки в фоне (не блокирует UI)
  void _preloadAllPlaylistsInBackground() {
    // Запускаем в фоне, не ждем завершения
    preloadAllPlaylists().catchError((error) {
      debugPrint('[ScheduleService] Background preload error: $error');
    });
  }

  // Предварительная загрузка первых 2 треков всех АКТИВНЫХ плейлистов
  Future<void> preloadAllPlaylists() async {
    if (_isDisposed) {
      debugPrint('[ScheduleService] Cannot preload - service is disposed');
      return;
    }

    debugPrint('[ScheduleService] Starting preload of active playlists...');

    // Проверяем интернет
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[ScheduleService] No internet connection, cannot preload');
      return;
    }

    // Загружаем первые 2 трека только для активных плейлистов
    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);
    for (final playlist in activePlaylists) {
      try {
        await _preloadPlaylistFirstTracks(playlist);
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${playlist.name}: $e');
      }
    }

    debugPrint('[ScheduleService] Preload completed for all playlists');
  }

  // Предварительная загрузка первых 2 треков конкретного плейлиста (только если активен)
  Future<void> _preloadPlaylistFirstTracks(Playlist playlist) async {
    // Защита: не трогаем неактивные плейлисты
    final now = getNowSynced();
    if (!playlist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Skip preload for inactive playlist: ${playlist.name}',
      );
      return;
    }
    if (playlist.tracks.isEmpty) {
      debugPrint('[ScheduleService] Playlist ${playlist.name} has no tracks');
      return;
    }

    debugPrint(
      '[ScheduleService] Preloading first 2 tracks for ${playlist.name}',
    );

    // Перемешиваем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // Скачиваем первые 2 трека
    final tracksToDownload = shuffledTracks.take(2).toList();

    for (int i = 0; i < tracksToDownload.length; i++) {
      final track = tracksToDownload[i];

      // Проверяем, не скачан ли уже трек
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        debugPrint('[ScheduleService] Track ${track.title} already cached');
        continue;
      }

      try {
        debugPrint(
          '[ScheduleService] Preloading track ${i + 1}/2: ${track.title}',
        );
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null) {
          debugPrint(
            '[ScheduleService] Successfully preloaded: ${track.title}',
          );

          // Обновляем локальный путь в треке
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Заменяем трек в списке
          shuffledTracks[i] = updatedTrack;
        } else {
          debugPrint('[ScheduleService] Failed to preload: ${track.title}');
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${track.title}: $e');
      }
    }

    // Обновляем прогресс загрузки
    await _updatePlaylistDownloadProgress(playlist.id);

    debugPrint('[ScheduleService] Preload completed for ${playlist.name}');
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

    // ВАЖНО: Проверяем кеш перед началом скачивания
    await _updatePlaylistDownloadProgress(playlist.id);
    final cachedCount = _playlistDownloadedCount[playlist.id] ?? 0;

    if (cachedCount >= 2) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} already has $cachedCount cached tracks, skipping download',
      );

      // Помечаем плейлист как готовый к воспроизведению
      _playlistReadyToPlay[playlist.id] = true;

      // Вызываем callback для AppProvider о готовности
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback (cached tracks)',
      );
      onPlaylistReadyWithTwoTracks?.call();

      return;
    }

    debugPrint(
      '[ScheduleService] Only $cachedCount cached tracks, starting progressive download from server',
    );

    // Рандомизируем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // Передаем перемешанные треки в AudioPlayerService
    _audioService.setShuffledTracks(shuffledTracks);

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

  // Скачивание трека, который будет играть через 2 позиции
  Future<void> _downloadTrackAhead(int playlistId, int currentTrackId) async {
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
    if (shuffledTracks == null) {
      debugPrint(
        '[ScheduleService] Shuffled tracks not found for playlist $playlistId',
      );
      return;
    }

    // Находим индекс текущего трека в перемешанном списке
    int currentTrackIndex = -1;
    for (int i = 0; i < shuffledTracks.length; i++) {
      if (shuffledTracks[i].id == currentTrackId) {
        currentTrackIndex = i;
        break;
      }
    }

    if (currentTrackIndex == -1) {
      debugPrint('[ScheduleService] Current track not found in shuffled list');
      return;
    }

    // Вычисляем индекс трека, который будет играть через 2 позиции
    int targetTrackIndex = currentTrackIndex + 2;

    // Проверяем, не выходим ли за границы списка
    if (targetTrackIndex >= shuffledTracks.length) {
      debugPrint(
        '[ScheduleService] Target track index $targetTrackIndex exceeds playlist length ${shuffledTracks.length}',
      );
      return;
    }

    final track = shuffledTracks[targetTrackIndex];

    // Проверяем, не скачан ли уже трек
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      final file = File(track.localPath!);
      if (await file.exists() && await file.length() > 0) {
        debugPrint(
          '[ScheduleService] Track ${track.title} (index $targetTrackIndex) already downloaded',
        );
        return;
      }
    }

    debugPrint(
      '[ScheduleService] Downloading track ahead: ${targetTrackIndex + 1}/${shuffledTracks.length}: ${track.title} (current: ${currentTrackIndex + 1})',
    );

    try {
      // Скачиваем трек
      final cachedTrack = await _cacheService.downloadSingleTrack(track);

      if (cachedTrack != null) {
        debugPrint(
          '[ScheduleService] Track ahead downloaded successfully: ${track.title}',
        );

        // Обновляем прогресс
        await _updatePlaylistDownloadProgress(playlistId);
        _downloadProgressController.add(Map.from(_playlistDownloadedCount));

        // Обновляем локальный путь в треке через copyWith
        final updatedTrack = track.copyWith(
          localPath: cachedTrack.audioPath,
          localCoverPath: cachedTrack.coverPath,
        );

        // Заменяем трек в списке
        shuffledTracks[targetTrackIndex] = updatedTrack;

        debugPrint(
          '[ScheduleService] Updated local path for track ahead: ${track.title}',
        );

        notifyListeners();
      } else {
        debugPrint(
          '[ScheduleService] Failed to download track ahead: ${track.title}',
        );
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error downloading track ahead: $e');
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
          await _audioService.setPlaylist(playlist, useExistingShuffle: true);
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

  // Найти плейлист по ID трека
  Playlist? findPlaylistByTrackId(int trackId) {
    for (final playlist in _playlists) {
      if (playlist.tracks.any((track) => track.id == trackId)) {
        return playlist;
      }
    }
    return null;
  }

  // Обработка начала воспроизведения трека
  Future<void> onTrackStarted(int trackId) async {
    // Если есть отложенное обновление мега‑плейлиста — применяем его ТОЛЬКО сейчас,
    // когда новый трек действительно стартовал
    if (_pendingMegaPlaylistTracks != null &&
        _pendingMegaPlaylistTracks!.isNotEmpty) {
      debugPrint(
        '[ScheduleService] Applying pending mega playlist update on track started',
      );
      _audioService.setShuffledTracks(_pendingMegaPlaylistTracks!);
      _pendingMegaPlaylistTracks = null;
    }
    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot process track started - service is disposed',
      );
      return;
    }
    debugPrint('[ScheduleService] Track started: $trackId');
    await initializeCommercialsIfReady();

    // Новый блок вместо старого поиска плейлиста (делаем это функцией)
    final playlist = findPlaylistByTrackId(trackId);
    if (playlist == null) {
      debugPrint('[ScheduleService] Playlist not found for track $trackId');
      return;
    }
    debugPrint('[ScheduleService] Track started for playlist ${playlist.name}');

    // Проверить что именно этот плейлист активен прямо сейчас
    final now = getNowSynced();
    if (!playlist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is not active now, skipping download',
      );
      return;
    }

    if (_isDownloading && _currentDownloadingPlaylist?.id == playlist.id) {
      debugPrint(
        '[ScheduleService] Download already in progress for this playlist',
      );
      return;
    }

    // Всегда пытаемся подгрузить следующий трек для этого плейлиста — строго по round-robin
    await _updatePlaylistDownloadProgress(playlist.id);
    _downloadProgressController.add(Map.from(_playlistDownloadedCount));
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    final totalCount = playlist.tracks.length;
    debugPrint('[ScheduleService] Downloaded: $downloadedCount/$totalCount');

    if (downloadedCount < totalCount) {
      _currentDownloadingPlaylist = playlist;
      _isDownloading = true;
      _isDownloadPaused = false;
      onDownloadStarted?.call();
      // Cкачиваем трек, который будет воспроизведен через 2 позиции (или просто следующий из нескачанных)
      await _downloadTrackAhead(playlist.id, trackId);

      // После этого — всегда обновляем мега-плейлист и аудиосервис
      try {
        await _updateMegaPlaylist();
        await _audioService.refreshDownloadedTracks();
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error updating mega playlist/audio after sequential download: $e',
        );
      }
      _isDownloading = false;
      _currentDownloadingPlaylist = null;
      debugPrint(
        '[ScheduleService] Progressive download completed for 1 track (sequence logic)',
      );
      notifyListeners();
    }

    // ВАЖНО: Уведомляем UI о начале реального воспроизведения — теперь трек гарантированно готов
    try {
      debugPrint(
        '[ScheduleService] Notifying UI: track started (id: $trackId)',
      );
      notifyListeners();
    } catch (_) {}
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
