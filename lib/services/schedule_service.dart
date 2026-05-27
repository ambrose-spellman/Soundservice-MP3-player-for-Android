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
import 'audio/playback_queue.dart';
import 'commercial_service.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, VoidCallback;
import 'package:flutter/foundation.dart' as foundation;
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';
import 'package:ntp/ntp.dart';
import 'timezone_service.dart';
import 'package:just_audio/just_audio.dart' as ja;

const bool _scheduleServiceLogsEnabled = true;

void debugPrint(String? message, {int? wrapWidth}) {
  if (_scheduleServiceLogsEnabled) {
    foundation.debugPrint(message, wrapWidth: wrapWidth);
  }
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
  VoidCallback? onPlaylistSwitchedBySchedule; // Callback для переключения плейлиста по расписанию

  List<Playlist> _playlists = [];
  Playlist? _currentActivePlaylist;
  Timer? _scheduleTimer;
  Timer? _syncTimer;
  Timer? _cacheStatusTimer;
  Timer? _playlistCheckTimer; // Таймер проверки плейлистов каждые 3 минуты
  Timer? _downloadProgressTimer; // Периодическое обновление UI во время скачивания
  String? _authCode;
  int? _lastSentCurrentSongId;
  StreamSubscription<ja.PlayerState>? _playerStateSubscription;
  bool _wasPlaying = false;

  // Отправка current_song с ожиданием фактического начала воспроизведения
  // Ждём до maxWaitMs пока плеер реально начнёт воспроизведение, затем отправляем один POST
  Future<void> _sendCurrentSongWhenPlaying(int trackId) async {
    try {
      // Дедупликация: если уже отправляли этот id — пропускаем
      if (_lastSentCurrentSongId != null && _lastSentCurrentSongId == trackId) {
        return;
      }

      // Ждём короткий порог воспроизведения (например 500ms) для уверенности,
      // но не дольше maxWaitMs (защитный таймаут). Если к моменту отправки
      // текущий трек отличается от ожидаемого, отправим фактический текущий id.
      final thresholdMs = 500; // ждать ~0.5 секунды воспроизведения
      final maxWaitMs = 3000; // ждать не более 3 секунд в сумме
      final checkIntervalMs = 150;
      var waited = 0;

      // Ждем, пока плеер действительно начнёт воспроизведение (playing == true)
      while (waited < maxWaitMs) {
        try {
          final isPlaying = _audioService.playing;
          final current = _audioService.currentTrack;
          final posMs = _audioService.position.inMilliseconds;

          // Если текущий трек совпадает и позиция >= threshold — готово
          if (current != null && current.id == trackId && posMs >= thresholdMs) {
            break;
          }
          // Иначе продолжаем ждать до таймаута. Не выходим раньше — возможно
          // плеер ещё кеширует/инициализирует трек и временно current==null.
        } catch (_) {}

        await Future.delayed(Duration(milliseconds: checkIntervalMs));
        waited += checkIntervalMs;
      }

      // Определяем фактический текущий трек к моменту отправки и отправляем его.
      final finalCurrent = _audioService.currentTrack;
      if (finalCurrent == null) {
        return;
      }

      final idToSend = finalCurrent.id;

      if (_lastSentCurrentSongId != null && _lastSentCurrentSongId == idToSend) {
        return;
      }

      if (_authCode != null) {
        debugPrint('[ScheduleService] Sending current_song id=$idToSend (expected was $trackId)');
        _apiService.sendCurrentSong(idToSend, _authCode!).catchError((e) {
          debugPrint('[ScheduleService] Error sending current_song: $e');
        });
        _lastSentCurrentSongId = idToSend;
      }
    } catch (e) {
      debugPrint('[ScheduleService] Exception in _sendCurrentSongWhenPlaying: $e');
    }
  }

  // Флаг для отслеживания пользовательского выбора плейлиста
  // Удален флаг _isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  // Флаг для предотвращения автоматического переключения при инициализации
  bool _isInitializing = false;

  // Флаг для проверки авторизации при загрузке плейлистов
  bool _checkAuth = true;

  // Новая логика прогрессивной загрузки
  bool _isDownloading = false;
  bool _isPreloading = false; // preloadAllPlaylists() активен
  Playlist? _currentDownloadingPlaylist;
  bool _isDownloadPaused = false;

  // Плейлисты, для которых уже запущено скачивание. Предотвращает повторный
  // запуск preload каждую минуту когда треки из нового плейлиста ещё не попали
  // в мега-плейлист (prevActivePlaylistIds выводится из текущих треков).
  final Set<int> _downloadTriggeredPlaylistIds = {};

  // Минимальное количество треков в кеше перед стартом воспроизведения.
  // По умолчанию 5 (безопасное значение). После замера скорости первого
  // скачивания обновляется: медленный интернет → 5, быстрый → 2.
  int _minTracksBeforePlay = 5;
  int get minTracksBeforePlay => _minTracksBeforePlay;

  /// Порог "медленного" интернета — 100 KB/s
  static const int _slowNetworkThresholdBps = 100 * 1024;
  /// Минимум треков при медленном интернете
  static const int _minTracksSlowNetwork = 5;
  /// Минимум треков при быстром интернете
  static const int _minTracksFastNetwork = 2;

  /// Обновляет [_minTracksBeforePlay] на основе измеренной скорости в [CacheService].
  void _updateMinTracksBasedOnSpeed() {
    final speedBps = _cacheService.downloadSpeedBytesPerSecond;
    if (speedBps <= 0) return; // ещё нет замера
    final newMin = speedBps < _slowNetworkThresholdBps
        ? _minTracksSlowNetwork
        : _minTracksFastNetwork;
    if (newMin != _minTracksBeforePlay) {
      _minTracksBeforePlay = newMin;
      debugPrint(
        '[ScheduleService] Скорость: ${(speedBps / 1024).toStringAsFixed(1)} KB/s → минимум треков для старта: $_minTracksBeforePlay',
      );
    }
  }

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
  // Дебаунс на connectivity events — при флапе не реагируем на каждое событие
  Timer? _connectivityDebounceTimer;

  // Качество соединения: если сервер отвечает дольше 5с — считаем "слабым"
  // и пропускаем пересборку мегаплейлиста (играем из кеша).
  static const Duration _connectionQualityTimeout = Duration(seconds: 5);
  bool _connectionIsGoodEnough = true;

  // ========== МЕГА-ПЛЕЙЛИСТ ==========
  // Единый плейлист, содержащий треки из всех активных плейлистов
  List<Track> _megaPlaylistTracks = [];
  // Мьютекс: предотвращает параллельные вызовы _updateMegaPlaylist при флапе интернета
  bool _isUpdatingMegaPlaylist = false;
  // Отложенный новый мега-плейлист (устанавливается после завершения текущего трека)
  Playlist? _pendingNewPlaylist;
  List<Playlist>? _pendingNewActivePlaylists;
  Timer? _megaPlaylistUpdateTimer;
  static const Duration _megaPlaylistUpdateInterval = Duration(minutes: 10);
  bool _songIsRandom = true; // режим построения мега-плейлиста по умолчанию
  final Map<int, String> _trackIdToPlaylistName =
      {}; // trackId -> playlist name

  // ── Core-swap (фаза: фундамент) ──
  // PlaybackQueue — будущий единственный источник выбора трека (Вариант B).
  // Сейчас кормится из потока данных параллельно со старой мега-логикой, но ещё
  // НЕ потребляется: следующий шаг переключит next()/previous()/preload в
  // AudioService на запросы к ней, после чего старая мега-логика и таймеры
  // удаляются. Держать в синхроне здесь безопасно (на воспроизведение не влияет).
  final PlaybackQueue _playbackQueue = PlaybackQueue();

  /// Синхронизирует источник истины очереди с текущими плейлистами/режимом.
  /// Аддитивно: не трогает воспроизведение, только обновляет данные очереди.
  void _syncQueueSource() {
    _playbackQueue.updatePlaylists(_playlists);
    _playbackQueue.setSongIsRandom(_songIsRandom);
  }

  /// Обновляет источник + reconcile буфера очереди по текущему состоянию кэша.
  /// Держит очередь «тёплой» (current не трогается). Готовит её к флипу селекции.
  Future<void> _reconcileQueue() async {
    _syncQueueSource();
    final paths = await _cacheService.getCachedTrackIdToPath();
    _playbackQueue.reconcile(
      getNowSynced(),
      paths.keys.toSet(),
      downloadedPaths: paths,
    );
  }

  /// Запрос следующего трека у очереди (миграционная ветка) — коммитит переход.
  /// Возвращает трек или null, если играть нечего.
  Future<Track?> requestNextTrack() async {
    final paths = await _cacheService.getCachedTrackIdToPath();
    return _playbackQueue.advance(
      getNowSynced(),
      paths.keys.toSet(),
      downloadedPaths: paths,
    );
  }

  bool _isDisposed = false;

  // Геттеры для новой логики
  bool get isDownloading => _isDownloading;
  bool get isPreloading => _isPreloading;
  Playlist? get currentDownloadingPlaylist => _currentDownloadingPlaylist;
  bool get isDownloadPaused => _isDownloadPaused;

  // Геттер для мега-плейлиста
  List<Track> get megaPlaylistTracks => _megaPlaylistTracks;
  bool get isSongRandomMode => _songIsRandom;

  /// Применяем режим воспроизведения (random / round‑robin) и перестраиваем мега‑плейлист
  Future<void> _applySongRandomSetting(
    bool isRandom, {
    String source = 'unknown',
  }) async {
    if (_songIsRandom == isRandom) {
      debugPrint(
        '[ScheduleService] song_is_random unchanged ($isRandom), source=$source',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] Applying song_is_random from server: $isRandom (source=$source)',
    );

    _songIsRandom = isRandom;

    // Перестраиваем мега‑плейлист согласно новому режиму
    await _createMegaPlaylist();

    if (_megaPlaylistTracks.isEmpty) {
      debugPrint('[ScheduleService] Mega playlist is empty after mode change');
      return;
    }

    // Обновляем треки в аудиосервисе без прерывания текущего трека
    _audioService.setShuffledTracks(_megaPlaylistTracks);

    // Если плеер уже играет — принудительно обновляем список треков,
    // чтобы следующий трек был по новому режиму
    if (_audioService.playing || _audioService.currentTrack != null) {
      final activePlaylists = getAllActivePlaylists();
      _audioService.updateActivePlaylists(activePlaylists);
      _audioService.setShuffledTracks(_megaPlaylistTracks);
    } else {
      _audioService.setShuffledTracks(_megaPlaylistTracks);
    }

    notifyListeners();
  }
  String? getPlaylistNameForTrack(int trackId) {
    // Сначала проверяем маппинг
    final mappedName = _trackIdToPlaylistName[trackId];
    if (mappedName != null) {
      return mappedName;
    }

    // Если нет в маппинге - ищем трек во всех плейлистах
    for (final playlist in _playlists) {
      if (playlist.tracks.any((track) => track.id == trackId)) {
        // Обновляем маппинг для будущих запросов
        _trackIdToPlaylistName[trackId] = playlist.name;
        return playlist.name;
      }
    }

    return null;
  }

  Future<void> refreshMegaPlaylistManually() async {
    await _updateMegaPlaylist();
  }

  Track? getTrackById(int trackId) {
    for (final track in _megaPlaylistTracks) {
      if (track.id == trackId) {
        return track;
      }
    }

    for (final playlist in _playlists) {
      for (final track in playlist.tracks) {
        if (track.id == trackId) {
          return track;
        }
      }
    }

    return null;
  }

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
    await _switchToPlaylist(nextPlaylist);
    debugPrint(
      '[ScheduleService] ✅ Successfully switched to playlist: ${nextPlaylist.name}',
    );
  }

  /// Запуск таймера расписания (событийный подход)
  void _startScheduleTimer() {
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

    // nextPlaylist не может быть null, так как activePlaylists.first всегда возвращает значение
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
      }
    } else {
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
    // One listdir instead of N×loadCachedTrack() — accurate and fast
    final cachedIds = (await _cacheService.getCachedTrackIdToPath()).keys.toSet();
    for (final playlist in _playlists) {
      _playlistDownloadedCount[playlist.id] =
          playlist.tracks.where((t) => cachedIds.contains(t.id)).length;
    }
    notifyListeners();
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
    await _reconcileQueue(); // migration: держим очередь тёплой (источник + буфер)

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists found for mega playlist',
      );
      _megaPlaylistTracks.clear();
      return;
    }

    // Собираем скачанные треки по плейлистам.
    // getCachedTrackIdToPath(): один listdir + File.exists() для audio.mp3 —
    // быстро и фильтрует in-progress .tmp загрузки. Также возвращает пути,
    // поэтому треки в мега-плейлисте сразу получают localPath (AudioService
    // не делает дополнительных I/O для поиска файла при воспроизведении).
    final cachedIdToPath = await _cacheService.getCachedTrackIdToPath();
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = playlist.tracks
          .where((t) => cachedIdToPath.containsKey(t.id))
          .map((t) => t.localPath != null
              ? t
              : t.copyWith(localPath: cachedIdToPath[t.id]))
          .toList();
      // ВАЖНО: Перемешиваем треки внутри плейлиста только в режиме random
      // В режиме round-robin сохраняем порядок для равномерного чередования
      if (_songIsRandom) {
        downloadedTracks.shuffle();
      }
      perPlaylistTracks[playlist.id] = downloadedTracks;
      // Маппим трек -> имя плейлиста
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    final result = <Track>[];
    if (_songIsRandom) {
      // ВАЖНО: В режиме random тоже используем балансировку для равномерного распределения
      // Сначала равномерно чередуем треки из всех плейлистов (как в round-robin),
      // затем перемешиваем результат. Это гарантирует, что треки из разных плейлистов
      // будут играть с примерно одинаковой вероятностью, даже если один плейлист
      // имеет намного больше треков, чем другой.
      
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков (количество, которое есть во всех плейлистах)
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);


      // Сначала равномерно чередуем треки из всех плейлистов
      // Это гарантирует балансировку даже при большом дисбалансе количества треков
      final balancedTracks = <Track>[];
      for (int round = 0; round < minCount; round++) {
        // Перемешиваем порядок плейлистов в каждом раунде для большей случайности
        final shuffledIds = List<int>.from(ids)..shuffle();
        for (final id in shuffledIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            balancedTracks.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов с большим количеством
      // Они также распределяются равномерно
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // Перемешиваем список плейлистов для случайного распределения оставшихся треков
      remainingPlaylists.shuffle();

      // Распределяем оставшиеся треки
      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          balancedTracks.add(list[idx]);
          indices[id] = idx + 1;
        }
      }

      // ВАЖНО: Перемешиваем финальный результат для случайного порядка
      // но балансировка уже обеспечена равномерным распределением выше
      balancedTracks.shuffle();
      result.addAll(balancedTracks);

    } else {
      // Равномерное распределение: round-robin по активным плейлистам
      // ВАЖНО: Сначала равномерно чередуем треки из всех плейлистов (по 1 из каждого),
      // пока есть треки во всех плейлистах. Затем добавляем оставшиеся треки из плейлистов с большим количеством
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков (количество, которое есть во всех плейлистах)
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);


      // Сначала равномерно чередуем треки из всех плейлистов
      // Это гарантирует, что из каждого плейлиста будет сыграно примерно одинаковое количество
      for (int round = 0; round < minCount; round++) {
        // ВАЖНО: В режиме round-robin НЕ перемешиваем порядок плейлистов для строгого чередования
        // Используем фиксированный порядок для равномерного распределения
        final orderedIds = List<int>.from(ids);
        for (final id in orderedIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            result.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов, где их больше минимального
      // Они также распределяются равномерно через round-robin
      var remaining = trackCounts.values.fold<int>(
        0,
        (sum, count) => sum + (count > minCount ? count - minCount : 0),
      );

      if (remaining > 0) {
        debugPrint(
          '[ScheduleService] Adding remaining $remaining tracks from playlists with more tracks',
        );

        // Создаем список плейлистов, у которых остались треки
        final remainingPlaylists = <int>[];
        for (final id in ids) {
          final remainingInPlaylist = trackCounts[id]! - minCount;
          if (remainingInPlaylist > 0) {
            for (int i = 0; i < remainingInPlaylist; i++) {
              remainingPlaylists.add(id);
            }
          }
        }
        // ВАЖНО: В режиме round-robin НЕ перемешиваем оставшиеся треки для строгого чередования
        // Оставляем их в порядке плейлистов для равномерного распределения

        // Распределяем оставшиеся треки
        for (int i = 0; i < remainingPlaylists.length; i++) {
          final id = remainingPlaylists[i];
          final list = perPlaylistTracks[id]!;
          final idx = indices[id] ?? 0;
          if (idx < list.length) {
            result.add(list[idx]);
            indices[id] = idx + 1;
          }
        }
      }

    }
    _megaPlaylistTracks = result;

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
    // ВАЖНО: В офлайне НЕ обновляем мега-плейлист, чтобы не нарушить текущее воспроизведение
    // Мега-плейлист остается с текущими скачанными треками из кеша
    if (!_isOnline) {
      return;
    }

    // Мьютекс: при флапе интернета несколько вызовов могут прийти параллельно.
    // Каждый пересобирает _currentShuffledTracks и смещает _currentTrackIndex —
    // это приводит к зависанию плеера. Пропускаем если уже идёт обновление.
    if (_isUpdatingMegaPlaylist) {
      debugPrint('[ScheduleService] _updateMegaPlaylist skipped — already updating');
      return;
    }

    // Качество сети: если соединение слабое — не пересобираем мегаплейлист.
    // Сервер может отвечать медленно или с ошибкой — лучше играть из кеша.
    if (!_connectionIsGoodEnough) {
      debugPrint('[ScheduleService] _updateMegaPlaylist skipped — connection too slow, playing from cache');
      return;
    }

    _isUpdatingMegaPlaylist = true;
    try {
    await _reconcileQueue(); // migration: держим очередь тёплой (источник + буфер)

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists, clearing mega playlist',
      );
      _megaPlaylistTracks.clear();

      // Если плеер играл — останавливаем немедленно, не ждём следующего тика
      if (_currentActivePlaylist != null) {
        debugPrint(
          '[ScheduleService] Active playlist gone — stopping playback immediately',
        );
        _currentActivePlaylist = null;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;
        try {
          if (isPlaying) {
            await _audioService.fadeOut(const Duration(milliseconds: 2000));
          }
          await _audioService.stop();
        } catch (_) {
          await _audioService.stop();
        }
        _audioService.updateActivePlaylists([]);
        _audioService.clearAllTracks();
        notifyListeners();
      }
      return;
    }

    // Собираем скачанные треки по плейлистам
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = await _getDownloadedTracksForPlaylist(playlist);
      // ВАЖНО: Перемешиваем треки внутри плейлиста только в режиме random
      // В режиме round-robin сохраняем порядок для строгого чередования
      if (_songIsRandom) {
        downloadedTracks.shuffle();
      }
      perPlaylistTracks[playlist.id] = downloadedTracks;
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    // Формируем новый список в зависимости от режима
    final rebuilt = <Track>[];
    if (_songIsRandom) {
      // ВАЖНО: В режиме random тоже используем балансировку для равномерного распределения
      // Сначала равномерно чередуем треки из всех плейлистов (как в round-robin),
      // затем перемешиваем результат. Это гарантирует, что треки из разных плейлистов
      // будут играть с примерно одинаковой вероятностью, даже если один плейлист
      // имеет намного больше треков, чем другой.
      
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      // Сначала равномерно чередуем треки из всех плейлистов
      // Перемешиваем порядок плейлистов в каждом раунде для большей случайности
      for (int round = 0; round < minCount; round++) {
        final shuffledIds = List<int>.from(ids)..shuffle();
        for (final id in shuffledIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            rebuilt.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов с большим количеством
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // Перемешиваем список плейлистов для случайного распределения оставшихся треков
      remainingPlaylists.shuffle();

      // Распределяем оставшиеся треки
      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          rebuilt.add(list[idx]);
          indices[id] = idx + 1;
        }
      }

      // ВАЖНО: Перемешиваем финальный результат для случайного порядка
      // но балансировка уже обеспечена равномерным распределением выше
      rebuilt.shuffle();
    } else {
      // Равномерное распределение для обновления мега-плейлиста
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      // Сначала равномерно чередуем треки из всех плейлистов
      // ВАЖНО: В режиме round-robin НЕ перемешиваем порядок плейлистов для строгого чередования
      for (int round = 0; round < minCount; round++) {
        final orderedIds = List<int>.from(ids);
        for (final id in orderedIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            rebuilt.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // ВАЖНО: В режиме round-robin НЕ перемешиваем оставшиеся треки для строгого чередования
      // Оставляем их в порядке плейлистов для равномерного распределения

      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          rebuilt.add(list[idx]);
          indices[id] = idx + 1;
        }
      }
    }

    // ВАЖНО: Проверяем, изменились ли активные плейлисты
    // Если изменились, нужно перестроить мега-плейлист полностью, даже во время воспроизведения
    final prevActivePlaylistIds = _megaPlaylistTracks
        .map((t) => _trackIdToPlaylistName[t.id])
        .where((name) => name != null)
        .map(
          (name) => _playlists
              .where((p) => p.name == name)
              .map((p) => p.id)
              .firstOrNull,
        )
        .where((id) => id != null)
        .cast<int>()
        .toSet();

    final currentActivePlaylistIds = activePlaylists.map((p) => p.id).toSet();
    final activePlaylistsChanged = !_setsEqual(
      prevActivePlaylistIds,
      currentActivePlaylistIds,
    );

    // Если активные плейлисты изменились, перестраиваем полностью
    if (activePlaylistsChanged) {
      debugPrint(
        '[ScheduleService] Active playlists changed: previous=$prevActivePlaylistIds, current=$currentActivePlaylistIds',
      );

      // Полностью перестраиваем мега-плейлист
      _megaPlaylistTracks = rebuilt;

      // Обновляем треки в аудиосервисе
      if (_megaPlaylistTracks.isNotEmpty) {
        final currentTrack = _audioService.currentTrack;

        // ВАЖНО: НЕ останавливаем текущий трек, даже если он из неактивного плейлиста
        // Позволяем ему доиграть до конца, следующий трек будет из нового активного плейлиста
        if (currentTrack != null) {
          final currentTrackPlaylistName =
              _trackIdToPlaylistName[currentTrack.id];
          final isCurrentTrackFromActivePlaylist =
              currentTrackPlaylistName != null &&
              activePlaylists.any((p) => p.name == currentTrackPlaylistName);

          if (!isCurrentTrackFromActivePlaylist) {
          }

          // Проверяем, есть ли текущий трек в новом мега-плейлисте
          final currentTrackInNewPlaylist = _megaPlaylistTracks.any(
            (t) => t.id == currentTrack.id,
          );

          if (currentTrackInNewPlaylist) {
            // Текущий трек есть в новом плейлисте - находим его индекс
            final newIndex = _megaPlaylistTracks.indexWhere(
              (t) => t.id == currentTrack.id,
            );
            if (newIndex != -1) {
              // ВАЖНО: Используем безопасное обновление - не останавливаем воспроизведение
              // Текущий трек доиграет до конца, затем переключится на следующий из нового плейлиста
              _audioService.setShuffledTracks(_megaPlaylistTracks);
              // ВАЖНО: Не меняем текущий индекс сейчас - текущий трек доиграет до конца
              // После завершения трека метод next() автоматически переключится на следующий трек
              // из нового плейлиста (newIndex + 1)
            } else {
              // Текущий трек не найден в новом плейлисте - обновляем треки
              // Следующий трек будет первым из нового активного плейлиста
              debugPrint(
                '[ScheduleService] Current track not found in new mega playlist, next track will be first from active playlist',
              );
              _audioService.setShuffledTracks(_megaPlaylistTracks);
              // Устанавливаем индекс на -1 (последний трек), чтобы следующий был первым (0) из нового плейлиста
              // Это гарантирует, что при завершении текущего трека next() переключится на первый трек нового плейлиста
              _audioService.setCurrentTrackIndexForNext(
                _megaPlaylistTracks.length - 1,
              );
            }
          } else {
            // Текущего трека нет в новом плейлисте - обновляем треки
            // ВАЖНО: Текущий трек будет сохранен в AudioService как временный трек
            // Следующий трек будет первым из нового активного плейлиста
            debugPrint(
              '[ScheduleService] Current track not in new mega playlist, will be preserved as temporary. Next track will be first from active playlist.',
            );
            _audioService.setShuffledTracks(_megaPlaylistTracks);
            // ВАЖНО: НЕ устанавливаем индекс здесь - AudioService сам сохранит текущий трек
            // и установит индекс на 0 (временный трек), после завершения переключится на новый плейлист
          }
        } else {
          // Нет текущего трека - просто обновляем треки
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        }

        debugPrint(
          '[ScheduleService] Updated AudioService with rebuilt mega playlist (${_megaPlaylistTracks.length} tracks). Current track will finish, then switch to new active playlist.',
        );
      }

      // ВАЖНО: Начинаем скачивание для новых активных плейлистов
      // чтобы их треки были доступны для воспроизведения

      // Очищаем ID деактивированных плейлистов чтобы при повторной активации
      // скачивание запустилось снова.
      final deactivatedIds = prevActivePlaylistIds.difference(currentActivePlaylistIds);
      _downloadTriggeredPlaylistIds.removeAll(deactivatedIds);

      // prevActivePlaylistIds выводится из треков в мега-плейлисте, а не из
      // расписания. Пока треки нового плейлиста не скачаны, его ID отсутствует
      // в prevActivePlaylistIds и каждый вызов _updateMegaPlaylist() видит его
      // как «новый» — это приводит к повторному запуску скачивания каждую минуту.
      // _downloadTriggeredPlaylistIds запоминает, для каких плейлистов скачивание
      // уже было запущено, и предотвращает дублирование.
      final newActivePlaylistIds = currentActivePlaylistIds
          .difference(prevActivePlaylistIds)
          .difference(_downloadTriggeredPlaylistIds);

      if (newActivePlaylistIds.isNotEmpty) {
        debugPrint(
          '[ScheduleService] New active playlists detected in mega playlist update: $newActivePlaylistIds, starting download',
        );

        for (final playlistId in newActivePlaylistIds) {
          final newPlaylist = activePlaylists.firstWhere(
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

          if (newPlaylist.id != -1) {
            _downloadTriggeredPlaylistIds.add(playlistId);
            debugPrint(
              '[ScheduleService] Starting download for newly activated playlist: ${newPlaylist.name}',
            );
            // Начинаем скачивание в фоне, не блокируя основной поток
            _preloadPlaylistFirstTracksForAll(newPlaylist).catchError((e) {
              debugPrint(
                '[ScheduleService] Error starting download for ${newPlaylist.name}: $e',
              );
            });
          }
        }
      }

      notifyListeners();
      return;
    }

    // Если активные плейлисты не изменились, используем безопасное обновление
    final prevIds = _megaPlaylistTracks.map((t) => t.id).toSet();
    final newIds = rebuilt.map((t) => t.id).toSet();
    final addedIds = newIds.difference(prevIds);
    final removedIds = prevIds.difference(newIds);

    if (_audioService.playing) {
      // Во время воспроизведения: удаляем треки из неактивных плейлистов и добавляем новые
      if (removedIds.isNotEmpty || addedIds.isNotEmpty) {
        // Удаляем треки из неактивных плейлистов
        _megaPlaylistTracks.removeWhere((t) => removedIds.contains(t.id));

        // ВАЖНО: Если добавляются новые треки, проверяем, не является ли это новым активным плейлистом
        // Если да, перестраиваем мега-плейлист полностью с балансировкой, чтобы новый плейлист
        // сразу попал в воспроизведение
        if (addedIds.isNotEmpty) {
          // Определяем, из каких плейлистов новые треки
          final newTracks = <Track>[];
          for (final t in rebuilt) {
            if (addedIds.contains(t.id)) newTracks.add(t);
          }

          // Проверяем, есть ли треки из нового плейлиста (которого еще нет в текущем мега-плейлисте)
          final currentPlaylistIds = _megaPlaylistTracks
              .map((t) => _trackIdToPlaylistName[t.id])
              .where((name) => name != null)
              .map(
                (name) => _playlists
                    .where((p) => p.name == name)
                    .map((p) => p.id)
                    .firstOrNull,
              )
              .where((id) => id != null)
              .cast<int>()
              .toSet();

          final newPlaylistIds = <int>{};
          for (final track in newTracks) {
            final playlistName = _trackIdToPlaylistName[track.id];
            if (playlistName != null) {
              final playlist = _playlists.firstWhere(
                (p) => p.name == playlistName,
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
              if (playlist.id != -1 &&
                  !currentPlaylistIds.contains(playlist.id)) {
                newPlaylistIds.add(playlist.id);
              }
            }
          }

          // Если это новый активный плейлист, перестраиваем мега-плейлист полностью
          // чтобы его треки сразу попали в балансированное распределение
          if (newPlaylistIds.isNotEmpty) {

            // Полностью перестраиваем мега-плейлист с балансировкой
            _megaPlaylistTracks = List<Track>.from(rebuilt);
            _audioService.setShuffledTracks(_megaPlaylistTracks);

          } else {
            // Это просто новые треки из существующего плейлиста - добавляем их
            _megaPlaylistTracks.addAll(newTracks);
            _audioService.setShuffledTracks(_megaPlaylistTracks);

          }
        } else {
          // Только удаление треков - просто обновляем
          _audioService.setShuffledTracks(_megaPlaylistTracks);

        }
      } else {
        // ВАЖНО: Даже если ID треков не изменились, нужно проверить количество скачанных треков
        // Если количество увеличилось, значит появились новые скачанные треки
        // Нужно обновить мега-плейлист, чтобы новые треки были доступны
        final rebuiltCount = rebuilt.length;
        final currentCount = _megaPlaylistTracks.length;

        if (rebuiltCount > currentCount) {
          // APPEND-ONLY: добавляем ТОЛЬКО реально новые треки в хвост, не
          // пересобирая и не решаффля живой список и не трогая играющий индекс.
          // Подмена на перешаффленный `rebuilt` во время игры была источником
          // «скролл прыгает в 0 + шум» при периодическом апдейте (Баг 2).
          final existingIds = _megaPlaylistTracks.map((t) => t.id).toSet();
          final toAdd =
              rebuilt.where((t) => !existingIds.contains(t.id)).toList();
          if (toAdd.isNotEmpty) {
            _megaPlaylistTracks.addAll(toAdd);
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        } else {
          // Проверяем, появились ли localPath у существующих треков
          final rebuiltIds = rebuilt.map((t) => t.id).toSet();
          final currentIds = _megaPlaylistTracks.map((t) => t.id).toSet();

          // Если списки треков совпадают по ID, но могут отличаться по localPath,
          // обновляем мега-плейлист, чтобы получить актуальные localPath
          if (rebuiltIds.length == currentIds.length &&
              rebuiltIds.difference(currentIds).isEmpty) {
            // Проверяем, есть ли изменения в localPath
            bool hasLocalPathChanges = false;
            for (
              int i = 0;
              i < rebuilt.length && i < _megaPlaylistTracks.length;
              i++
            ) {
              final rebuiltTrack = rebuilt[i];
              final currentTrack = _megaPlaylistTracks[i];
              if (rebuiltTrack.localPath != currentTrack.localPath) {
                hasLocalPathChanges = true;
                break;
              }
            }

            if (hasLocalPathChanges) {
              // Обновляем localPath У СУЩЕСТВУЮЩИХ треков НА МЕСТЕ (сохраняя
              // порядок), не пересобирая и не решаффля живой список — иначе
              // периодический апдейт дёргал бы играющий индекс (Баг 2).
              final pathById = <int, String>{
                for (final t in rebuilt)
                  if (t.localPath != null && t.localPath!.isNotEmpty)
                    t.id: t.localPath!,
              };
              for (var i = 0; i < _megaPlaylistTracks.length; i++) {
                final t = _megaPlaylistTracks[i];
                final p = pathById[t.id];
                if (p != null && t.localPath != p) {
                  _megaPlaylistTracks[i] = t.copyWith(localPath: p);
                }
              }
              _audioService.setShuffledTracks(_megaPlaylistTracks);
            } else {
            }
          } else {
          }
        }
      }
      return;
    }

    // Если не играет — можно перестроить полностью
    if (rebuilt.length != _megaPlaylistTracks.length ||
        !_tracksListsEqual(rebuilt, _megaPlaylistTracks)) {
      _megaPlaylistTracks = rebuilt;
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
        }
      }
      if (_megaPlaylistTracks.isNotEmpty) {
        _audioService.setShuffledTracks(_megaPlaylistTracks);
      }
    } else {
    }

    // ВАЖНО: Уведомляем UI об обновлении мега-плейлиста
    // чтобы кнопка черного списка обновилась при изменении количества треков
    notifyListeners();
    } finally {
      _isUpdatingMegaPlaylist = false;
    }
  }

  /// Сравнивает два списка треков
  bool _tracksListsEqual(List<Track> list1, List<Track> list2) {
    if (list1.length != list2.length) return false;

    final ids1 = list1.map((t) => t.id).toSet();
    final ids2 = list2.map((t) => t.id).toSet();

    return ids1.containsAll(ids2) && ids2.containsAll(ids1);
  }

  /// Сравнивает два набора для равенства
  bool _setsEqual<T>(Set<T> set1, Set<T> set2) {
    if (set1.length != set2.length) return false;
    return set1.containsAll(set2) && set2.containsAll(set1);
  }

  /// Проверяет качество соединения: делает HEAD-запрос к серверу с коротким таймаутом.
  /// Если сервер не ответил за [_connectionQualityTimeout] — считаем соединение слабым.
  /// Результат сохраняется в [_connectionIsGoodEnough] и возвращается.
  /// При слабом соединении мегаплейлист не пересобирается — играем из кеша.
  Future<bool> _checkConnectionQuality() async {
    if (!_isOnline) {
      _connectionIsGoodEnough = false;
      return false;
    }
    try {
      final sw = Stopwatch()..start();
      await _apiService.getSettings().timeout(
        _connectionQualityTimeout,
        onTimeout: () => null,
      );
      sw.stop();
      final good = sw.elapsed < _connectionQualityTimeout;
      _connectionIsGoodEnough = good;
      debugPrint(
        '[ScheduleService] Connection quality: ${sw.elapsed.inMilliseconds}ms → ${good ? "good" : "slow (skip mega rebuild)"}',
      );
      return good;
    } catch (_) {
      _connectionIsGoodEnough = false;
      return false;
    }
  }

  /// Запускает периодическое обновление мега-плейлиста
  void _startMegaPlaylistUpdateTimer() {
    _megaPlaylistUpdateTimer?.cancel();
    _megaPlaylistUpdateTimer = Timer.periodic(_megaPlaylistUpdateInterval, (_) {
      // ВАЖНО: Проверяем интернет перед обновлением мега-плейлиста
      // В офлайне не обновляем, чтобы не нарушить текущее воспроизведение
      if (_isOnline) {
        _updateMegaPlaylist();
      } else {
      }
    });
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

    // Подключаем callback для завершения трека: подгружаем треки и обновляем мега-плейлист
    _audioService.onTrackCompleted = () async {
      debugPrint(
        '[ScheduleService] Track completed - downloading next tracks and updating playlist',
      );

      // ВАЖНО: После завершения трека скачиваем 2 трека и обновляем мега-плейлист
      // Это нужно делать после завершения, чтобы не переключать треки на середине
      try {
        // ВАЖНО: Сначала проверяем, изменились ли активные плейлисты по времени
        // Это нужно для случаев, когда плейлист закончился по расписанию
        final now = getNowSynced();
        final activePlaylists = getAllActivePlaylists(now);
        final currentActiveIds = activePlaylists.map((p) => p.id).toSet();

        // Получаем ID плейлистов из треков в текущем мега-плейлисте
        final previousActiveIds = _trackIdToPlaylistName.values
            .toSet()
            .map((name) {
              return _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .firstOrNull;
            })
            .where((id) => id != null)
            .cast<int>()
            .toSet();

        // Также добавляем текущий активный плейлист, если он есть
        if (_currentActivePlaylist != null) {
          previousActiveIds.add(_currentActivePlaylist!.id);
        }

        // Проверяем, изменились ли активные плейлисты
        final activePlaylistsChanged =
            !_setsEqual(currentActiveIds, previousActiveIds) ||
            (activePlaylists.isNotEmpty && _megaPlaylistTracks.isEmpty) ||
            (activePlaylists.isEmpty && _megaPlaylistTracks.isNotEmpty);

        if (activePlaylistsChanged) {
          // Обновляем текущий активный плейлист
          if (activePlaylists.isNotEmpty) {
            _currentActivePlaylist = activePlaylists.first;
            _audioService.updateActivePlaylists(activePlaylists);
          } else {
            // ВАЖНО: Если нет активных плейлистов, останавливаем воспроизведение
            debugPrint(
              '[ScheduleService] No active playlists after track completion, stopping playback',
            );
            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);
            _audioService.clearAllTracks();
            await _audioService.stop();
            notifyListeners();
            return;
          }
        }

        // ВАЖНО: Проверяем, есть ли активные плейлисты после обновления
        // Если нет - останавливаем воспроизведение
        if (activePlaylists.isEmpty) {
          debugPrint(
            '[ScheduleService] No active playlists after track completion, stopping playback',
          );
          _currentActivePlaylist = null;
          _megaPlaylistTracks.clear();
          _audioService.updateActivePlaylists([]);
          _audioService.clearAllTracks();
          await _audioService.stop();
          notifyListeners();
          return;
        }

        // Получаем текущий трек для определения плейлиста
        final currentTrack = _audioService.currentTrack;
        if (currentTrack != null) {
          // Находим плейлист для текущего трека
          final playlistName = _trackIdToPlaylistName[currentTrack.id];
          if (playlistName != null) {
            final playlist = _playlists.firstWhere(
              (p) => p.name == playlistName,
              orElse: () =>
                  _currentActivePlaylist ??
                  Playlist(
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
              // Запускаем подгрузку треков после завершения
              await onTrackStarted(currentTrack.id);
            }
          }
        }

        // Обновляем мега-плейлист после завершения трека
        // Это обновит мега-плейлист на основе текущих активных плейлистов
        await _updateMegaPlaylist();

        // ВАЖНО: Во время кроссфейда не обновляем треки в AudioService —
        // это сбивает текущий индекс и вызывает пропуск трека.
        // refreshDownloadedTracks и setShuffledTracks применяем только
        // когда кроссфейд уже завершён.
        if (!_audioService.isCrossfading) {
          await _audioService.refreshDownloadedTracks();


        } else {
          debugPrint(
            '[ScheduleService] Crossfade in progress — skipping setShuffledTracks to avoid track skip',
          );
        }

      } catch (e) {
        debugPrint(
          '[ScheduleService] Error downloading tracks after completion: $e',
        );
      }
    };

    // Подписываемся на изменения состояния плеера, чтобы отлавливать паузы/возобновления
    try {
      _playerStateSubscription = _audioService.playerStateStream.cast<ja.PlayerState>().listen((playerState) {
        try {
          final isPlaying = playerState.playing;

          // Переход: paused -> playing (resume)
          if (!_wasPlaying && isPlaying) {
            debugPrint('[ScheduleService] Detected resume from pause');
            // Сбрасываем дедупликацию, чтобы принудительно отправить текущий трек
            _lastSentCurrentSongId = null;
            final curr = _audioService.currentTrack;
            if (curr != null && _authCode != null) {
                debugPrint('[ScheduleService] Sending current song on resume id=${curr.id}');
              _apiService.sendCurrentSong(curr.id, _authCode!).catchError((e) {
                debugPrint('[ScheduleService] Error sending current_song on resume: $e');
              });
              _lastSentCurrentSongId = curr.id;
            }
          }

          // Переход: playing -> paused
          if (_wasPlaying && !isPlaying) {
            _lastSentCurrentSongId = null;
          }

          _wasPlaying = isPlaying;
        } catch (e) {
          debugPrint('[ScheduleService] Error in playerState listener: $e');
        }
      });
    } catch (e) {
      debugPrint('[ScheduleService] Failed to subscribe to playerStateStream: $e');
    }

    // Подключаем callback для смены трека: сразу обновляем UI
    _audioService.onTrackSwitched = () {
      // Синхронизируем индекс трека с реально играющим
      _audioService.syncCurrentTrackWithPlayer();
      // Сразу обновляем UI, чтобы инфо о треке обновилось немедленно
      notifyListeners();
      // При естественном переключении также инициируем отправку current_song.
      // Используем _sendCurrentSongWhenPlaying чтобы дождаться реального начала проигрывания
      try {
        final curr = _audioService.currentTrack;
        if (curr != null) {

          _sendCurrentSongWhenPlaying(curr.id);
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error scheduling send on track switch: $e');
      }
    };

    // Подключаем callback для уведомления о смене плейлиста
    _audioService.onPlaylistChanged = () {
      // Обновляем текущий активный плейлист из AudioService
      _currentActivePlaylist = _audioService.currentPlaylist;
      notifyListeners();
    };

    // Подключаем callback для уведомления о готовности плейлиста
    _audioService.onPlaylistReady = () {

      // Помечаем текущий активный плейлист как готовый к воспроизведению
      if (_currentActivePlaylist != null) {
        _playlistReadyToPlay[_currentActivePlaylist!.id] = true;
      }

      // ВАЖНО: Если текущий плейлист в AudioService - это мега-плейлист (ID = -1),
      // помечаем его как готовый тоже
      final audioPlaylist = _audioService.currentPlaylist;
      if (audioPlaylist != null && audioPlaylist.id == -1) {
        _playlistReadyToPlay[-1] = true;
      }

      notifyListeners();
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
        await _prepareNextPlaylist();
      } else {
        // Обычное переключение
        await _switchToNextActivePlaylist();
      }
    };

    // Подключаем callback для удаления трека из мега-плейлиста
    _audioService.onRemoveTrackFromMegaPlaylist = (int trackId) {
      removeTrackFromMegaPlaylist(trackId);
    };

    // ── Queue-driven selection (migration branch) ──
    // Колбэки привязаны; AudioService начнёт их звать на этапе флипа селекции.
    _audioService.onRequestNextTrack = requestNextTrack;
    _audioService.onRequestPreviousTrack = () => _playbackQueue.previous();
    _audioService.onPeekNextTrack = () => _playbackQueue.next;

    // Передаем сервисы в AudioPlayerService
    _audioService.setCacheService(_cacheService);
    _audioService.setApiService(_apiService);
    // AuthCode будет установлен позже в initialize()

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      // Дебаунс 2с: при флапе интернета события приходят пачками (5-10 за секунду).
      // Без дебаунса каждое offline→online запускает _updateMegaPlaylist в фоне,
      // что конкурирует с воспроизведением. Обрабатываем только стабильное конечное состояние.
      _connectivityDebounceTimer?.cancel();
      _connectivityDebounceTimer = Timer(const Duration(seconds: 2), () {
      final wasOnline = _isOnline;
      _isOnline = !results.contains(ConnectivityResult.none);

      if (_isOnline && !wasOnline) {
        // Интернет появился
        debugPrint('[ScheduleService] Internet connection restored');
        _notificationController.add('internet_restored');

        // ВАЖНО: Сбрасываем флаг паузы скачивания при восстановлении интернета
        _isDownloadPaused = false;

        // ВАЖНО: Выполняем обновления в фоне, чтобы не блокировать воспроизведение
        // Используем unawaited для асинхронных операций
        Future.microtask(() async {
          try {
            // Пересинхронизируем NTP сразу — системное время могло быть неверным
            // (ПК загрузился без сети) и только что исправилось OS.
            // Если дельта изменилась > 30 сек — расписание пересчитается автоматически.
            await _resyncNtpAndCheckSchedule();

            // Повторная синхронизация через 15 сек: Windows NTP иногда срабатывает
            // через несколько секунд ПОСЛЕ появления интернета, а не одновременно.
            // Второй вызов ловит этот "поздний" прыжок системных часов.
            Future.delayed(const Duration(seconds: 15), () {
              if (!_isDisposed && _isOnline) {
                _resyncNtpAndCheckSchedule().catchError((e) {
                  debugPrint('[ScheduleService] Delayed NTP re-sync error: $e');
                });
              }
            });

            // Если была загрузка когда отключился интернет, возобновляем
            if (_wasDownloadingWhenOffline) {
              _wasDownloadingWhenOffline = false;
              final now = getNowSynced();
              final activePlaylist = _playlists
                  .where((playlist) => playlist.isActiveAt(now))
                  .firstOrNull;
              if (activePlaylist != null &&
                  !isPlaylistReadyToPlay(activePlaylist.id)) {
                // Запускаем загрузку в фоне, не блокируя воспроизведение
                startProgressiveDownload(activePlaylist).catchError((e) {
                  debugPrint(
                    '[ScheduleService] Error resuming download after internet restore: $e',
                  );
                });
              }
            }

            // Обновляем мега-плейлист в фоне, если нужно
            // Но не блокируем текущее воспроизведение
            if (_audioService.playing || _audioService.currentTrack != null) {
              // Плеер играет - обновляем мега-плейлист в фоне без прерывания
              // ВАЖНО: После обновления мега-плейлиста синхронизируем текущий индекс трека
              _updateMegaPlaylist()
                  .then((_) {
                    // Синхронизируем индекс трека после обновления мега-плейлиста
                    // чтобы гарантировать корректное переключение на следующий трек
                    _audioService.syncCurrentTrackWithPlayer();
                  })
                  .catchError((e) {
                    debugPrint(
                      '[ScheduleService] Error updating mega playlist after internet restore: $e',
                    );
                  });
            }
          } catch (e) {
            debugPrint('[ScheduleService] Error handling internet restore: $e');
          }
        });
      } else if (!_isOnline && wasOnline) {
        // Интернет пропал
        debugPrint('[ScheduleService] Internet connection lost');

        // Запоминаем, была ли загрузка
        _wasDownloadingWhenOffline = _isDownloading;

        // Приостанавливаем загрузку
        if (_isDownloading) {
          pauseDownload();
        }

        // ВАЖНО: Мега-плейлист НЕ изменяется при отключении интернета
        // Он остается с текущими треками из кеша, чтобы плеер мог продолжать играть
        // В офлайне плеер будет использовать только скачанные треки из мега-плейлиста
        debugPrint(
          '[ScheduleService] Mega playlist preserved (${_megaPlaylistTracks.length} tracks) - will continue playing from cache in offline mode',
        );

        // ВАЖНО: В офлайне обновляем список треков в аудиосервисе, чтобы он содержал
        // только скачанные треки из мега-плейлиста (без попыток скачать новые)
        if (_megaPlaylistTracks.isNotEmpty) {
          // Обновляем список треков, сохраняя временные треки из кеша
          // ВАЖНО: Делаем это даже если плеер не играет, чтобы треки были доступны для переключения
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        } else {
        }

        _notificationController.add('internet_lost');
      }
      }); // end debounce timer
    });
  }

  /// Установка CommercialService для интеграции рекламы
  void setCommercialService(CommercialService commercialService) {
    _commercialService = commercialService;

    // ВАЖНО: Передаем функцию получения синхронизированного времени (NTP)
    // чтобы реклама использовала правильное время вместо локального времени телефона
    _commercialService?.getNowSynced = getNowSynced;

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

    // Проверяем, есть ли хотя бы один плейлист с 1+ скачанным треком (офлайн-режим)
    bool hasReadyPlaylist = false;
    for (final playlist in _playlists) {
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= 1) {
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
  Future<bool> initialize(
    String authCode, {
    bool checkAuth = true,
    VoidCallback? onPlaylistsLoaded,
  }) async {
    _isDisposed = false;
    _authCode = authCode;
    _checkAuth = checkAuth;

    // ВАЖНО: Контроллеры не закрываются в logout, только в dispose()
    // Это позволяет использовать их после повторной инициализации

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

    debugPrint(
      '[ScheduleService] Cleared old playlists and data for new account',
    );

    // Cache-first: загружаем кеш мгновенно.
    // Если кеш есть — стартуем немедленно, API обновится через плановый таймер.
    // Если кеша нет (первый запуск) — ждём API с коротким таймаутом 10 сек.
    await _loadPlaylistsFromCache();
    final hasCache = _playlists.isNotEmpty;
    debugPrint('[ScheduleService] Cache-first: hasCache=$hasCache (${_playlists.length} playlists)');

    try {
      if (hasCache) {
        // Кеш есть — плейлисты уже в _playlists. API обновится через _playlistCheckTimer.
        debugPrint('[ScheduleService] Cache-first: using cached playlists, skipping blocking API call');
      } else {
        // Кеша нет — ждём API. Таймаут 10 сек вместо 30 сек (Dio default).
        debugPrint('[ScheduleService] No cache: waiting for API (max 10s)');
        await _loadPlaylistsFromApi().timeout(const Duration(seconds: 10));
      }

      // ВАЖНО: Уведомляем о загрузке плейлистов СРАЗУ (для скрытия splash screen)
      // до всех других операций, которые могут занять время
      onPlaylistsLoaded?.call();
      debugPrint(
        '[ScheduleService] Playlists ready, callback executed for splash screen',
      );

      // Синхронизируем NTP сразу при старте — до проверки расписания.
      // _startSyncTimer() только запускает 30-минутный таймер без немедленного вызова,
      // поэтому _serverTimeDelta оставался null и getNowSynced() возвращало
      // неправильное системное время → плейлисты не активны → автозапуск не срабатывал.
      await syncNtpTime().timeout(
        const Duration(seconds: 5),
        onTimeout: () => debugPrint('[NTP] Initial sync timeout — using system time'),
      );

      // Запускаем таймеры (быстрая операция)
      _startScheduleTimer();
      _startSyncTimer();
      _startPlaylistCheckTimer();

      // Загружаем song_is_random в фоне — некритичная настройка, не должна
      // блокировать инициализацию. На кiosk-машинах сеть может не быть готова
      // сразу при старте, и каждый await здесь = задержка на сплеш-скрине.
      if (_authCode != null) {
        final codeForBg = _authCode!;
        _apiService
            .getSongIsRandomSetting(codeForBg)
            .timeout(const Duration(seconds: 10), onTimeout: () => null)
            .then((setting) {
              if (setting != null) {
                _applySongRandomSetting(setting, source: 'initialize').catchError(
                  (e) => debugPrint('[ScheduleService] Error applying song_is_random: $e'),
                );
              }
            })
            .catchError((e) {
              debugPrint('[ScheduleService] Error loading song_is_random: $e');
            });
      }

      // Создаем мега-плейлист БЕЗ предзагрузки (для быстрого старта UI)
      // Выполняем в фоне, не блокируем инициализацию
      _createMegaPlaylist()
          .then((_) {
            _startMegaPlaylistUpdateTimer();
            debugPrint('[ScheduleService] Mega playlist created in background');
          })
          .catchError((e) {
            debugPrint('[ScheduleService] Error creating mega playlist: $e');
          });

      // ВАЖНО: Предзагрузка треков выполняется В ФОНЕ после возврата из initialize()
      // чтобы не блокировать splash screen
      debugPrint(
        '[ScheduleService] Starting background preload of first 2 tracks per playlist...',
      );
      preloadAllPlaylists()
          .then((_) {
            debugPrint('[ScheduleService] Background preload completed');
            _createMegaPlaylist().then((_) {});
            // После загрузки треков проверяем лимит кеша.
            // Удаляем треки, которых нет ни в одном текущем плейлисте и старше 10 дней.
            _evictInactiveTracksIfOverLimit();
          })
          .catchError((e) {
            debugPrint('[ScheduleService] Error in background preload: $e');
          });

      // ВАЖНО: НЕ вызываем setShuffledTracks здесь, так как плейлист будет установлен
      // позже через AppProvider.setPlaylist, который уже содержит треки из мега-плейлиста
      // Если мега-плейлист создан, он будет использован в AppProvider
      if (_megaPlaylistTracks.isNotEmpty) {
      }

      // НЕ переключаем плейлист автоматически при инициализации
      // Это будет сделано позже через AppProvider
      _isInitializing = true;
      debugPrint('[ScheduleService] Initialization completed');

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
        if (_playlists.isNotEmpty) {
          debugPrint('[ScheduleService] Loaded ${_playlists.length} playlists from cache, starting offline mode');
          // Устанавливаем активный плейлист по расписанию
          final now = getNowSynced();
          _currentActivePlaylist = _playlists
              .where((p) => p.isActiveAt(now))
              .firstOrNull;
          if (_currentActivePlaylist != null) {
            _audioService.updateActivePlaylists([_currentActivePlaylist!]);
          }
          // Создаём мега-плейлист из кэшированных данных
          _createMegaPlaylist().catchError((e) {
            debugPrint('[ScheduleService] Error creating mega playlist in offline mode: $e');
          });
          _startScheduleTimer();
          _startSyncTimer();
          _startPlaylistCheckTimer();
          _isInitializing = true;
        }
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
      _playlists = await _apiService.getPlaylists(
        _authCode!,
        checkAuth: _checkAuth,
      );

      await _cacheService.cachePlaylists(_playlists);

      debugPrint(
        '[ScheduleService] Loaded ${_playlists.length} playlists from API',
      );

      // После загрузки плейлистов проверяем активный плейлист
      final now = getNowSynced();
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {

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
    debugPrint('[ScheduleService] Loading playlists from cache (SQLite)...');
    final t0 = DateTime.now();
    _playlists = await _cacheService.getCachedPlaylists();
    final ms = DateTime.now().difference(t0).inMilliseconds;
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache in ${ms}ms',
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

    // ВАЖНО: Проверяем интернет перед обновлением плейлистов
    // Если интернета нет, не обновляем плейлисты, чтобы не нарушить мега-плейлист
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, skipping server fetch (preserving mega playlist)',
      );
      // Но всё равно проверяем локальное расписание — вдруг плейлист стал активным по времени
      if (_playlists.isNotEmpty) {
        await _checkLocalScheduleOnly();
      }
      return;
    }

    // Проверяем качество соединения. getSettings() уже делает реальный запрос →
    // используем его как ping. Если медленно — пропускаем обновление с сервера,
    // играем из кеша. Это также покрывает проверку токена (401 → auto-logout).
    try {
      // Проверяем качество соединения И валидность токена одним запросом.
      // Если сервер отвечает медленно — продолжаем с кешем, мегаплейлист не трогаем.
      try {
        final connectionGood = await _checkConnectionQuality();
        if (!connectionGood) {
          debugPrint(
            '[ScheduleService] Connection too slow — skipping server update, keeping cache',
          );
          if (_playlists.isNotEmpty) {
            await _checkLocalScheduleOnly();
          }
          return;
        }
      } on UnauthorizedException {
        debugPrint('[ScheduleService] Token invalidated (another device logged in?) — logging out');
        rethrow;
      } catch (_) {
        // Сетевая ошибка — не критично, продолжаем
      }

      await _updatePlaylistsFromServer(_authCode!);

      // ВАЖНО: Также проверяем настройки воспроизведения при периодической проверке
      if (_authCode != null) {
        try {
          final setting = await _apiService.getSongIsRandomSetting(_authCode!);
          if (setting != null) {
            await _applySongRandomSetting(
              setting,
              source: 'periodic_check',
            );
          }
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error loading song_is_random during periodic check: $e',
          );
        }
      }
      
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK COMPLETED =====',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Error during playlist check: $e');
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK FAILED =====',
      );
      // При сетевых ошибках продолжаем работать с кешем
      // ВАЖНО: Не обновляем мега-плейлист при ошибке, чтобы сохранить текущее состояние
      if (e is! UnauthorizedException) {
        debugPrint(
          '[ScheduleService] Network error, continuing with cached playlists (mega playlist preserved)',
        );
      }
      // UnauthorizedException уже обработан callback'ом в ApiService
    }
  }

  /// Проверка локального расписания без обращения к серверу (для офлайн-режима).
  /// Запускает воспроизведение, если плейлист стал активным по времени, а плеер остановлен.
  Future<void> _checkLocalScheduleOnly() async {
    final now = getNowSynced();
    final active = getAllActivePlaylists(now);
    final isPlaying = _audioService.playing || _audioService.currentTrack != null;
    final previousActiveId = _currentActivePlaylist?.id;
    final currentActiveIds = active.map((p) => p.id).toSet();

    // Текущий плейлист стал неактивным
    if (previousActiveId != null && !currentActiveIds.contains(previousActiveId)) {
      debugPrint('[ScheduleService] (offline) Current playlist became inactive, stopping');
      if (isPlaying) {
        try {
          await _audioService.fadeOut(const Duration(milliseconds: 2000));
          await _audioService.stop();
        } catch (_) {
          await _audioService.stop();
        }
      }
      _currentActivePlaylist = null;
      _megaPlaylistTracks.clear();
      _audioService.updateActivePlaylists([]);
      _audioService.clearAllTracks();
      notifyListeners();
      return;
    }

    // Появился активный плейлист, а плеер остановлен — запускаем только если
    // есть хотя бы 1 трек в кеше. Без кеша в офлайне запуск бессмысленен.
    if (active.isNotEmpty && !isPlaying && _currentActivePlaylist == null) {
      final hasCached = await _hasAnyCachedTracksForPlaylist(active.first);
      if (hasCached) {
        debugPrint('[ScheduleService] (offline) New active playlist by schedule, starting playback from cache');
        await _switchToPlaylist(active.first);
        notifyListeners();
      } else {
        debugPrint('[ScheduleService] (offline) Active playlist found but no cached tracks — skipping autoplay');
      }
    }
  }

  /// Возвращает true если у плейлиста есть хотя бы 1 трек в локальном кеше.
  Future<bool> _hasAnyCachedTracksForPlaylist(Playlist playlist) async {
    for (final track in playlist.tracks) {
      if (await _cacheService.isTrackCached(track.id)) return true;
    }
    return false;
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
        final hadPlaylistsBefore = _playlists.isNotEmpty;

        if (hadPlaylistsBefore) {
          // Сервер вернул пустой список, но раньше плейлисты были.
          // Это чаще всего временный глюк сервера (500, таймаут ответа, CDN сбой).
          // НЕ останавливаем плеер и НЕ стираем кеш — продолжаем играть из кеша.
          // При следующем тике (через 1 мин) сервер, скорее всего, вернёт нормальный ответ.
          debugPrint(
            '[ScheduleService] Server returned empty playlists but we had ${_playlists.length} before — treating as server glitch, keeping cache and playback',
          );
          _notificationController.add('playlists_empty');
          return; // ранний выход без stop() и без сброса кеша
        }

        // Плейлистов не было и сейчас нет — это нормальная ситуация (новый аккаунт).
        debugPrint(
          '[ScheduleService] No playlists returned from server and none cached — stopping',
        );
        await _audioService.stop();
        _playlists = [];
        _currentActivePlaylist = null;
        await _cacheService.cachePlaylists(_playlists);
        _notificationController.add('playlists_empty');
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
        await _handleCurrentPlaylistChanges(oldCurrentPlaylistId, oldPlaylists);

        // ВАЖНО: Если плеер остановлен, но появились активные плейлисты - запускаем их
        final now = getNowSynced();
        final activePlaylists = getAllActivePlaylists(now);
        final isPlaying = _audioService.playing || _audioService.currentTrack != null;
        
        if (!isPlaying && activePlaylists.isNotEmpty && _currentActivePlaylist == null) {
          debugPrint(
            '[ScheduleService] Player is stopped but active playlists found, starting playback',
          );
          final activePlaylist = activePlaylists.first;
          await _switchToPlaylist(activePlaylist);
        }

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[ScheduleService] Playlists updated successfully');

        // Запускаем предварительную загрузку первых 2 треков всех плейлистов
        // Это поможет избежать зависаний при переключении плейлистов
        _preloadAllPlaylistsInBackground();

        // После обновления списка плейлистов пересобираем мега‑плейлист
        // и безопасно обновляем состояние аудиосервиса без прерывания текущего трека
        try {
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

        // ВАЖНО: Проверяем активные плейлисты даже если плейлисты не изменились,
        // так как расписание могло измениться (время работы плейлистов)
        final now = getNowSynced();
        final active = getAllActivePlaylists(now);
        
        // Проверяем, изменились ли активные плейлисты по расписанию
        final previousActiveId = _currentActivePlaylist?.id;
        final currentActiveIds = active.map((p) => p.id).toSet();
        final wasActiveBefore = previousActiveId != null && currentActiveIds.contains(previousActiveId);
        final isActiveNow = active.isNotEmpty;
        final activePlaylistsChangedBySchedule = !wasActiveBefore || (isActiveNow && _currentActivePlaylist == null);
        
        // Если активные плейлисты изменились по расписанию
        if (activePlaylistsChangedBySchedule) {
          debugPrint(
            '[ScheduleService] Active playlists changed by schedule (no server changes)',
          );
          
          // Если текущий плейлист стал неактивным
          if (previousActiveId != null && !currentActiveIds.contains(previousActiveId)) {
            debugPrint(
              '[ScheduleService] Current playlist became inactive, stopping playback',
            );
            final isPlaying = _audioService.playing || _audioService.currentTrack != null;
            if (isPlaying) {
              try {
                await _audioService.fadeOut(const Duration(milliseconds: 2000));
                await _audioService.stop();
              } catch (e) {
                await _audioService.stop();
              }
            } else {
              await _audioService.stop();
            }
            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);
            _audioService.clearAllTracks();
            notifyListeners();
          }
          
          // Если появились активные плейлисты, а плеер остановлен
          if (active.isNotEmpty) {
            final isPlaying = _audioService.playing || _audioService.currentTrack != null;
            if (!isPlaying && _currentActivePlaylist == null) {
              debugPrint(
                '[ScheduleService] New active playlist appeared, starting playback',
              );
              final activePlaylist = active.first;
              await _switchToPlaylist(activePlaylist);
              notifyListeners();
            } else if (_currentActivePlaylist?.id != active.first.id) {
              // Текущий плейлист не совпадает с активным - обновляем
              debugPrint(
                '[ScheduleService] Updating current playlist to active one',
              );
              _currentActivePlaylist = active.first;
              _audioService.updateActivePlaylists(active);
              notifyListeners();
            }
          }
        }

        // Проверяем, изменились ли активные плейлисты
        // Получаем ID плейлистов из треков в текущем мега-плейлисте
        final previousActiveIds = _trackIdToPlaylistName.values
            .toSet()
            .map((name) {
              return _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .toSet();
            })
            .fold(<int>{}, (acc, ids) => acc..addAll(ids));

        // Также добавляем текущий активный плейлист, если он есть
        if (_currentActivePlaylist != null) {
          previousActiveIds.add(_currentActivePlaylist!.id);
        }

        // Активные плейлисты изменились если:
        // 1. Множества ID не равны
        // 2. Ранее не было активных (мега-плейлист пуст), а теперь есть
        // 3. Ранее были активные, а теперь нет
        final activePlaylistsChanged =
            !_setsEqual(currentActiveIds, previousActiveIds) ||
            (active.isNotEmpty && _megaPlaylistTracks.isEmpty) ||
            (active.isEmpty && _megaPlaylistTracks.isNotEmpty);

        if (activePlaylistsChanged) {
          debugPrint(
            '[ScheduleService] Active playlists changed: previous=$previousActiveIds, current=$currentActiveIds',
          );
        }

        if (active.isNotEmpty) {
          final hasAudioPlaylist = _audioService.currentPlaylist != null;
          final hasMegaTracks = _megaPlaylistTracks.isNotEmpty;

          // Обновляем мега-плейлист если:
          // 1. Нет плеера или мега-треков (инициализация)
          // 2. Активные плейлисты изменились
          if (!hasAudioPlaylist || !hasMegaTracks || activePlaylistsChanged) {
            if (activePlaylistsChanged) {
              debugPrint(
                '[ScheduleService] Active playlists changed, recreating mega playlist from scratch',
              );
              // Обновляем текущий активный плейлист (берем первый, если несколько)
              _currentActivePlaylist = active.first;

              // ВАЖНО: Если мегаплейлист был пуст (после отсутствия активных плейлистов),
              // всегда создаем его заново с нуля, чтобы начать с первого трека
              // НО НЕ если плеер играет - в этом случае используем безопасное обновление
              final isPlayerActive =
                  _audioService.playing || _audioService.currentTrack != null;

              if (_megaPlaylistTracks.isEmpty ||
                  (!isPlayerActive && _audioService.currentPlaylist == null)) {
                debugPrint(
                  '[ScheduleService] Mega playlist was empty or player was stopped, creating fresh mega playlist from scratch',
                );
                // Полностью очищаем мега-плейлист перед созданием нового
                _megaPlaylistTracks.clear();
                // ВАЖНО: Очищаем треки ТОЛЬКО если плеер не активен
                if (!isPlayerActive) {
                  _audioService.clearAllTracks();
                }
                await _createMegaPlaylist();
              } else {
                // Если мегаплейлист был не пуст и плеер играет, обновляем его безопасно
                await _updateMegaPlaylist();
              }

              // Обновляем список активных плейлистов в аудиосервисе
              _audioService.updateActivePlaylists(active);

              // ВАЖНО: Помечаем все активные плейлисты как готовые к воспроизведению
              // Это нужно для активации кнопки play/pause
              // Для мега-плейлиста используем ID = -1
              _playlistReadyToPlay[-1] = true;
              for (final activePlaylist in active) {
                _playlistReadyToPlay[activePlaylist.id] = true;
              }

              // ВАЖНО: НЕ останавливаем воспроизведение - используем безопасное обновление
              // которое сохранит обновление в pending, если плеер играет
              // Обновление будет применено при следующем переключении трека
              if (_megaPlaylistTracks.isNotEmpty) {
                // ВАЖНО: Если мега-плейлист был создан заново (был пуст),
                // НО только если плеер НЕ играет - иначе используем безопасное обновление
                if (_audioService.currentPlaylist == null &&
                    !_audioService.playing) {
                  debugPrint(
                    '[ScheduleService] Setting new mega playlist from scratch (player was cleared and not playing)',
                  );
                  // Создаем виртуальный Mega Playlist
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

                  // Обновляем список активных плейлистов в аудиосервисе
                  _audioService.updateActivePlaylists(active);

                  // Устанавливаем плейлист полностью заново (только если не играет)
                  await _audioService.setPlaylist(
                    megaPlaylist,
                    isInitialization: true,
                    useExistingShuffle: true,
                  );

                  debugPrint(
                    '[ScheduleService] Mega playlist set from scratch, starting from first track',
                  );
                } else {
                  // Если плейлист уже был установлен ИЛИ плеер играет - обновляем треки напрямую
                  if (_audioService.playing ||
                      _audioService.currentTrack != null) {
                    debugPrint(
                      '[ScheduleService] Player is playing, updating shuffled tracks directly',
                    );
                    _audioService.setShuffledTracks(_megaPlaylistTracks);
                    // Обновляем список активных плейлистов без остановки
                    _audioService.updateActivePlaylists(active);
                  } else {
                    // Если плейлист уже был установлен, просто обновляем треки
                    await _audioService.refreshDownloadedTracks();
                  }
                }

                // ВАЖНО: Уведомляем UI ТОЛЬКО если есть треки (минимум 2)
                // чтобы не показывать схлопнутый плеер без данных
                if (_megaPlaylistTracks.length >= 2) {
                  // Уведомляем UI СРАЗУ после обновления треков, ДО начала воспроизведения
                  // чтобы UI обновился синхронно
                  notifyListeners();

                  // Даем время для обновления UI перед началом воспроизведения
                  await Future.delayed(const Duration(milliseconds: 300));
                } else {
                }

                // Автоматически запускаем воспроизведение только если пользователь
                // не поставил на паузу явно. Намерение паузы уважается при любом
                // обновлении расписания с сервера.
                // ВАЖНО: playing=false бывает кратко во время кроссфейда/setSource/буферизации.
                // Добавляем проверку currentTrack чтобы не запускать play() если трек уже идёт.
                final isActuallyIdle = !_audioService.playing &&
                    !_audioService.isCrossfading &&
                    (_audioService.currentTrack == null || _audioService.isPausedByUser);
                if (isActuallyIdle &&
                    !_audioService.isPausedByUser &&
                    _megaPlaylistTracks.length >= 2) {
                  debugPrint(
                    '[ScheduleService] Auto-starting playback after active playlist change detected from server',
                  );
                  // Даем дополнительное время для обновления треков
                  await Future.delayed(const Duration(milliseconds: 500));
                  try {
                    await _audioService.play();
                    debugPrint(
                      '[ScheduleService] Playback started successfully after active playlists change',
                    );
                    // Уведомляем UI после успешного запуска воспроизведения
                    notifyListeners();
                  } catch (e) {
                    debugPrint(
                      '[ScheduleService] Error auto-starting playback after change: $e',
                    );
                    // Уведомляем UI даже при ошибке
                    notifyListeners();
                  }
                }
              } else {
                // НЕ уведомляем UI если треков нет (меньше 2)
                // чтобы не показывать схлопнутый плеер без данных
                debugPrint(
                  '[ScheduleService] Mega playlist is empty after update, NOT notifying UI',
                );
              }

              debugPrint(
                '[ScheduleService] Mega playlist updated after active playlists change (${_megaPlaylistTracks.length} tracks)',
              );
            } else if (!hasAudioPlaylist || !hasMegaTracks) {
              debugPrint(
                '[ScheduleService] Active playlists detected without initialized player – creating mega playlist from scratch',
              );

              // ВАЖНО: Всегда полностью очищаем мегаплейлист и треки в аудиосервисе
              // перед созданием нового, чтобы гарантировать чистый старт с первого трека
              _megaPlaylistTracks.clear();
              // Полностью очищаем треки в аудиосервисе, чтобы начать с нуля
              _audioService.clearAllTracks();

              debugPrint(
                '[ScheduleService] Cleared all tracks, creating fresh mega playlist from scratch',
              );

              await _createMegaPlaylist();

              if (_megaPlaylistTracks.isNotEmpty) {
                // Создаем виртуальный Mega Playlist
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

                // ВАЖНО: Проверяем, активен ли плеер (играет или есть текущий трек)
                // Если активен, используем безопасное обновление вместо setPlaylist
                final isPlayerActive =
                    _audioService.playing || _audioService.currentTrack != null;

                if (isPlayerActive) {
                  debugPrint(
                    '[ScheduleService] Player is active, using safe update instead of setPlaylist to avoid interruption',
                  );
                  if (_audioService.currentTrack != null) {
                    debugPrint(
                      '[ScheduleService] Current track: ${_audioService.currentTrack!.title}',
                    );
                  }

                  // Обновляем треки в аудиосервисе
                  _audioService.setShuffledTracks(_megaPlaylistTracks);
                  // Обновляем список активных плейлистов без остановки
                  _audioService.updateActivePlaylists(active);

                  debugPrint(
                    '[ScheduleService] Playlist updated immediately via setShuffledTracks',
                  );

                  // Обновляем текущий активный плейлист для UI
                  _currentActivePlaylist = active.first;

                  // Выходим, не устанавливая новый плейлист через setPlaylist
                  return;
                }

                // Если трек не играет, устанавливаем новый плейлист сразу
                // Обновляем текущий активный плейлист
                _currentActivePlaylist = active.first;

                // Обновляем список активных плейлистов в аудиосервисе
                _audioService.updateActivePlaylists(active);

                await _audioService.setPlaylist(
                  megaPlaylist,
                  isInitialization: true,
                  useExistingShuffle: true,
                );

                debugPrint(
                  '[ScheduleService] Mega playlist initialized after server check',
                );

                // ВАЖНО: Помечаем плейлист как готовый к воспроизведению
                // Это нужно для активации кнопки play/pause
                // Для мега-плейлиста используем ID = -1
                _playlistReadyToPlay[-1] = true;
                for (final activePlaylist in active) {
                  _playlistReadyToPlay[activePlaylist.id] = true;
                }

                // ВАЖНО: Уведомляем UI ТОЛЬКО если есть треки (минимум 2)
                // чтобы не показывать схлопнутый плеер без данных
                if (_megaPlaylistTracks.length >= 2) {
                  // Уведомляем UI СРАЗУ после установки плейлиста, ДО начала воспроизведения
                  // чтобы UI обновился синхронно
                  notifyListeners();

                  // Даем время для обновления UI и инициализации трека перед началом воспроизведения
                  await Future.delayed(const Duration(milliseconds: 500));
                } else {
                }

                // ВАЖНО: Автоматически запускаем воспроизведение, если плейлист стал активным
                // и ранее активных плейлистов не было
                // НО ТОЛЬКО если пользователь не поставил на паузу явно
                // ВАЖНО: Проверяем паузу ПЕРЕД задержкой, чтобы не запускать после паузы
                if (_megaPlaylistTracks.length >= 2) {
                  if (_audioService.isPausedByUser) {
                    debugPrint(
                      '[ScheduleService] Skipping auto-play - user has paused playback',
                    );
                  } else {
                    debugPrint(
                      '[ScheduleService] Auto-starting playback after active playlist detected from server',
                    );
                    // Даем дополнительное время для инициализации трека в плеере
                    await Future.delayed(const Duration(milliseconds: 500));
                    // ВАЖНО: Повторно проверяем паузу после задержки
                    if (!_audioService.isPausedByUser) {
                      try {
                        await _audioService.play();
                        debugPrint(
                          '[ScheduleService] Playback started successfully after server playlist detection',
                        );
                        // Уведомляем UI после успешного запуска воспроизведения
                        notifyListeners();
                      } catch (e) {
                        debugPrint(
                          '[ScheduleService] Error auto-starting playback: $e',
                        );
                        // Уведомляем UI даже при ошибке
                        notifyListeners();
                      }
                    } else {
                      debugPrint(
                        '[ScheduleService] User paused during delay, skipping auto-play',
                      );
                    }
                  }
                }
              }
            }
          }
        } else {
          // Нет активных плейлистов - останавливаем воспроизведение с fade-out
          // ВАЖНО: НЕ останавливаем, если играет реклама - нужно доиграть её до конца
          if (_currentActivePlaylist != null ||
              _megaPlaylistTracks.isNotEmpty) {
            // Проверяем, не играет ли реклама
            final isPlayingCommercial = _audioService.isPlayingCommercial;

            if (isPlayingCommercial) {
              debugPrint(
                '[ScheduleService] Commercial is playing, will stop after commercial completes',
              );
              // Не останавливаем сейчас - реклама доиграет до конца
              // Остановка произойдет после завершения рекламы
              return;
            }

            debugPrint(
              '[ScheduleService] No active playlists now, stopping playback with fade-out',
            );

            // Останавливаем воспроизведение с fade-out, если плеер играет
            if (_audioService.playing) {
              debugPrint(
                '[ScheduleService] Player is playing, stopping with fade-out',
              );
              try {
                // Делаем fade-out перед остановкой
                await _audioService.fadeOut(const Duration(milliseconds: 2000));
                await _audioService.stop();
              } catch (e) {
                debugPrint(
                  '[ScheduleService] Error during fade-out stop: $e, stopping immediately',
                );
                // В случае ошибки останавливаем сразу
                await _audioService.stop();
              }
            } else {
              // Если не играет, просто останавливаем
              await _audioService.stop();
            }

            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);

            // ВАЖНО: Полностью очищаем мегаплейлист в аудиосервисе
            // чтобы при появлении активных плейлистов всё начиналось с нуля
            debugPrint(
              '[ScheduleService] Clearing all tracks from audio service (no active playlists)',
            );
            _audioService.clearAllTracks();

            notifyListeners();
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
  Future<void> _handleCurrentPlaylistChanges(
    int? oldCurrentPlaylistId,
    List<Playlist>? oldPlaylists,
  ) async {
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
    // Проверяем, стал ли плейлист неактивным или активным
    final isActiveNow = updatedCurrentPlaylist.isActiveAt(now);
    
    // Проверяем, был ли плейлист активным раньше (по старым данным)
    bool wasActiveBefore = false;
    if (oldPlaylists != null) {
      final oldPlaylist = oldPlaylists.firstWhere(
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
      if (oldPlaylist.id != -1) {
        wasActiveBefore = oldPlaylist.isActiveAt(now);
      }
    }
    
    if (!isActiveNow) {
      // Плейлист стал неактивным
      debugPrint(
        '[ScheduleService] Current playlist schedule changed, switching to active',
      );

      // Переключаемся на активный по расписанию
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        // ВАЖНО: Проверяем, играет ли трек или реклама
        // Если играет - используем безопасное обновление мега-плейлиста,
        // чтобы текущий трек доиграл до конца
        final isPlayingCommercial = _audioService.isPlayingCommercial;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;

        if (isPlaying && !isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Track is playing, updating mega playlist safely to let current track finish',
          );
          // Обновляем текущий активный плейлист для UI
          _currentActivePlaylist = activePlaylist;
          // Обновляем список активных плейлистов
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          // Обновляем мега-плейлист безопасно (текущий трек доиграет)
          await _updateMegaPlaylist();

          // ВАЖНО: Принудительно применяем обновление списка треков сразу,
          // чтобы следующий трек был из активного плейлиста, а не из старого
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update to ensure next track is from active playlist',
            );
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        } else if (isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Commercial is playing, will update mega playlist after commercial completes',
          );
          // Обновляем текущий активный плейлист для UI
          _currentActivePlaylist = activePlaylist;
          // Обновляем список активных плейлистов
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          // Обновляем мега-плейлист безопасно (реклама доиграет, затем трек)
          await _updateMegaPlaylist();

          // ВАЖНО: Принудительно применяем обновление списка треков сразу,
          // чтобы следующий трек был из активного плейлиста, а не из старого
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update after commercial (next track from active playlist)',
            );
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        } else {
          // Плеер не играет - можно переключиться сразу
          debugPrint(
            '[ScheduleService] Player is not playing, switching to active playlist immediately',
          );
          await _switchToPlaylist(activePlaylist);
        }
      } else {
        // ВАЖНО: Если нет активных плейлистов, останавливаем воспроизведение
        debugPrint(
          '[ScheduleService] No active playlists found, stopping playback after current track',
        );

        // Проверяем, играет ли реклама
        final isPlayingCommercial = _audioService.isPlayingCommercial;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;

        if (isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Commercial is playing, will stop after commercial completes',
          );
          // Не останавливаем сейчас - реклама доиграет до конца
          // Остановка произойдет после завершения рекламы
          _currentActivePlaylist = null;
          _megaPlaylistTracks.clear();
          _audioService.updateActivePlaylists([]);
          // Очищаем мега-плейлист, чтобы следующий трек не начал играть
          _audioService.clearAllTracks();
          return;
        }

        // Если не играет реклама, останавливаем воспроизведение с fade-out
        if (isPlaying) {
          debugPrint(
            '[ScheduleService] Player is playing, stopping with fade-out after current track',
          );
          try {
            // Делаем fade-out перед остановкой
            await _audioService.fadeOut(const Duration(milliseconds: 2000));
            await _audioService.stop();
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error during fade-out stop: $e, stopping immediately',
            );
            // В случае ошибки останавливаем сразу
            await _audioService.stop();
          }
        } else {
          // Если не играет, просто останавливаем
          await _audioService.stop();
        }

        _currentActivePlaylist = null;
        _megaPlaylistTracks.clear();
        _audioService.updateActivePlaylists([]);
        // ВАЖНО: Полностью очищаем мегаплейлист в аудиосервисе
        _audioService.clearAllTracks();
        notifyListeners();
      }
      return;
    } else if (isActiveNow && !wasActiveBefore) {
      // СЛУЧАЙ 2.5: Плейлист стал активным (время изменилось и теперь он активен)
      debugPrint(
        '[ScheduleService] Current playlist became active after schedule change',
      );
      
      final isPlaying =
          _audioService.playing || _audioService.currentTrack != null;
      
      if (!isPlaying) {
        // Плеер остановлен - запускаем плейлист
        debugPrint(
          '[ScheduleService] Player is stopped, starting playlist that became active',
        );
        await _switchToPlaylist(updatedCurrentPlaylist);
      } else {
        // Плеер играет - обновляем мега-плейлист безопасно
        debugPrint(
          '[ScheduleService] Player is playing, updating mega playlist safely',
        );
        _currentActivePlaylist = updatedCurrentPlaylist;
        final activePlaylists = getAllActivePlaylists(now);
        _audioService.updateActivePlaylists(activePlaylists);
        
        // ВАЖНО: Находим новые активные плейлисты (которых не было раньше)
        // и сразу начинаем скачивать для них треки
        final previousActiveIds = _megaPlaylistTracks
            .map((t) => _trackIdToPlaylistName[t.id])
            .where((name) => name != null)
            .map(
              (name) => _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .firstOrNull,
            )
            .where((id) => id != null)
            .cast<int>()
            .toSet();
        
        final currentActiveIds = activePlaylists.map((p) => p.id).toSet();
        final newActivePlaylistIds = currentActiveIds.difference(previousActiveIds);
        
        if (newActivePlaylistIds.isNotEmpty) {
          debugPrint(
            '[ScheduleService] New active playlists detected: $newActivePlaylistIds, starting download for them',
          );
          
          // Для каждого нового активного плейлиста начинаем скачивание
          for (final playlistId in newActivePlaylistIds) {
            final newPlaylist = activePlaylists.firstWhere(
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
            
            if (newPlaylist.id != -1) {
              debugPrint(
                '[ScheduleService] Starting download for newly activated playlist: ${newPlaylist.name}',
              );
              // Начинаем скачивание в фоне, не блокируя основной поток
              _preloadPlaylistFirstTracksForAll(newPlaylist).catchError((e) {
                debugPrint(
                  '[ScheduleService] Error starting download for ${newPlaylist.name}: $e',
                );
              });
            }
          }
        }
        
        await _updateMegaPlaylist();
        if (_megaPlaylistTracks.isNotEmpty) {
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        }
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
      final nameChanged = oldPlaylist.name != newPlaylist.name;
      final timeChanged =
          oldPlaylist.startTime != newPlaylist.startTime ||
          oldPlaylist.endTime != newPlaylist.endTime;
      final dateChanged =
          oldPlaylist.startDate != newPlaylist.startDate ||
          oldPlaylist.endDate != newPlaylist.endDate;

      // Детальное сравнение дней для отладки
      final daysEqual = _listsEqual(oldPlaylist.days, newPlaylist.days);
      final daysChanged = !daysEqual;
      // debugPrint(
      //   '[ScheduleService] Comparing days for "${newPlaylist.name}": old=${oldPlaylist.days}, new=${newPlaylist.days}, equal=$daysEqual',
      // );

      if (nameChanged || timeChanged || dateChanged || daysChanged) {
        debugPrint(
          '[ScheduleService] Playlist "${newPlaylist.name}" parameters changed',
        );
        if (nameChanged) {
          debugPrint(
            '[ScheduleService]   - Name: "${oldPlaylist.name}" -> "${newPlaylist.name}"',
          );
        }
        if (timeChanged) {
          debugPrint(
            '[ScheduleService]   - Time: ${oldPlaylist.startTime}-${oldPlaylist.endTime} -> ${newPlaylist.startTime}-${newPlaylist.endTime}',
          );
        }
        if (dateChanged) {
          debugPrint(
            '[ScheduleService]   - Date: ${oldPlaylist.startDate}-${oldPlaylist.endDate} -> ${newPlaylist.startDate}-${newPlaylist.endDate}',
          );
        }
        if (daysChanged) {
          debugPrint(
            '[ScheduleService]   - Days: ${oldPlaylist.days} -> ${newPlaylist.days}',
          );
        }
        return true;
      }

      // Сравниваем количество треков
      if (oldPlaylist.tracks.length != newPlaylist.tracks.length) {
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
  /// Для дней недели порядок не важен, поэтому сравниваем как множества
  bool _listsEqual<T>(List<T> list1, List<T> list2) {
    if (list1.length != list2.length) return false;

    // Для списков дней (int) порядок не важен - сравниваем как множества
    if (list1.isNotEmpty && list1.first is int) {
      final set1 = list1.map((e) => e as int).toSet();
      final set2 = list2.map((e) => e as int).toSet();
      if (set1.length != set2.length) return false;
      return set1.every((item) => set2.contains(item));
    }

    // Для других типов сравниваем по порядку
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

    // Собираем ID всех старых плейлистов
    final oldPlaylistIds = oldPlaylists.map((p) => p.id).toSet();

    // Находим новые плейлисты (которых не было в старом списке)
    final newlyAddedPlaylists = newPlaylists
        .where((p) => !oldPlaylistIds.contains(p.id))
        .toList();

    if (newlyAddedPlaylists.isNotEmpty) {

      // ВАЖНО: Для новых плейлистов в расписании заранее скачиваем по 2 трека,
      // чтобы при активации они были готовы к воспроизведению
      for (final playlist in newlyAddedPlaylists) {
        debugPrint(
          '[ScheduleService] Pre-downloading 2 tracks for new playlist: ${playlist.name}',
        );
        // Скачиваем 2 трека в фоне для нового плейлиста
        _preloadPlaylistFirstTracksForAll(playlist).catchError((e) {
          debugPrint(
            '[ScheduleService] Error pre-downloading tracks for new playlist ${playlist.name}: $e',
          );
        });
      }
    }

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
    }
  }

  // Запуск таймера синхронизации NTP времени
  void _startSyncTimer() {
    _syncTimer?.cancel();

    // ВАЖНО: Периодическая синхронизация NTP каждые 30 минут
    // чтобы время оставалось точным независимо от часового пояса устройства
    _syncTimer = Timer.periodic(const Duration(minutes: 30), (_) async {
      debugPrint('[ScheduleService] Periodic NTP sync started...');
      try {
        await syncNtpTime();
        debugPrint(
          '[ScheduleService] Periodic NTP sync completed successfully',
        );
      } catch (e) {
        debugPrint('[ScheduleService] Periodic NTP sync failed: $e');
        // Продолжаем работу с текущим _serverTimeDelta или TimezoneService
      }
    });

    debugPrint('[ScheduleService] NTP sync timer started (every 30 minutes)');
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

          if (downloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение с fade-in
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Ждем установки трека перед уведомлением UI
            int trackWaitAttempts = 0;
            const maxTrackWaitAttempts = 30; // 3 секунды максимум
            while (_audioService.currentTrack == null &&
                trackWaitAttempts < maxTrackWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              trackWaitAttempts++;
            }

            // ВАЖНО: Уведомляем UI об изменении плейлиста и трека
            notifyListeners();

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

      // ВАЖНО: Проверяем наличие скачанных треков перед переключением
      await _updatePlaylistDownloadProgress(playlist.id);
      final initialDownloadedCount = getPlaylistDownloadedCount(playlist.id);


      // Если нет скачанных треков (меньше 2), скачиваем 2 трека перед переключением
      if (initialDownloadedCount < 2) {
        try {
          // Скачиваем 2 трека для нового плейлиста
          await _preloadPlaylistFirstTracksForAll(playlist);
          await _updatePlaylistDownloadProgress(playlist.id);
          final newDownloadedCount = getPlaylistDownloadedCount(playlist.id);
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error downloading tracks for ${playlist.name}: $e',
          );
          // Продолжаем переключение даже если скачивание не удалось
        }
      }

      // Проверяем готовность плейлиста
      await _checkPlaylistReadiness(playlist);

      final isReady = isPlaylistReadyToPlay(playlist.id);
      final finalDownloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Playlist readiness: $isReady, downloaded: $finalDownloadedCount',
      );

      if (isReady && finalDownloadedCount >= 2) {
        // Плейлист готов - устанавливаем и начинаем воспроизведение
        debugPrint(
          '[ScheduleService] Playlist ready, setting in audio service',
        );
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);

        // ВАЖНО: Ждем установки трека перед уведомлением UI
        // Это гарантирует, что currentTrack будет доступен в UI
        int trackWaitAttempts = 0;
        const maxTrackWaitAttempts = 30; // 3 секунды максимум
        while (_audioService.currentTrack == null &&
            trackWaitAttempts < maxTrackWaitAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
          trackWaitAttempts++;
        }

        // Логируем информацию о новом плейлисте
        debugPrint('[ScheduleService] ✅ PLAYLIST SET SUCCESSFULLY');
        debugPrint('[ScheduleService] 🎵 NEW PLAYLIST: ${playlist.name}');
        debugPrint(
          '[ScheduleService] 🎲 RANDOM LIMIT: Will be generated by AudioService',
        );
        if (_audioService.currentTrack != null) {
          debugPrint(
            '[ScheduleService] ✅ Current track initialized: ${_audioService.currentTrack!.title}',
          );
        } else {
          debugPrint(
            '[ScheduleService] ⚠️ Current track not initialized after setPlaylist',
          );
        }

        // ВАЖНО: Уведомляем UI об изменении плейлиста и трека
        notifyListeners();

        // Уведомляем AppProvider о переключении плейлиста по расписанию
        if (onPlaylistSwitchedBySchedule != null) {
          try {
            debugPrint(
              '[ScheduleService] Calling onPlaylistSwitchedBySchedule callback',
            );
            onPlaylistSwitchedBySchedule?.call();
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error calling onPlaylistSwitchedBySchedule: $e',
            );
          }
        }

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

          // Обновляем счетчик скачанных треков перед проверкой
          await _updatePlaylistDownloadProgress(playlist.id);
          final cachedDownloadedCount = getPlaylistDownloadedCount(playlist.id);

          if (cachedDownloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Проверяем, должен ли плеер автоматически воспроизводиться
            // ВАЖНО: НЕ вызываем play() здесь, чтобы избежать двойной инициализации
            debugPrint(
              '[ScheduleService] Offline playlist set successfully, ready for playback',
            );
          } else {
            // Нет скачанных треков - показываем ошибку
            _notificationController.add('no_cached_tracks');
          }
        } else {
          // Есть интернет - начинаем прогрессивное скачивание
          debugPrint('[ScheduleService] Starting progressive download');
          await startProgressiveDownload(playlist);

          // Обновляем счетчик скачанных треков после скачивания
          await _updatePlaylistDownloadProgress(playlist.id);
          final onlineDownloadedCount = getPlaylistDownloadedCount(playlist.id);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение
          if (onlineDownloadedCount > 0) {
            debugPrint(
              '[ScheduleService] Starting playback with available tracks',
            );
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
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

    // debugPrint(
    //   '[ScheduleService] Checking playlist progress - offline: $isOffline',
    // );

    // В онлайн режиме пересчитываем счетчик на основе реально скачанных треков
    if (!isOffline) {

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


      // Уведомляем об обновлении прогресса
      if (!_downloadProgressController.isClosed) {
        _downloadProgressController.add(Map.from(_playlistDownloadedCount));
      }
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
        // Используем данные из кешированного трека
        if (await cachedTrack.hasAudio()) {
          localPath = cachedTrack.audioPath;
          downloadedCount++;
          debugPrint('[ScheduleService] Cached audio path: $localPath');
        }
        if (await cachedTrack.hasCover()) {
          localCoverPath = cachedTrack.coverPath;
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
            final dir = await getAppCacheDirectory();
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
            final dir = await getAppCacheDirectory();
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
    if (!_downloadProgressController.isClosed) {
      _downloadProgressController.add(Map.from(_playlistDownloadedCount));
    }

    // Проверяем готовность к воспроизведению (минимум _minTracksBeforePlay треков)
    final isReady = downloadedCount >= _minTracksBeforePlay;
    final wasReady = _playlistReadyToPlay[playlistId] ?? false;
    _playlistReadyToPlay[playlistId] = isReady;

    // Если плейлист стал готовым, уведомляем об этом
    if (isReady && !wasReady) {
      _notificationController.add('playlist_ready');
    }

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

      // Проверяем, готов ли плейлист к воспроизведению (минимум _minTracksBeforePlay треков)
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= _minTracksBeforePlay) {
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
          }
          await _audioService.setPlaylist(playlist, useExistingShuffle: true);
        }

        // Инициализируем рекламу после готовности плеера
        initializeCommercialsIfReady();

        // Вызываем callback для AppProvider о готовности с 2 треками
        // ВАЖНО: вызываем всегда, не только для активного плейлиста
        onPlaylistReadyWithTwoTracks?.call();
      } else {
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
          await _applySongRandomSetting(
            setting,
            source: 'sync',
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
    return _playlists.where((p) => p.isActiveAt(now)).toList();
  }

  // Вспомогательные методы для проверки
  int _timeToMinutesForCheck(String time) {
    try {
      final parts = time.split(':');
      return int.parse(parts[0]) * 60 + int.parse(parts[1]);
    } catch (e) {
      debugPrint('[ScheduleService] Error parsing time "$time": $e');
      return 0;
    }
  }

  DateTime _parseDateForCheck(String date) {
    try {
      // Формат: dd.MM.yyyy
      final parts = date.split('.');
      return DateTime(
        int.parse(parts[2]),
        int.parse(parts[1]),
        int.parse(parts[0]),
      );
    } catch (e) {
      debugPrint('[ScheduleService] Error parsing date "$date": $e');
      return DateTime.now();
    }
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
    _playerStateSubscription?.cancel();
    _connectivitySubscription?.cancel();
    _connectivityDebounceTimer?.cancel();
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

      // Начинаем воспроизведение ТОЛЬКО если пользователь не поставил на паузу
      if (!_audioService.isPausedByUser) {
        await _audioService.play();
      } else {
        debugPrint(
          '[ScheduleService] Skipping auto-play after playlist switch - user has paused playback',
        );
      }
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

    // Очищаем все данные
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();
    _megaPlaylistTracks.clear(); // Очищаем мега-плейлист
    _pendingNewPlaylist = null; // Очищаем отложенный новый плейлист
    _pendingNewActivePlaylists = null; // Очищаем отложенные активные плейлисты
    _trackIdToPlaylistName.clear(); // Очищаем маппинг треков

    // Останавливаем все таймеры
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel();

    // Отменяем подписку на connectivity и дебаунс таймер
    _connectivitySubscription?.cancel();
    _connectivityDebounceTimer?.cancel();

    // ВАЖНО: Останавливаем аудиосервис АСИНХРОННО и ждем завершения
    debugPrint('[ScheduleService] Stopping audio service...');
    await audioService.stop();
    // Принудительно освобождаем SoLoud engine + все file handles.
    // На Windows открытый аудиофайл заблокирован OS пока движок жив —
    // без releaseEngineHandles() Directory.delete(recursive:true) падает тихо.
    audioService.releaseEngineHandles();
    // Очищаем все треки из аудиосервиса при logout
    audioService.clearAllTracks();
    debugPrint(
      '[ScheduleService] Audio service stopped and cleared successfully',
    );

    // Останавливаем CommercialService
    if (_commercialService != null) {
      debugPrint('[ScheduleService] Stopping CommercialService...');
      await _commercialService!.clearCache();
      _commercialsInitialized = false;
    }

    // Очищаем кеш треков при logout
    try {
      debugPrint('[ScheduleService] Cancelling in-flight downloads...');
      // Отменяем все активные Dio загрузки — освобождаем file handles.
      // Без этого на Windows Directory.delete(recursive:true) молча падает
      // потому что OS блокирует файл (.tmp) открытым процессом Dio.
      _cacheService.cancelAllDownloads();
      debugPrint('[ScheduleService] Clearing cache during logout...');
      await _cacheService.clearCache();
      debugPrint('[ScheduleService] Cache cleared successfully');
    } catch (e) {
      debugPrint('[ScheduleService] Error clearing cache: $e');
    }

    // НЕ закрываем контроллеры здесь - они могут понадобиться после logout
    // Закрываем только при dispose()
    // _downloadProgressController.close();
    // _notificationController.close();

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
      final localTime = DateTime.now();
      final localUtc = localTime.toUtc();

      // Получаем «сырое» время от NTP и принудительно переводим его в UTC,
      // чтобы исключить влияние локального часового пояса устройства.
      final ntpRaw = await NTP.now();
      final ntpUtcTime = ntpRaw.toUtc();

      // Сохраняем дельту между локальным UTC и NTP UTC
      _serverTimeDelta = ntpUtcTime.difference(localUtc);

      // Для логов отображаем текущее серверное время (Алматы, UTC+5).
      final serverLocalTime = ntpUtcTime.add(
        Duration(hours: TimezoneService.serverUtcOffset),
      );

      TimezoneService.logTimezoneInfo();
    } catch (e) {
      debugPrint('[NTP] Error syncing time: $e');
      _serverTimeDelta = null;
    }
  }

  /// Пересинхронизирует NTP и, если время изменилось значительно (>30 сек),
  /// пересчитывает расписание и размораживает плеер.
  ///
  /// Вызывается при восстановлении интернета — Windows NTP может исправить
  /// системное время через несколько секунд после появления соединения,
  /// что делает _serverTimeDelta устаревшим и вызывает заморозку плеера.
  Future<void> _resyncNtpAndCheckSchedule() async {
    if (_isDisposed) return;
    final oldDelta = _serverTimeDelta;
    await syncNtpTime();
    final newDelta = _serverTimeDelta;
    if (newDelta == null) return;

    final oldMs = oldDelta?.inMilliseconds ?? 0;
    final newMs = newDelta.inMilliseconds;
    final driftMs = (newMs - oldMs).abs();

    if (driftMs > 30000) {
      debugPrint(
        '[ScheduleService] System clock corrected by ${driftMs ~/ 1000}s — '
        'refreshing schedule (old Δ=${oldMs ~/ 1000}s, new Δ=${newMs ~/ 1000}s)',
      );
      // Пересчитываем активный плейлист с правильным временем
      final now = getNowSynced();
      _currentActivePlaylist = getAllActivePlaylists(now).firstOrNull;
      // Пересобираем мега-плейлист → вызывает notifyListeners() →
      // AppProvider._onScheduleServiceChanged() разморозит плеер если
      // появились активные плейлисты.
      await _updateMegaPlaylist();
    } else {
      debugPrint('[ScheduleService] NTP re-sync: drift=${driftMs}ms — no schedule change needed');
    }
  }

  DateTime getNowSynced() {
    final localTime = DateTime.now();
    final localUtc = localTime.toUtc();

    // Если NTP синхронизация не удалась, используем TimezoneService
    if (_serverTimeDelta == null) {
      final serverTime = TimezoneService.getServerTime();
      debugPrint(
        '[ScheduleService] Using TimezoneService: local=$localTime, server=$serverTime',
      );
      return serverTime;
    }

    // Используем NTP синхронизированное время
    final syncedUtc = localUtc.add(_serverTimeDelta!);
    final serverTimeUtc = syncedUtc.add(
      Duration(hours: TimezoneService.serverUtcOffset),
    );
    // ВАЖНО: возвращаем как "наивный" local DateTime (без UTC-флага),
    // чтобы сравнение с _parseDate() (тоже local) работало корректно.
    // UTC-флаг вызывает баг: сервер 19:51 "UTC" > конец дня 23:59 local = 16:59 UTC.
    final serverTime = DateTime(
      serverTimeUtc.year, serverTimeUtc.month, serverTimeUtc.day,
      serverTimeUtc.hour, serverTimeUtc.minute, serverTimeUtc.second,
      serverTimeUtc.millisecond,
    );
    return serverTime;
  }

  // Запуск предварительной загрузки в фоне (не блокирует UI)
  void _preloadAllPlaylistsInBackground() {
    // Запускаем в фоне, не ждем завершения
    preloadAllPlaylists().catchError((error) {
      debugPrint('[ScheduleService] Background preload error: $error');
    });
  }

  // Предварительная загрузка первых 2 треков ВСЕХ плейлистов (не только активных)
  Future<void> preloadAllPlaylists() async {
    if (_isDisposed) {
      debugPrint('[ScheduleService] Cannot preload - service is disposed');
      return;
    }

    debugPrint(
      '[ScheduleService] Starting preload of ALL playlists (2 tracks each)...',
    );

    // Проверяем интернет
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[ScheduleService] No internet connection, cannot preload');
      return;
    }

    _isPreloading = true;
    try {
    // Приоритет: сначала активные плейлисты (2 трека), затем неактивные.
    // Это гарантирует что мега-плейлист заполнится как можно раньше.
    final now = getNowSynced();
    final sortedPlaylists = [
      ..._playlists.where((p) => p.isActiveAt(now)),
      ..._playlists.where((p) => !p.isActiveAt(now)),
    ];
    // ВАЖНО: НЕ устанавливаем _isDownloading, чтобы не блокировать последовательное скачивание
    for (final playlist in sortedPlaylists) {
      if (_isDisposed || _isDownloadPaused) {
        debugPrint('[ScheduleService] Preload loop aborted (disposed=$_isDisposed, paused=$_isDownloadPaused)');
        break;
      }
      // ВАЖНО: Проверяем интернет перед каждой итерацией цикла
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] Internet connection lost during preload, stopping preload',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        break; // Прерываем цикл, но продолжаем воспроизведение из кеша
      }

      if (playlist.tracks.isEmpty) {
        debugPrint('[ScheduleService] Skipping ${playlist.name} - no tracks');
        continue;
      }

      try {
        await _preloadPlaylistFirstTracksForAll(playlist);
        // Обновляем прогресс скачивания для плейлиста
        await _updatePlaylistDownloadProgress(playlist.id);
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${playlist.name}: $e');
      }
    }

    debugPrint('[ScheduleService] Preload completed for all playlists');

    // ВАЖНО: Гарантируем, что флаги скачивания сброшены после предзагрузки
    // чтобы последовательное скачивание могло начаться
    _isDownloading = false;
    _currentDownloadingPlaylist = null;
    debugPrint(
      '[ScheduleService] Reset download flags after preload completion',
    );

    } finally {
      // Сначала сбрасываем флаг, затем обновляем мега-плейлист — чтобы
      // _notifyCompletors в AppProvider увидел isPreloading=false и мог
      // завершить event-driven ожидание (Completer) если треки готовы.
      _isPreloading = false;
    }

    // Обновляем мега-плейлист после предзагрузки (вызывает notifyListeners)
    try {
      await _updateMegaPlaylist();
      debugPrint(
        '[ScheduleService] Mega playlist updated after preload: ${_megaPlaylistTracks.length} tracks',
      );
    } catch (e) {
      debugPrint(
        '[ScheduleService] Error updating mega playlist after preload: $e',
      );
    }

    // Гарантируем уведомление даже если _updateMegaPlaylist не вызвал notifyListeners
    // (например когда мега-плейлист не изменился). Это нужно чтобы AppProvider
    // _notifyCompletors() получил шанс проверить "preload done + no tracks → offline".
    notifyListeners();
  }

  // Предварительная загрузка первых 2 треков конкретного плейлиста (для ВСЕХ плейлистов)
  Future<void> _preloadPlaylistFirstTracksForAll(Playlist playlist) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint('[ScheduleService] _preloadPlaylistFirstTracksForAll aborted (disposed=$_isDisposed)');
      return;
    }
    if (playlist.tracks.isEmpty) {
      debugPrint('[ScheduleService] Playlist ${playlist.name} has no tracks');
      return;
    }

    debugPrint(
      '[ScheduleService] Preloading first 2 tracks for ${playlist.name} (all playlists mode)',
    );

    // Перемешиваем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // ВАЖНО: Скачиваем ровно 2 НОВЫХ трека (не пропускаем уже скачанные)
    // Сначала проверяем, сколько уже скачано
    await _updatePlaylistDownloadProgress(playlist.id);
    final alreadyDownloaded = _playlistDownloadedCount[playlist.id] ?? 0;
    final needToDownload = (2 - alreadyDownloaded).clamp(0, 2);


    if (needToDownload <= 0) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} already has 2+ tracks, skipping preload',
      );
      return;
    }

    // Скачиваем только недостающие треки (пропускаем уже скачанные)
    int downloadedCount = 0;
    int trackIndex = 0;

    while (downloadedCount < needToDownload &&
        trackIndex < shuffledTracks.length) {
      if (_isDisposed || _isDownloadPaused) {
        debugPrint('[ScheduleService] Track download loop interrupted (disposed=$_isDisposed)');
        return;
      }
      // ВАЖНО: Проверяем интернет перед каждой итерацией скачивания
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] Internet connection lost during preload, stopping preload for ${playlist.name}',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        break; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      final track = shuffledTracks[trackIndex];
      trackIndex++;

      // Проверяем, не скачан ли уже трек
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        continue;
      }

      try {
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null) {
          downloadedCount++;

          // Обновляем локальный путь в треке
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Обновляем трек в списке по индексу
          final actualIndex = shuffledTracks.indexOf(track);
          if (actualIndex != -1) {
            shuffledTracks[actualIndex] = updatedTrack;
          }
        } else {
          debugPrint('[ScheduleService] Failed to preload: ${track.title}');
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${track.title}: $e');
      }
    }

    // Обновляем прогресс загрузки
    await _updatePlaylistDownloadProgress(playlist.id);

    // ВАЖНО: Если плейлист активен, обновляем мега-плейлист
    // чтобы новые треки были доступны для воспроизведения
    final now = getNowSynced();
    if (playlist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Preload completed for active playlist ${playlist.name}, updating mega playlist',
      );
      _updateMegaPlaylist().then((_) {
        if (_megaPlaylistTracks.isNotEmpty) {
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        }
      }).catchError((e) {
        debugPrint(
          '[ScheduleService] Error updating mega playlist after preload: $e',
        );
      });
    }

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

    debugPrint('[ScheduleService] Starting progressive download for active playlist ${playlist.name}');

    // Сбрасываем флаг готовности плейлиста при начале новой загрузки
    _playlistReadyToPlay[playlist.id] = false;

    // Проверяем интернет перед началом загрузки
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint(
        '[ScheduleService] No internet connection, cannot start download',
      );
      _notificationController.add('internet_lost');
      return;
    }

    // ВАЖНО: Проверяем кеш перед началом скачивания
    await _updatePlaylistDownloadProgress(playlist.id);
    final cachedCount = _playlistDownloadedCount[playlist.id] ?? 0;

    if (cachedCount >= 2) {

      // Помечаем плейлист как готовый к воспроизведению
      _playlistReadyToPlay[playlist.id] = true;

      // ВАЖНО: Если плейлист активен, обновляем мега-плейлист
      final now = getNowSynced();
      if (playlist.isActiveAt(now)) {
        debugPrint(
          '[ScheduleService] Active playlist ${playlist.name} has cached tracks, updating mega playlist',
        );
        _updateMegaPlaylist().then((_) {
          if (_megaPlaylistTracks.isNotEmpty) {
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        }).catchError((e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist for cached playlist: $e',
          );
        });
      }

      // Вызываем callback для AppProvider о готовности
      onPlaylistReadyWithTwoTracks?.call();

      return;
    }


    // Рандомизируем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // Передаем перемешанные треки в AudioPlayerService
    _audioService.setShuffledTracks(shuffledTracks);

    _currentDownloadingPlaylist = playlist;
    _isDownloading = true;
    _isDownloadPaused = false;

    // Уведомляем AppProvider о начале загрузки
    onDownloadStarted?.call();

    notifyListeners();

    // Периодически обновляем UI (каждые 250 мс) чтобы прогресс-бар скачивания
    // отображал реальное число байт, даже пока trk ещё не скачан полностью
    _downloadProgressTimer?.cancel();
    _downloadProgressTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) {
        if (!_isDisposed) notifyListeners();
      },
    );

    // Если плейлист еще не готов, скачиваем первые 2 трека
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    if (downloadedCount < _minTracksBeforePlay) {
      // Скачиваем треки до порога _minTracksBeforePlay.
      // После первого скачивания обновляем порог по измеренной скорости.
      final needed = _minTracksBeforePlay - downloadedCount;
      debugPrint(
        '[ScheduleService] Нужно скачать $needed трек(ов) (уже: $downloadedCount, порог: $_minTracksBeforePlay)',
      );
      for (int i = 0; i < needed; i++) {
        await _downloadFirstUndownloadedTrack(playlist.id);
        // После первого скачивания замеряем скорость и обновляем порог
        if (i == 0) {
          _updateMinTracksBasedOnSpeed();
          // Если порог изменился (уменьшился при быстром интернете) и
          // треков уже достаточно — можно остановить цикл
          final nowDownloaded = _playlistDownloadedCount[playlist.id] ?? 0;
          if (nowDownloaded >= _minTracksBeforePlay) break;
        }
      }
      _downloadProgressTimer?.cancel();
      _downloadProgressTimer = null;
    } else {
      _downloadProgressTimer?.cancel();
      _downloadProgressTimer = null;
      debugPrint(
        '[ScheduleService] Playlist already has enough tracks to start ($_minTracksBeforePlay)',
      );

      // Устанавливаем флаг готовности, так как плейлист уже готов
      _playlistReadyToPlay[playlist.id] = true;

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

  // Скачивание первого нескачанного трека из плейлиста (для балансировки)
  Future<void> _downloadFirstUndownloadedTrack(int playlistId) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    // ВАЖНО: Проверяем интернет перед скачиванием
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, pausing download for playlist $playlistId',
      );
      _isDownloadPaused = true;
      _wasDownloadingWhenOffline = true;
      return;
    }

    // Инициализируем shuffledTracks, если они еще не инициализированы
    var shuffledTracks = _playlistShuffledTracks[playlistId];
    if (shuffledTracks == null || shuffledTracks.isEmpty) {
      // Находим плейлист и инициализируем его треки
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

      if (playlist.id == -1) {
        debugPrint(
          '[ScheduleService] Playlist $playlistId not found, cannot download',
        );
        return;
      }

      // Инициализируем перемешанные треки
      shuffledTracks = List<Track>.from(playlist.tracks);
      shuffledTracks.shuffle();
      _playlistShuffledTracks[playlistId] = shuffledTracks;
    }

    // Находим первый нескачанный трек
    for (int i = 0; i < shuffledTracks.length; i++) {
      final track = shuffledTracks[i];

      // Проверяем, не скачан ли уже трек
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        continue;
      }

      // ВАЖНО: Проверяем интернет перед скачиванием
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] No internet connection, stopping download attempt for ${track.title}',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        return; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      // Нашли нескачанный трек - скачиваем его

      try {
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null && await cachedTrack.hasAudio()) {
          debugPrint(
            '[ScheduleService] Track ${track.title} successfully downloaded for balance',
          );

          // Обновляем прогресс
          await _updatePlaylistDownloadProgress(playlistId);
          if (!_downloadProgressController.isClosed) {
            _downloadProgressController.add(Map.from(_playlistDownloadedCount));
          }

          // Обновляем локальный путь в треке
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Заменяем трек в списке
          shuffledTracks[i] = updatedTrack;

          // ВАЖНО: Если это трек из активного плейлиста, обновляем мега-плейлист
          // чтобы новые треки были доступны для воспроизведения
          final now = getNowSynced();
          final activePlaylists = getAllActivePlaylists(now);
          final isActivePlaylist = activePlaylists.any((p) => p.id == playlistId);
          
          if (isActivePlaylist) {
            debugPrint(
              '[ScheduleService] Track downloaded for active playlist $playlistId, updating mega playlist',
            );
            // Обновляем мега-плейлист в фоне, не блокируя скачивание
            _updateMegaPlaylist().then((_) {
              // Обновляем треки в аудиосервисе после обновления мега-плейлиста
              if (_megaPlaylistTracks.isNotEmpty) {
                _audioService.setShuffledTracks(_megaPlaylistTracks);
              }
            }).catchError((e) {
              debugPrint(
                '[ScheduleService] Error updating mega playlist after track download: $e',
              );
            });
          }

          notifyListeners();
          return; // Успешно скачали один трек
        } else {
          debugPrint(
            '[ScheduleService] Failed to download track ${track.title}',
          );
          // Продолжаем искать следующий нескачанный трек
        }
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error downloading track ${track.title}: $e',
        );
        // Продолжаем искать следующий нескачанный трек
      }
    }

    debugPrint(
      '[ScheduleService] No undownloaded tracks found in playlist $playlistId',
    );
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

  // Удаляет трек из мега-плейлиста (например, при добавлении в черный список)
  void removeTrackFromMegaPlaylist(int trackId) {
    final initialLength = _megaPlaylistTracks.length;
    _megaPlaylistTracks.removeWhere((track) => track.id == trackId);
    final removed = initialLength - _megaPlaylistTracks.length;
    
    if (removed > 0) {
      
      // Обновляем треки в аудиосервисе безопасно
      if (_megaPlaylistTracks.isNotEmpty) {
        _audioService.setShuffledTracks(_megaPlaylistTracks);
      }
      
      notifyListeners();
    } else {
      debugPrint(
        '[ScheduleService] Track $trackId not found in mega playlist, nothing to remove',
      );
    }
  }

  // Обработка начала воспроизведения трека
  Future<void> onTrackStarted(int trackId) async {
    // ВАЖНО: Игнорируем обработку начала трека во время восстановления после рекламы
    // чтобы не вызывать переключение трека или обновление плейлиста
    if (_audioService.isResumingAfterCommercial) {
      debugPrint(
        '[ScheduleService] Ignoring track started during commercial resume: $trackId',
      );
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot process track started - service is disposed',
      );
      return;
    }
    if (_authCode != null) {
      // Отправляем current_song только когда плеер действительно начал воспроизведение
      // и только если не отправляли этот id недавно (дедупликация)
      _sendCurrentSongWhenPlaying(trackId);
    }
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
      return;
    }

    // ВАЖНО: Логика скачивания - при воспроизведении каждого трека скачиваем 2 трека последовательно
    // Не нужно скачивать много треков вперед - достаточно по 2 трека на каждый воспроизводимый трек

    // ВАЖНО: ПОСЛЕДОВАТЕЛЬНАЯ ЛОГИКА - всегда скачиваем из плейлиста текущего трека
    // Это должно работать параллельно со скачиванием вперед
    // Обновляем прогресс для текущего плейлиста
    await _updatePlaylistDownloadProgress(playlist.id);

    // ВАЖНО: Проверяем, не идет ли уже скачивание для этого плейлиста
    // Если идет - не прерываем его, просто выходим
    final isCurrentlyDownloadingThisPlaylist =
        _isDownloading &&
        !_isDownloadPaused &&
        _currentDownloadingPlaylist?.id == playlist.id;

    if (isCurrentlyDownloadingThisPlaylist) {
      debugPrint(
        '[ScheduleService] Download already in progress for ${playlist.name}, skipping new download request',
      );
      return; // Не прерываем текущее скачивание
    }

    // Балансировочная загрузка между активными плейлистами
    // Раньше скачивали только из текущего, теперь выбираем наименее загруженный активный
    final activePlaylists = getAllActivePlaylists(now);

    // Обновляем прогресс для всех активных плейлистов
    for (final activePlaylist in activePlaylists) {
      await _updatePlaylistDownloadProgress(activePlaylist.id);
    }

    // Находим плейлист для скачивания:
    // 1) минимальное количество скачанных треков (не полностью скачан)
    // 2) при равенстве — минимальный процент прогресса
    // 3) при равенстве — больший остаток
    Playlist? playlistToDownloadFrom;
    int bestRemaining = -1;

    for (final activePlaylist in activePlaylists) {
      final count = _playlistDownloadedCount[activePlaylist.id] ?? 0;
      final total = activePlaylist.tracks.length;

      // Пропускаем полностью скачанные
      if (count >= total) continue;

      final percent = (count / total) * 100;
      final remaining = total - count;

      bool shouldSelect = false;
      if (playlistToDownloadFrom == null) {
        shouldSelect = true;
      } else {
        final currentCount =
            _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
        final currentTotal = playlistToDownloadFrom.tracks.length;
        final currentPercent = (currentCount / currentTotal) * 100;
        final currentRemaining = currentTotal - currentCount;

        // Выбираем с меньшим процентом, при равенстве — с большим остатком
        if (percent < currentPercent ||
            (percent == currentPercent && remaining > currentRemaining)) {
          shouldSelect = true;
        }
      }

      if (shouldSelect) {
        bestRemaining = remaining;
        playlistToDownloadFrom = activePlaylist;
      }

    }

    if (playlistToDownloadFrom != null) {
      final selectedCount =
          _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
      final selectedTotal = playlistToDownloadFrom.tracks.length;
      final selectedPercent = (selectedCount / selectedTotal) * 100;
      debugPrint(
        '[ScheduleService] Download target: ${playlistToDownloadFrom.name} ($selectedCount/$selectedTotal, ${selectedPercent.toStringAsFixed(1)}%, remaining: $bestRemaining)',
      );

      // ВАЖНО: Проверяем интернет перед началом скачивания
      if (!_isOnline) {
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        return; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      final targetDownloadedCount =
          _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
      final targetTotalCount = playlistToDownloadFrom.tracks.length;

      if (targetDownloadedCount < targetTotalCount) {
        _currentDownloadingPlaylist = playlistToDownloadFrom;
        _isDownloading = true;
        _isDownloadPaused = false;
        onDownloadStarted?.call();

        // ВАЖНО: Скачиваем ВСЕГДА 2 трека из выбранного плейлиста
        final remaining = targetTotalCount - targetDownloadedCount;
        final needToDownload = remaining > 0
            ? (remaining < 2 ? remaining : 2)
            : 0;


        if (needToDownload > 0) {
          for (int i = 0; i < needToDownload; i++) {
            // ВАЖНО: Проверяем интернет перед каждой итерацией скачивания
            if (!_isOnline) {
              debugPrint(
                '[ScheduleService] Internet connection lost during sequential download, stopping',
              );
              _isDownloadPaused = true;
              _wasDownloadingWhenOffline = true;
              break; // Прерываем скачивание, но продолжаем воспроизведение из кеша
            }

            debugPrint(
              '[ScheduleService] Downloading track ${i + 1}/$needToDownload from ${playlistToDownloadFrom.name}',
            );
            // Всегда скачиваем первый нескачанный трек из выбранного плейлиста
            await _downloadFirstUndownloadedTrack(playlistToDownloadFrom.id);
          }
        } else {
          debugPrint(
            '[ScheduleService] No tracks to download for ${playlistToDownloadFrom.name} (all downloaded)',
          );
        }

        // ВАЖНО: Обновляем мега-плейлист даже во время воспроизведения,
        // но безопасно, чтобы новые треки были доступны для следующего переключения
        // Используем безопасное обновление через setShuffledTracks, которое не прерывает воспроизведение
        try {
          // Обновляем мега-плейлист, чтобы новые треки были доступны
          await _updateMegaPlaylist();

          // Если плеер не играет, обновляем треки через refreshDownloadedTracks
          if (!_audioService.playing) {
            await _audioService.refreshDownloadedTracks();
          } else {
            // Во время воспроизведения просто обновляем список треков через setShuffledTracks
            // Это безопасно и не прерывает текущее воспроизведение
            debugPrint(
              '[ScheduleService] Updating tracks list during playback (safe update)',
            );
            // setShuffledTracks уже вызывается в _updateMegaPlaylist, если нужно
          }
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist/audio after sequential download: $e',
          );
        }
        _isDownloading = false;
        _currentDownloadingPlaylist = null;
        debugPrint(
          '[ScheduleService] Sequential download completed for $needToDownload track(s) from ${playlistToDownloadFrom.name}',
        );
        notifyListeners();
      } else {
        debugPrint(
          '[ScheduleService] Selected playlist ${playlistToDownloadFrom.name} is fully downloaded',
        );
      }
    } else {
      debugPrint('[ScheduleService] All playlists are fully downloaded');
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
  }

  /// Ждёт пока мега-плейлист построится из кеша (фоновый процесс из initialize()).
  /// Вызывается при перезапуске приложения чтобы не ждать 30с на экране загрузки.
  Future<void> buildMegaPlaylistFromCache({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    // Ждём пока фоновый _createMegaPlaylist() (запущен в initialize()) не заполнит список
    while (_megaPlaylistTracks.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 150));
    }
    debugPrint(
      '[ScheduleService] buildMegaPlaylistFromCache done: ${_megaPlaylistTracks.length} tracks',
    );
  }

  // Убираем метод clearCacheAndSync - он больше не нужен
  // Future<void> clearCacheAndSync() async { ... }

  /// Вызывается после завершения фоновой загрузки треков.
  /// Собирает ID всех треков из текущих плейлистов и передаёт в CacheService
  /// для удаления "сирот" (треков удалённых плейлистов) старше 10 дней.
  void _evictInactiveTracksIfOverLimit() {
    final activeTrackIds = <int>{};
    for (final playlist in _playlists) {
      for (final track in playlist.tracks) {
        activeTrackIds.add(track.id);
      }
    }
    _cacheService
        .evictInactiveTracksIfOverLimit(activeTrackIds)
        .catchError(
          (e) => debugPrint('[ScheduleService] evict error: $e'),
        );
  }
}
