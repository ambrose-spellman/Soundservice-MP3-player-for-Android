import 'dart:async';
import 'dart:io' show File, RawDatagramSocket, InternetAddress, RawSocketEvent;
import 'dart:typed_data';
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
import 'package:flutter/foundation.dart'
    show ChangeNotifier, VoidCallback, visibleForTesting;
import 'package:flutter/foundation.dart' as foundation;
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/app_directories.dart';
import 'timezone_service.dart';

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
  Timer? _cacheStatusTimer;
  Timer? _playlistCheckTimer; // Таймер проверки плейлистов каждые 3 минуты
  Timer? _serverTimeSyncTimer; // Периодическая проверка серверных часов
  Timer? _downloadProgressTimer; // Периодическое обновление UI во время скачивания
  /// Время последнего успешного запроса /schedule/playlists — для де-дупа
  /// близких подряд запросов (например стартовый дубль init + «+5s» тик таймера).
  DateTime? _lastPlaylistsFetchedAt;
  /// Время последнего успешного запроса song_is_random — настройка меняется
  /// редко, поэтому в 1-мин тике проверяем не чаще раза в сутки.
  DateTime? _lastSongRandomFetchedAt;
  String? _authCode;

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
  // запуск preload каждую минуту после активации плейлиста.
  final Set<int> _downloadTriggeredPlaylistIds = {};

  // Реальный набор активных плейлистов на момент последнего _updateMegaPlaylist().
  // ВАЖНО: раньше "предыдущий" набор восстанавливался задним числом из треков,
  // уже попавших в _megaPlaylistTracks — это давало ложные "плейлисты изменились"
  // почти на каждом тике, пока не все активные плейлисты успевали скачать хотя бы
  // 1 трек (см. диагностику зацикливания мега-плейлиста). Держим реальное состояние.
  Set<int> _lastKnownActivePlaylistIds = {};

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
  // Курсор прохода по _playlistShuffledTracks для round-robin предзагрузки
  // в preloadAllPlaylists() — сколько треков плейлиста уже просмотрено в
  // текущем проходе. Отдельно от _playlistDownloadedCount (тот считает
  // успешные закачки, этот — позицию сканирования).
  final Map<int, int> _preloadScanCursor = {}; // playlistId -> track index
  final Map<int, bool> _playlistReadyToPlay =
      {}; // playlistId -> ready (min 2 tracks)

  // ВАЖНО: true во время AppProvider._selectAndSetupPlaylist() при старте
  // приложения. Фоновый прелоад, запущенный (не дожидаясь) внутри
  // initialize(), может докачать первые треки и вызвать _updateMegaPlaylist()
  // → _reconcileQueue() → canAutoStart ПАРАЛЛЕЛЬНО с тем, как
  // _selectAndSetupPlaylist() сама строит Mega Playlist и зовёт setPlaylist().
  // Оба пути независимо вызывают "выставить текущий трек"/forceReinit()
  // движка — если они переплетаются, движок физически играет трек из
  // ОДНОГО вызова, пока UI (currentTrack) уже показывает трек из ДРУГОГО —
  // "играет песня из одного плейлиста, показывается из другого", особенно
  // заметно на первом запуске после перезагрузки ПК. AppProvider выставляет
  // этот флаг на время своего единственного официального startup-пути —
  // canAutoStart сам по себе остаётся рабочим для ВСЕХ случаев после
  // старта (возврат из паузы по расписанию и т.п.), просто не лезет в
  // узкое окно, где плеер и так уже настраивается явно.
  bool suppressAutoStartOnInit = false;

  // play() от canAutoStart асинхронный: пока он не поставил трек, следующий
  // _reconcileQueue() (их зовут подряд — прелоад, докачка, таймер) снова
  // видит "текущего нет, буфер не пуст" и вызывает второй play(), который
  // вытаскивает из очереди ДРУГОЙ трек. Один auto-start за раз.
  bool _autoStartInFlight = false;
  Future<void>? _autoStartFuture;
  int _autoStartGen = 0;

  /// Единственная точка запуска воспроизведения "само" (очередь и сторож):
  /// ставит флаг, ограничивает попытку 30 с и снимает флаг только своей
  /// попыткой — иначе зависший старый play(), завершившись позже, сбросил бы
  /// флаг уже идущего восстановления сторожа.
  void _launchAutoStart(String tag, Future<void> Function() action) {
    final gen = ++_autoStartGen;
    _autoStartInFlight = true;
    final f = action()
        .timeout(const Duration(seconds: 30))
        .catchError((Object e) {
      debugPrint('[ScheduleService] $tag error: $e');
    }).whenComplete(() {
      if (gen != _autoStartGen) return;
      _autoStartInFlight = false;
      _autoStartFuture = null;
    });
    _autoStartFuture = f;
  }

  /// Ждёт завершения auto-start из очереди, прежде чем кто-то другой
  /// трогает плеер (clearAllTracks/setPlaylist → forceReinit). Лог 29.12
  /// 09:30: очередь запустила трек, через 0,7 с путь "Active playlists
  /// detected without initialized player" стёр его и деинитил движок прямо
  /// под play() — плеер молчал до ручного перезапуска.
  Future<void> _waitForQueueAutoStart() async {
    final f = _autoStartFuture;
    if (!_autoStartInFlight || f == null) return;
    debugPrint(
      '[ScheduleService] Waiting for in-flight queue auto-start before touching the player',
    );
    try {
      await f.timeout(const Duration(seconds: 15));
    } catch (_) {}
  }

  // Отслеживание состояния интернета
  bool _isOnline = true;
  bool _wasDownloadingWhenOffline = false;
  // Дебаунс на connectivity events — при флапе не реагируем на каждое событие
  Timer? _connectivityDebounceTimer;

  // Качество соединения: устанавливается по результату самого _fetchPlaylistsFromServer
  // (успех → true, ошибка/таймаут → false). Раньше был отдельный 5-сек ping
  // getSettings() каждую минуту — лишний трафик, теперь сигнал берём из основного запроса.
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
    final result = _playbackQueue.reconcile(
      getNowSynced(),
      paths.keys.toSet(),
      downloadedPaths: paths,
    );

    // ВАЖНО: canAutoStart ("текущего трека нет, но в буфере есть что играть")
    // был спроектирован именно для само-восстановления плеера, когда он
    // остановился при отсутствии активного плейлиста, а теперь плейлист
    // появился (см. доккомент QueueReconcile в playback_queue.dart) — но
    // сигнал никогда никуда не был подключён с самой миграции на очередь.
    // Без этого плеер молча оставался остановленным до ручного нажатия
    // Play — а если в момент нажатия по расписанию тоже ничего не активно
    // (узкое окно сразу после правки расписания в админке), кнопка тоже
    // ничего не делает, и восстановления не происходит вообще до следующей
    // ручной попытки. Не трогаем реальную паузу пользователя — тот же
    // принцип, что и везде в этом файле (_switchToPlaylist и т.п.).
    if (result.canAutoStart &&
        !_audioService.isPausedByUser &&
        !suppressAutoStartOnInit &&
        !_isSwitchingPlaylist) {
      if (_autoStartInFlight) {
        debugPrint(
          '[ScheduleService] Queue can auto-start, but previous auto-start still in flight — skipping',
        );
        return;
      }
      debugPrint(
        '[ScheduleService] Queue can auto-start (was stopped, active playlist now available) — resuming',
      );
      _launchAutoStart('Queue auto-start', _audioService.play);
    } else if (result.canAutoStart &&
        (suppressAutoStartOnInit || _isSwitchingPlaylist)) {
      debugPrint(
        '[ScheduleService] Queue can auto-start, but suppressed — '
        '${_isSwitchingPlaylist ? "_switchToPlaylist() already in flight" : "app startup is still setting up the player itself"}',
      );
    }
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

    // Перестраиваем мега‑плейлист (для UI) и синхронизируем режим с очередью —
    // _createMegaPlaylist() уже вызывает _reconcileQueue(), которая пробрасывает
    // song_is_random в PlaybackQueue (будущий буфер пересобирается под новый
    // режим, текущий трек не трогается).
    await _createMegaPlaylist();

    if (_megaPlaylistTracks.isEmpty) {
      debugPrint('[ScheduleService] Mega playlist is empty after mode change');
      return;
    }

    if (_audioService.playing || _audioService.currentTrack != null) {
      _audioService.updateActivePlaylists(getAllActivePlaylists());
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

  /// Запуск таймера расписания (событийный подход)
  void _startScheduleTimer() {
    _scheduleTimer?.cancel();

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

  /// Самоисцеление: если после сборки мега-плейлиста из кэша он остался
  /// пустым при наличии активных плейлистов — запускает реальную докачку
  /// для тех из них, у кого 0 закешированных треков. Без этого вызова
  /// периодический тик (когда список плейлистов с сервера не изменился —
  /// см. ветку "No changes in playlists" в _updatePlaylistsFromServer) мог
  /// вечно пересобирать мега-плейлист из кэша и оставаться пустым, даже
  /// если интернет уже давно восстановился после разовой ложной "нет сети"
  /// на самом старте (preloadAllPlaylists() не переповторяет проверку).
  /// Де-дуп через _downloadTriggeredPlaylistIds — тот же паттерн, что уже
  /// используется в _updateMegaPlaylist() для новых активных плейлистов.
  void _triggerDownloadForEmptyActivePlaylists(List<Playlist> active) {
    if (_megaPlaylistTracks.isNotEmpty) return;
    for (final playlist in active) {
      if (_downloadTriggeredPlaylistIds.contains(playlist.id)) continue;
      _downloadTriggeredPlaylistIds.add(playlist.id);
      debugPrint(
        '[ScheduleService] Self-heal: mega playlist empty despite active '
        'playlist "${playlist.name}", triggering download',
      );
      _preloadPlaylistFirstTracksForAll(playlist).catchError((e) {
        debugPrint(
          '[ScheduleService] Self-heal download error for ${playlist.name}: $e',
        );
      });
    }
  }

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

    _megaPlaylistTracks = await _collectMegaPlaylistTracks(activePlaylists);
  }

  /// Собирает скачанные треки по всем активным плейлистам в единый список
  /// без дублей — источник для UI (список треков мега-плейлиста, счётчик
  /// для блэклиста). Используется и в _createMegaPlaylist(), и в
  /// _updateMegaPlaylist() — раньше это были две независимые копии одной и
  /// той же логики, из-за чего фикс бана применился только к одной из них.
  ///
  /// getCachedTrackIdToPath(): один listdir + File.exists() для audio.mp3 —
  /// быстро и фильтрует in-progress .tmp загрузки. Также возвращает пути,
  /// поэтому треки сразу получают localPath.
  //
  // ВАЖНО: этот список больше НЕ определяет порядок/выбор воспроизведения —
  // это делает PlaybackQueue (через _reconcileQueue()). Он служит только
  // источником для UI, поэтому порядок/балансировка/шаффл здесь не нужны —
  // просто объединение без дублей. (Раньше здесь был round-robin/random
  // balancing с решаффлом хвоста — именно этот код годами давал баг
  // "залипание на паре треков", который мы фиксировали весь день; в
  // queue-driven режиме он не нужен.)
  //
  // ВАЖНО: исключаем PlaybackQueue.isBanned() — сервер может ещё отдавать
  // забаненный трек в составе плейлиста, а локальный файл бан не удаляет,
  // поэтому без этого фильтра забаненный трек возвращался бы сюда на
  // каждой пересборке, хотя очередь его больше никогда не выберет. UI в
  // этом случае показывал бы бесконечный спиннер ("треки есть, грузится")
  // вместо корректного пустого состояния.
  Future<List<Track>> _collectMegaPlaylistTracks(
    List<Playlist> activePlaylists,
  ) async {
    final cachedIdToPath = await _cacheService.getCachedTrackIdToPath();
    final seen = <int>{};
    final result = <Track>[];
    for (final playlist in activePlaylists) {
      // ДИАГНОСТИКА: ловим случаи, когда в кэше плейлиста числится мало
      // треков (playlist.tracks — устаревший локальный список), но на диске
      // реально скачано намного больше.
      final downloadedCount =
          playlist.tracks.where((t) => cachedIdToPath.containsKey(t.id)).length;
      debugPrint(
        '[ScheduleService] MEGA-DEBUG "${playlist.name}": playlist.tracks=${playlist.tracks.length}, downloaded=$downloadedCount',
      );
      for (final t in playlist.tracks) {
        final path = cachedIdToPath[t.id];
        if (path == null) continue;
        if (_playbackQueue.isBanned(t.id)) continue;
        _trackIdToPlaylistName[t.id] = playlist.name;
        if (!seen.add(t.id)) continue;
        result.add(t.localPath != null ? t : t.copyWith(localPath: path));
      }
    }
    return result;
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

  /// Обновляет мега-плейлист. ВАЖНО: это больше не влияет на то, что реально
  /// играет — выбор трека полностью делает PlaybackQueue (через
  /// _reconcileQueue() ниже). Этот список — источник для UI (список треков
  /// мега-плейлиста в player_screen, счётчик для блэклиста), поэтому здесь
  /// просто объединение скачанных треков активных плейлистов, без
  /// балансировки/шаффла/решаффла хвоста — раньше именно эта логика годами
  /// давала баг "залипание на паре треков, пока десятки скачанных лежат
  /// недостижимыми в хвосте".
  Future<void> _updateMegaPlaylist() async {
    // ВАЖНО: В офлайне НЕ обновляем мега-плейлист, чтобы не нарушить текущее воспроизведение
    // Мега-плейлист остается с текущими скачанными треками из кеша
    if (!_isOnline) {
      return;
    }

    // Мьютекс: при флапе интернета несколько вызовов могут прийти параллельно.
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
      final currentActivePlaylistIds = activePlaylists.map((p) => p.id).toSet();

      if (activePlaylists.isEmpty) {
        debugPrint(
          '[ScheduleService] No active playlists, clearing mega playlist',
        );
        _megaPlaylistTracks.clear();
        _lastKnownActivePlaylistIds = {};
        _downloadTriggeredPlaylistIds.clear();

        // Если плеер играл — останавливаем немедленно, не ждём следующего тика
        if (_currentActivePlaylist != null) {
          _currentActivePlaylist = null;
          _audioService.updateActivePlaylists([]);

          if (_audioService.isPlayingCommercial) {
            // ВАЖНО: Реклама сейчас звучит — НЕ дёргаем stop()/clearAllTracks().
            // clearAllTracks() стирает _currentShuffledTracks, из которого
            // CommercialPlaybackManager.playCommercials() в finally-блоке
            // резолвит трек для возврата к музыке после рекламы — при пустом
            // списке возврат к музыке молча не происходит (зависание плеера,
            // баги 61/62/63). Даём треку доиграть, onTrackCompleted сам
            // остановит воспроизведение, когда обнаружит отсутствие активных
            // плейлистов.
            debugPrint(
              '[ScheduleService] Active playlist gone during commercial — deferring stop until commercial/track completes',
            );
            notifyListeners();
            return;
          }

          debugPrint(
            '[ScheduleService] Active playlist gone — stopping playback immediately',
          );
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
          _audioService.clearAllTracks();
          notifyListeners();
        }
        return;
      }

      // Собираем скачанные треки по всем активным плейлистам (без дублей,
      // без забаненных — см. _collectMegaPlaylistTracks()).
      final result = await _collectMegaPlaylistTracks(activePlaylists);

      // Начинаем скачивание для новых активных плейлистов, чтобы их треки
      // стали доступны для воспроизведения. Используем реальный "предыдущий"
      // набор активных плейлистов (_lastKnownActivePlaylistIds), а не
      // восстановленный задним числом из содержимого мега-плейлиста — та
      // реконструкция была источником ложных "плейлисты изменились" на
      // каждом тике, пока не все активные плейлисты успевали скачать хотя
      // бы 1 трек.
      final diff = diffActivePlaylistIds(
        currentActivePlaylistIds: currentActivePlaylistIds,
        lastKnownActivePlaylistIds: _lastKnownActivePlaylistIds,
        downloadTriggeredPlaylistIds: _downloadTriggeredPlaylistIds,
      );
      _downloadTriggeredPlaylistIds.removeAll(diff.deactivated);

      final newActivePlaylistIds = diff.newlyActivated;

      if (newActivePlaylistIds.isNotEmpty) {
        debugPrint(
          '[ScheduleService] New active playlists detected: $newActivePlaylistIds, starting download',
        );
        for (final playlistId in newActivePlaylistIds) {
          final newPlaylist = activePlaylists.firstWhere((p) => p.id == playlistId);
          _downloadTriggeredPlaylistIds.add(playlistId);
          debugPrint(
            '[ScheduleService] Starting download for newly activated playlist: ${newPlaylist.name}',
          );
          _preloadPlaylistFirstTracksForAll(newPlaylist).catchError((e) {
            debugPrint(
              '[ScheduleService] Error starting download for ${newPlaylist.name}: $e',
            );
          });
        }
      }

      _lastKnownActivePlaylistIds = currentActivePlaylistIds;

      final changed = result.length != _megaPlaylistTracks.length ||
          !_tracksListsEqual(result, _megaPlaylistTracks);
      _megaPlaylistTracks = result;

      if (changed) {
        // ВАЖНО: Уведомляем UI об обновлении мега-плейлиста, чтобы список
        // треков/счётчик для блэклиста обновились.
        notifyListeners();
      }
    } finally {
      _isUpdatingMegaPlaylist = false;
    }
  }

  /// Сравнивает два списка треков
  static bool _tracksListsEqual(List<Track> list1, List<Track> list2) {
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

  /// Вычисляет, какие плейлисты стали активны с последнего цикла (и ещё не
  /// запускали докачку) и какие деактивировались. Раньше это реконструировалось
  /// задним числом из содержимого мега-плейлиста, что давало ложные "плейлисты
  /// изменились" на каждом тике, пока не все активные плейлисты успевали
  /// скачать хотя бы 1 трек. Static + pure — чтобы можно было протестировать
  /// именно этот diff без поднятия всего ScheduleService.
  static ({Set<int> newlyActivated, Set<int> deactivated}) diffActivePlaylistIds({
    required Set<int> currentActivePlaylistIds,
    required Set<int> lastKnownActivePlaylistIds,
    required Set<int> downloadTriggeredPlaylistIds,
  }) {
    final deactivated =
        lastKnownActivePlaylistIds.difference(currentActivePlaylistIds);
    final newlyActivated = currentActivePlaylistIds
        .difference(lastKnownActivePlaylistIds)
        .difference(downloadTriggeredPlaylistIds);
    return (newlyActivated: newlyActivated, deactivated: deactivated);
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
  static const _serverClockUtcKey = 'server_clock_utc_ms';
  static const _serverClockLocalUtcKey = 'server_clock_local_utc_ms';
  static const _serverTimeSyncInterval = Duration(minutes: 10);

  // ── Предупреждение о сбитых дате/времени устройства ──
  //
  // Выставляется из ApiService.onClockSkewDetected (см. там) — фоновые
  // запросы (расписание, current_song и т.п.) молча ретраятся без единого
  // сигнала пользователю, если часы сбиты достаточно сильно, чтобы
  // TLS-рукопожатие не проходило вообще. Снимается автоматически при первом
  // же успешном ответе (см. _onServerDateReceived ниже — раз Date-заголовок
  // дошёл, значит handshake прошёл и часы уже не мешают), либо вручную через
  // dismissClockSkewWarning().
  bool _clockSkewDetected = false;
  bool get clockSkewDetected => _clockSkewDetected;

  // Наблюдение за системными часами: помогает заметить ручную правку времени
  // на устройстве (например, пользователь вернул часы назад/вперёд) и
  // форсировать синхронизацию времени / обновление плейлистов.
  DateTime _lastSystemUtc = DateTime.now().toUtc();
  Timer? _systemClockWatchTimer;
  static const Duration _systemClockWatchInterval = Duration(seconds: 5);

  void _onClockSkewDetected() {
    if (_isDisposed || _clockSkewDetected) return;

    if (!shouldSurfaceClockSkewWarning(_serverTimeDelta)) {
      // TLS handshake упал, но известная дельта с сервером небольшая —
      // почти наверняка не сломанные часы (легитимный часовой пояс
      // устройства или случайный сетевой сбой). Не пугаем пользователя
      // баннером, но recovery всё равно безопасно запускаем на всякий случай.
      debugPrint(
        '[ScheduleService] TLS handshake failed but Δ=${_serverTimeDelta?.inMinutes}min '
        'is within normal range — not surfacing clock-skew warning',
      );
      unawaited(_recoverAfterClockSkew());
      return;
    }

    debugPrint(
      '[ScheduleService] Clock-skew (TLS certificate) failure detected in '
      'background request — surfacing warning to user',
    );
    _clockSkewDetected = true;
    notifyListeners();
    // Ошибка TLS может прийти не через основной ApiService, а из отдельного
    // Dio-загрузчика треков. Поэтому одного предупреждения недостаточно:
    // сразу корректируем tracker через NTP и повторяем подготовку активного
    // плейлиста, не переводя пользователя в logout/offline screen.
    unawaited(_recoverAfterClockSkew());
  }

  Future<void> _recoverAfterClockSkew() async {
    try {
      await _attemptNtpFallback();
      await _updateMegaPlaylist();
      if (_playlists.any((p) => p.isActiveAt(getNowSynced()))) {
        // Не запускаем второй проход, если стартовая предзагрузка ещё идёт.
        if (!_isPreloading) {
          await preloadAllPlaylists();
        }
        if (_megaPlaylistTracks.isNotEmpty) {
          _notificationController.add('internet_restored');
        }
      }
    } catch (e) {
      debugPrint('[ScheduleService] Clock-skew recovery failed: $e');
    }
  }

  void dismissClockSkewWarning() {
    if (!_clockSkewDetected) return;
    _clockSkewDetected = false;
    notifyListeners();
  }

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  ScheduleService() {
    // Синхронизация времени по заголовку Date с любого HTTP-ответа —
    // см. _onServerDateReceived.
    _apiService.onServerDate = _onServerDateReceived;
    // TLS-ошибка из-за неверных системных часов не является logout и не
    // должна менять экран авторизации. Только показываем предупреждение;
    // расписание продолжает работать из кэша, а NTP/следующий Date-header
    // обновит поправку времени.
    _apiService.onClockSkewDetected = _onClockSkewDetected;

    // Подключаем callback для уведомления о начале воспроизведения трека
    _audioService.onTrackStarted = onTrackStarted;

    // После рекламы плеер возвращается на ТОТ ЖЕ трек, что играл до неё —
    // де-дуп в notifyCurrentTrackChanged() посчитает его уже отправленным
    // и не пошлёт current_song повторно. Но пока крутилась реклама, сервер
    // получил current_commercial и его "сейчас играет" уже не указывает на
    // этот трек — в админке имя трека пропадает, хотя канал остаётся "в
    // эфире". Форсируем повторную отправку именно на этот переход.
    _audioService.onMusicResumedAfterCommercial = () {
      _forceResendCurrentSong = true;
    };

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

    // Попытка NTP-фолбэка через несколько секунд после старта, если
    // ещё не пришёл Date-заголовок от сервера. NTP помогает получить
    // корректное UTC-время без HTTPS/TLS и используется только как фолбэк.
    Future.delayed(const Duration(seconds: 2), () {
      if (_serverTimeDelta == null) {
        _attemptNtpFallback().catchError((e) {
          debugPrint('[ScheduleService] NTP fallback error: $e');
        });
      }
    });

    // Подключаем callback для смены трека: сразу обновляем UI
    _audioService.onTrackSwitched = () {
      // Синхронизируем индекс трека с реально играющим
      _audioService.syncCurrentTrackWithPlayer();
      // Сразу обновляем UI, чтобы инфо о треке обновилось немедленно
      notifyListeners();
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

    // Подключаем callback для удаления трека из мега-плейлиста
    _audioService.onRemoveTrackFromMegaPlaylist = (int trackId) {
      removeTrackFromMegaPlaylist(trackId);
    };

    // Запускаем наблюдатель за системными часами — если часы резко поменялись,
    // это сигнал к попытке синхронизации времени и обновлению расписания.
    _lastSystemUtc = DateTime.now().toUtc();
    _systemClockWatchTimer = Timer.periodic(_systemClockWatchInterval, (_) async {
      try {
        final nowUtc = DateTime.now().toUtc();
        final elapsed = nowUtc.difference(_lastSystemUtc).inSeconds;
        // Обычный интервал ~ _systemClockWatchInterval (5s). Большой скачок
        // (>30s) означает, что системные часы были изменены или устройство
        // проснулось из сна — реагируем на это.
        if (elapsed.abs() > 30) {
          debugPrint('[ScheduleService] System clock jump detected: ${elapsed}s — attempting resync');
          _lastSystemUtc = nowUtc;
          await _handleSystemClockJump(elapsed);
        } else {
          _lastSystemUtc = nowUtc;
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error in system clock watcher: $e');
      }
    });

    // ── Queue-driven selection (migration branch) ──
    // Колбэки привязаны; AudioService начнёт их звать на этапе флипа селекции.
    _audioService.onRequestNextTrack = requestNextTrack;
    _audioService.onRequestPreviousTrack = () => _playbackQueue.previous();
    _audioService.onPeekNextTrack = () => _playbackQueue.next;

    // Даём AudioService доступ к дебаунсированному состоянию сети — иначе
    // офлайн-проверка чёрного списка (throwIfOfflineForBlacklist) опрашивает
    // Connectivity() напрямую и может поймать false-negative прямо в момент
    // флапа интернета (баг 79).
    _audioService.getIsOnline = () => _isOnline;

    // Состав плейлистов для лимита кэша: место делится между плейлистами
    // по долям, треки расписания не вытесняются (см. CacheService.
    // hasRoomForDownload). null — плейлисты ещё не загружены.
    CacheService.playlistTrackIdsProvider = () => _playlists.isEmpty
        ? null
        : {
            for (final p in _playlists)
              p.id: {for (final t in p.tracks) t.id},
          };

    // Передаем сервисы в AudioPlayerService
    _audioService.setCacheService(_cacheService);
    _audioService.setApiService(_apiService);
    // AuthCode будет установлен позже в initialize()

    _subscribeToConnectivity();
  }

  /// Подписывается на изменения сети. Вынесено из конструктора в отдельный
  /// метод и вызывается ЕЩЁ РАЗ из initialize() — ScheduleService живёт как
  /// синглтон (создаётся один раз в AppProvider) и конструктор с этой
  /// подпиской выполняется ровно один раз за всё время жизни процесса, а
  /// logout() отменял _connectivitySubscription, но ничто не пересоздавало
  /// её при следующем входе. После ПЕРВОГО логаута за сессию приложения
  /// живое отслеживание сети было мертво навсегда: кнопка чёрного списка и
  /// "обновить рекламу" продолжали писать "нет интернета" даже при рабочей
  /// сети (баги 4/5), пока помогало только самолечение в
  /// _onServerDateReceived — а у CommercialService свой отдельный
  /// ApiService, на который это самолечение не распространялось. cancel()
  /// на уже отменённой/null подписке безопасен, так что повторный вызов
  /// из initialize() просто пересоздаёт её.
  void _subscribeToConnectivity() {
    _connectivitySubscription?.cancel();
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
        _handleInternetRestored();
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
        } else {
        }

        _notificationController.add('internet_lost');
      }
      }); // end debounce timer
    });
  }

  /// Восстанавливает состояние сервиса после возврата интернета: сбрасывает
  /// паузу докачки, будит рекламу (у неё свой ApiService, поэтому она не
  /// получает connectivity-событие напрямую) и досрочно обновляет
  /// расписание, не дожидаясь планового тика.
  ///
  /// ВАЖНО: вызывается не только из onConnectivityChanged — этот поток на
  /// части устройств (особенно Windows) иногда просто не эмитит событие
  /// восстановления сети, и тогда _isOnline замирал false навсегда, пока
  /// приложение не перезапустят вручную: кнопка чёрного списка (читает
  /// именно этот флаг через getIsOnline, см. _throwIfOfflineForBlacklist)
  /// и кнопка "обновить рекламу" (застрявший CommercialService так и не
  /// получал handleNetworkRestored()) продолжали писать "нет интернета"
  /// при реально работающей сети. _onServerDateReceived — который
  /// срабатывает на КАЖДОМ успешном HTTPS-ответе независимо от
  /// connectivity-стрима — тоже зовёт этот метод при обнаружении, что
  /// _isOnline всё ещё false, и служит подстраховкой.
  void _handleInternetRestored() {
    debugPrint('[ScheduleService] Internet connection restored');
    _notificationController.add('internet_restored');

    // ВАЖНО: Сбрасываем флаг паузы скачивания при восстановлении интернета
    _isDownloadPaused = false;

    // ВАЖНО: Выполняем обновления в фоне, чтобы не блокировать воспроизведение
    Future.microtask(() async {
      try {
        // Время синхронизируется автоматически через заголовок Date на
        // любом успешном HTTP-ответе (см. _onServerDateReceived — HTTPS,
        // в отличие от NTP/UDP-123, почти никогда не блокируется сетью).
        // Этот запрос — повод получить свежий Date сразу после восстановления
        // связи (заодно обновляет и сами плейлисты). Если часы устройства
        // были неверны, дельта изменится и _onServerDateReceived сам
        // пересчитает расписание/разморозит плеер.
        await _checkAndUpdatePlaylists();

        // Рекламный сервис использует отдельный ApiService и не получает
        // connectivity-событие напрямую. Сразу сбрасываем его fetch-guard,
        // обновляем кэш рекламы и проверяем слот, не дожидаясь минуты.
        await _commercialService?.handleNetworkRestored();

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

        // Не пересобираем мега-плейлист поверх работающего аудио сразу
        // после восстановления сети: при смене серверного времени/списка
        // этот reconcile может остановить текущий кешированный трек.
        // Очередной плановый тик обновит его уже безопасно.
        if (!(_audioService.playing || _audioService.currentTrack != null)) {
          // Плеер не играет - можно безопасно обновить мега-плейлист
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
      return await _playCommercial(commercialTracks, commercialName);
    };

    // Проверка состояния плеера: на паузе вообще не запускаем проверку
    // расписания рекламы (не дёргаем сервер, не помечаем как сыграно).
    _commercialService?.isPlayerActive = () => _audioService.playing;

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

  /// Воспроизведение рекламы. Возвращает true если реклама реально проигралась.
  Future<bool> _playCommercial(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) async {
    debugPrint(
      '[ScheduleService] Воспроизведение рекламы: $commercialName (${commercialTracks.length} треков)',
    );

    Timer? uiTicker;
    try {
      // AudioPlayerService не является ChangeNotifier, поэтому UI сам не
      // узнаёт о переходе в рекламный блок. Публикуем состояние до и после
      // воспроизведения, а во время длинного блока поддерживаем баннер.
      notifyListeners();
      uiTicker = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (_audioService.isPlayingCommercial) notifyListeners();
      });
      final played = await _audioService.playCommercials(commercialTracks, commercialName);
      if (played) {
        debugPrint('[ScheduleService] Реклама успешно воспроизведена');
      } else {
        debugPrint('[ScheduleService] Реклама пропущена (пауза/navigation), retry в следующем тике');
      }
      return played;
    } catch (e) {
      debugPrint('[ScheduleService] Ошибка воспроизведения рекламы: $e');
      return false;
    } finally {
      uiTicker?.cancel();
      notifyListeners();
    }
  }

  // Геттеры
  List<Playlist> get playlists => _playlists;

  /// Есть сеть и сервер отвечает (то же, что online/netOk в [HB]).
  bool get isNetworkAvailable => _isOnline && _connectionIsGoodEnough;

  /// Активные сейчас по расписанию плейлисты есть, но ни в одном нет треков
  /// (пустые на сервере или все треки ушли в чёрный список). Это НЕ офлайн:
  /// интернет есть, просто играть нечего, пока в кабинете не добавят треки.
  bool get activePlaylistsHaveNoTracks =>
      hasNoPlayableTracks(getAllActivePlaylists(), _playbackQueue.isBanned);

  /// Есть активный плейлист хотя бы с одним не забаненным треком — только
  /// тогда есть смысл уходить с экрана «в плейлисте нет треков». Отдельно
  /// от !activePlaylistsHaveNoTracks: тот true и когда активных плейлистов
  /// нет вовсе (например, сразу после logout, пока _playlists пуст).
  bool get activePlaylistsHavePlayableTracks =>
      getAllActivePlaylists()
          .any((p) => p.tracks.any((t) => !_playbackQueue.isBanned(t.id)));

  /// Активные плейлисты есть, но играть нечего: треков нет или все в ЧС.
  ///
  /// ВАЖНО: сервер продолжает отдавать забаненные треки в playlist.tracks
  /// (отфильтровывает их только PlaybackQueue). Раньше проверялось лишь
  /// tracks.isEmpty — если в плейлисте забанили все треки, плеер считал,
  /// что треки есть, и показывал «Нет подключения» при живом интернете.
  @visibleForTesting
  static bool hasNoPlayableTracks(
    List<Playlist> active,
    bool Function(int trackId) isBanned,
  ) =>
      active.isNotEmpty &&
      active.every((p) => p.tracks.every((t) => isBanned(t.id)));
  Playlist? get currentActivePlaylist => _currentActivePlaylist;
  AudioPlayerService get audioService => _audioService;
  CacheService get cacheService => _cacheService;
  ApiService get apiService =>
      _apiService; // Для настройки callback onUnauthorized

  int? _lastSentCurrentSongId;
  bool _isSendingCurrentSong = false;
  int? _pendingCurrentSongTrackId;
  bool _forceResendCurrentSong = false;

  /// Чистое решение "нужно ли слать current_song/channel для этого трека" —
  /// вынесено отдельно от notifyCurrentTrackChanged() чтобы быть тестируемым
  /// без поднятия ScheduleService/AudioPlayerService (у AudioPlayerService
  /// нативная аудио-зависимость, непригодная для юнит-тестов).
  /// См. test/services/notify_current_track_changed_test.dart.
  @foundation.visibleForTesting
  static bool shouldNotifyCurrentTrackChanged({
    required int? trackId,
    required String? authCode,
    required int? lastSentTrackId,
  }) {
    if (trackId == null) return false;
    if (authCode == null || authCode.isEmpty) return false;
    if (lastSentTrackId == trackId) return false; // де-дуп повторных вызовов на тот же трек
    return true;
  }

  /// Отправляет current_song + повторно шлёт channel status=active.
  /// Вызывается на КАЖДУЮ смену трека (см. onTrackChanged в AppProvider) —
  /// это тот самый периодический самовосстанавливающийся пинг, который был
  /// до 360ceb0/d62daec и который делал статус точки живучим к разовым
  /// сетевым сбоям. Без него единственная отправка при play/pause не
  /// восстанавливается, если однажды не дошла (см. audio_service.dart
  /// playerStateStream — тот шлёт только на смену isPlaying, без ретраев).
  ///
  /// ВАЖНО: запросы отправляются строго по одному (не параллельно). Если
  /// треки меняются быстрее, чем успевает пройти round-trip, параллельные
  /// POST'ы могут дойти до сервера не в том порядке — медленный ответ за
  /// старый трек приходит ПОСЛЕ быстрого за новый и отматывает индикатор
  /// "В ЭФИРЕ" в админке назад. Пока предыдущий запрос ещё летит, просто
  /// запоминаем актуальный трек и досылаем его сразу по завершении текущего.
  void notifyCurrentTrackChanged() {
    final track = _audioService.currentTrack;

    // Форс-пересылка после рекламы (см. onMusicResumedAfterCommercial в
    // конструкторе): сбрасываем "последний отправленный", чтобы обычный
    // де-дуп ниже не заблокировал повторную отправку того же трека.
    final forceResend = _forceResendCurrentSong;
    _forceResendCurrentSong = false;
    if (forceResend && track != null && track.id == _lastSentCurrentSongId) {
      _lastSentCurrentSongId = null;
    }

    if (!shouldNotifyCurrentTrackChanged(
      trackId: track?.id,
      authCode: _authCode,
      lastSentTrackId: _lastSentCurrentSongId,
    )) {
      return;
    }

    if (_isSendingCurrentSong) {
      _pendingCurrentSongTrackId = track!.id;
      return;
    }

    _sendCurrentSongSerialized(track!.id);
  }

  Future<void> _sendCurrentSongSerialized(int trackId) async {
    _isSendingCurrentSong = true;
    _lastSentCurrentSongId = trackId;
    try {
      await _apiService.sendCurrentSong(trackId, _authCode!);
      await _apiService.sendChannelStatus('active', _authCode!);
    } catch (e) {
      debugPrint('[ScheduleService] sendCurrentSong/sendChannelStatus error: $e');
    }
    _isSendingCurrentSong = false;

    final pendingTrackId = _pendingCurrentSongTrackId;
    _pendingCurrentSongTrackId = null;
    if (pendingTrackId != null &&
        pendingTrackId != _lastSentCurrentSongId &&
        _authCode != null) {
      _sendCurrentSongSerialized(pendingTrackId);
    }
  }

  // Инициализация с кодом авторизации
  Future<bool> initialize(
    String authCode, {
    bool checkAuth = true,
    VoidCallback? onPlaylistsLoaded,
  }) async {
    _isDisposed = false;
    _authCode = authCode;
    _checkAuth = checkAuth;

    // logout() отменяет connectivity-подписку, а конструктор (где она
    // изначально создаётся) выполняется только один раз за жизнь синглтона —
    // пересоздаём её на каждый вход, иначе после первого logout живое
    // отслеживание сети мертво до перезапуска приложения (баги 4/5).
    _subscribeToConnectivity();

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

    // Удаляем orphan-папки от прерванных загрузок (выключение питания, краш,
    // потеря сети). Без этого они: занимают место, искажают getCacheSizeBytes,
    // и копятся бесконечно на TV-box'ах с нестабильным интернетом.
    // Fire-and-forget — не блокируем splash.
    unawaited(_cacheService.cleanupOrphanTrackDirectories());

    // Восстанавливаем последнюю известную поправку часов до загрузки кэша.
    // Это позволяет продолжать расписание после перезапуска с неверными
    // системными часами, пока интернет ещё не появился.
    await _restoreServerClockAnchor();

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

      // Время синхронизируется автоматически через заголовок Date на любом
      // успешном HTTP-ответе (см. _onServerDateReceived) — без отдельного
      // блокирующего вызова: getSongIsRandomSetting ниже и первый тик
      // _playlistCheckTimer дадут первый Date в течение секунд после старта.
      // До этого getNowSynced() использует TimezoneService-фоллбэк.

      // Запускаем таймеры (быстрая операция)
      _startScheduleTimer();
      _startPlaylistCheckTimer();
      _startServerTimeSyncTimer();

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
              _lastSongRandomFetchedAt = DateTime.now();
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
          _startPlaylistCheckTimer();
          _startServerTimeSyncTimer();
          // Сюда попадаем и при медленной сети (таймаут 10 с), а не только
          // офлайн. Без фоновой предзагрузки неактивные сейчас плейлисты не
          // докачивались до перезапуска. Без сети загрузки просто не пройдут.
          preloadAllPlaylists().catchError((e) {
            debugPrint('[ScheduleService] Error in background preload (fallback): $e');
          });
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

  /// Единая точка контакта с /schedule/playlists: вызов + метка времени.
  /// Раньше API дёргался в двух местах с почти одинаковой обвязкой
  /// (_loadPlaylistsFromApi и _updatePlaylistsFromServer); теперь они оба
  /// идут через этот метод — одна точка для timestamp и любых будущих
  /// сквозных правок (ретраи, метрики и т.п.).
  Future<List<Playlist>> _fetchPlaylistsFromServer(
    String code, {
    bool checkAuth = true,
  }) async {
    try {
      final playlists = await _apiService.getPlaylists(
        code,
        checkAuth: checkAuth,
      );
      _lastPlaylistsFetchedAt = DateTime.now();
      // Успешный ответ сервера — соединение в порядке. Раньше это решал отдельный
      // getSettings()-пинг, теперь сигнал берём из самого playlists-запроса.
      _connectionIsGoodEnough = true;
      return playlists;
    } catch (_) {
      _connectionIsGoodEnough = false;
      rethrow;
    }
  }

  // Загрузка плейлистов из API
  Future<void> _loadPlaylistsFromApi() async {
    if (_authCode == null) return;

    try {
      _playlists =
          await _fetchPlaylistsFromServer(_authCode!, checkAuth: _checkAuth);

      await _cacheService.cachePlaylists(_playlists);

      debugPrint(
        '[ScheduleService] Loaded ${_playlists.length} playlists from API',
      );

      // НОВОЕ: сразу после получения плейлистов с сервера переоценим
      // активные плейлисты с учётом server time (getNowSynced()) и
      // форсируем пересборку мега-плейлиста. Это гарантирует, что если
      // сервер доступен, выбор плейлиста делается по времени сервера,
      // а не по локальным часам или кэшу.
      try {
        final nowSynced = getNowSynced();
        final serverActive = _playlists.where((p) => p.isActiveAt(nowSynced)).toList();
        if (serverActive.isNotEmpty) {
          _currentActivePlaylist = serverActive.first;
          _audioService.updateActivePlaylists(serverActive);

          debugPrint('[ScheduleService] Server-driven active playlist: ${_currentActivePlaylist!.name} (using server time)');

          // Пересобираем мега-плейлист немедленно — это обновит
          // _megaPlaylistTracks и даст возможность установить плейлист
          // в AudioService как можно раньше.
          await _updateMegaPlaylist();

          // Если есть скачанные треки и плеер не играет — установим
          // мега-плейлист сразу, чтобы начать проигрывание по расписанию сервера.
          if (_megaPlaylistTracks.isNotEmpty &&
              !_audioService.playing &&
              _audioService.currentTrack == null) {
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
            await _audioService.setPlaylist(megaPlaylist, isInitialization: true, useExistingShuffle: true);
            debugPrint('[ScheduleService] Forced setPlaylist from server-driven active playlist');
            notifyListeners();
          }
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error applying server-driven active playlist: $e');
      }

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

        // Проверяем готовность и запускаем загрузку если нужно.
        // ВАЖНО: НЕ ждём — внутри прогрессивная загрузка 5 треков. initialize()
        // ждёт этот метод с таймаутом 10 с: после сброса кэша загрузка не
        // успевала, initialize падал в "офлайн-режим" из кэша, где фоновая
        // загрузка остальных плейлистов не запускается (лог 29.12 10:39 —
        // скачаны 5 треков одного плейлиста, остальные только после перезапуска).
        unawaited(_checkPlaylistReadiness(activePlaylist).catchError((Object e) {
          debugPrint('[ScheduleService] Playlist readiness check error: $e');
        }));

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
      _logHeartbeat();
      _checkStalledPlayback();
      _checkAndUpdatePlaylists();
    });

    // Выполняем быструю проверку через 5 секунд после старта, чтобы UI быстрее увидел изменения
    Timer(const Duration(seconds: 5), () {
      _checkAndUpdatePlaylists();
    });
  }

  /// Сколько подряд минутных тиков плеер "молчит без причины".
  int _stalledTicks = 0;

  /// Сколько тиков подряд считаем зависанием (1–2 минуты тишины).
  static const int stalledTicksBeforeRecovery = 2;

  /// "Плеер должен играть, но молчит": трек выбран, есть активные плейлисты,
  /// а движок не играет и нет ни одной законной причины (пауза пользователя,
  /// реклама, навигация). Именно так выглядело зависание 19.12/20.12 в 09:40
  /// (playing=false track=... userPause=false active=4 час подряд).
  /// Сверяет закэшированный перемешанный список треков плейлиста с его
  /// текущим составом. Возвращает null, если состав не изменился.
  ///
  /// ВАЖНО: кэш _playlistShuffledTracks чистится только при старте/выходе.
  /// Когда на сервере в плейлист добавляли треки, поиск недокачанных шёл по
  /// старому списку и новых не видел: лог 28.12 00:02–09:30 — "4/41 tracks
  /// not yet cached" и тут же "No undownloaded tracks found", 4 трека
  /// скачались только после перезапуска. Порядок оставшихся треков и их
  /// localPath сохраняем, новые добавляем в конец в случайном порядке,
  /// удалённые с сервера убираем.
  static List<Track>? syncShuffledTracks(
    List<Track> cached,
    List<Track> current,
  ) {
    final currentIds = current.map((t) => t.id).toSet();
    final cachedIds = cached.map((t) => t.id).toSet();
    if (cachedIds.length == currentIds.length &&
        cachedIds.containsAll(currentIds)) {
      return null;
    }
    final kept = cached.where((t) => currentIds.contains(t.id)).toList();
    final added = current.where((t) => !cachedIds.contains(t.id)).toList()
      ..shuffle();
    return [...kept, ...added];
  }

  /// Перемешанный список треков плейлиста для загрузки, синхронный с его
  /// текущим составом (см. [syncShuffledTracks]).
  List<Track> _shuffledTracksFor(Playlist playlist) {
    final cached = _playlistShuffledTracks[playlist.id];
    if (cached == null || cached.isEmpty) {
      final fresh = List<Track>.from(playlist.tracks)..shuffle();
      _playlistShuffledTracks[playlist.id] = fresh;
      return fresh;
    }
    final synced = syncShuffledTracks(cached, playlist.tracks);
    if (synced == null) return cached;
    debugPrint(
      '[ScheduleService] Playlist ${playlist.id} composition changed '
      '(${cached.length} → ${synced.length} tracks), shuffle list refreshed',
    );
    _playlistShuffledTracks[playlist.id] = synced;
    return synced;
  }

  static bool isPlaybackStalled({
    required bool playing,
    required bool hasCurrentTrack,
    required bool pausedByUser,
    required bool playingCommercial,
    required bool navigating,
    required int activePlaylists,
  }) =>
      !playing &&
      hasCurrentTrack &&
      !pausedByUser &&
      !playingCommercial &&
      !navigating &&
      activePlaylists > 0;

  /// Сторож от "тихих" зависаний: какую бы гонку мы ни пропустили, плеер
  /// не должен молчать весь день до ручного перезапуска.
  void _checkStalledPlayback() {
    try {
      final a = _audioService;
      final stalled = isPlaybackStalled(
        playing: a.playing,
        hasCurrentTrack: a.currentTrack != null,
        pausedByUser: a.isPausedByUser,
        playingCommercial: a.isPlayingCommercial,
        navigating: a.state.isNavigating,
        activePlaylists: getAllActivePlaylists().length,
      );
      // Старт приложения и смена плейлиста сами управляют плеером — не мешаем.
      if (!stalled || suppressAutoStartOnInit || _isSwitchingPlaylist) {
        _stalledTicks = 0;
        return;
      }
      _stalledTicks++;
      // Идущий старт ждём: он сам снимет флаг максимум через 30 с (таймаут в
      // _launchAutoStart). 29.12 play() так и не вернулся, и без таймаута
      // сторож час ждал его вместо восстановления.
      if (_stalledTicks < stalledTicksBeforeRecovery || _autoStartInFlight) {
        return;
      }
      _stalledTicks = 0;
      debugPrint(
        '[ScheduleService] ⚠️ STALL: active playlists, track=${a.currentTrack?.id}, '
        'not playing and not paused for ~$stalledTicksBeforeRecovery min — restarting playback',
      );
      _launchAutoStart('STALL recovery', () async {
        await a.stop();
        await a.play();
      });
    } catch (e) {
      debugPrint('[ScheduleService] STALL check error: $e');
    }
  }

  /// Одна строка состояния плеера в минуту — "чёрный ящик" для редких
  /// зависаний. Заменяет десяток ежеминутных строк-маркеров (они режутся
  /// фильтром в AppLogger) и, в отличие от них, показывает именно то, что
  /// нужно при разборе "встал на паузу": играет ли движок, двигается ли
  /// позиция от минуты к минуте, какие флаги взведены (nav/ad/userPause),
  /// есть ли сеть и когда последний раз реально ответил сервер. Зависание
  /// видно как playing=true при неизменной pos, либо playing=false при
  /// userPause=false и active>0.
  void _logHeartbeat() {
    try {
      final a = _audioService;
      final track = a.currentTrack;
      final fetchAgo = _lastPlaylistsFetchedAt == null
          ? 'never'
          : '${DateTime.now().difference(_lastPlaylistsFetchedAt!).inSeconds}s';
      debugPrint(
        '[HB] playing=${a.playing} pos=${a.position.inSeconds}s '
        'track=${track?.id} userPause=${a.isPausedByUser} '
        'ad=${a.isPlayingCommercial} nav=${a.state.isNavigating} '
        'online=$_isOnline netOk=$_connectionIsGoodEnough '
        'active=${getAllActivePlaylists().length} mega=${_megaPlaylistTracks.length} '
        'dl=$_isDownloading dlPaused=$_isDownloadPaused fetch=$fetchAgo',
      );
    } catch (e) {
      debugPrint('[HB] error: $e');
    }
  }

  void _startServerTimeSyncTimer() {
    _serverTimeSyncTimer?.cancel();
    // Не ждём первый десятиминутный тик: после старта из кэша нужно сразу
    // получить актуальный Date-header и переоценить активный плейлист.
    unawaited(_checkServerTimeNow());
    _serverTimeSyncTimer = Timer.periodic(
      _serverTimeSyncInterval,
      (_) => _checkServerTimeNow(),
    );
    debugPrint(
      '[ScheduleService] Server time tracker started '
      '(every ${_serverTimeSyncInterval.inMinutes} minutes)',
    );
  }

  Future<void> _checkServerTimeNow() async {
    if (_isDisposed || _authCode == null) return;
    try {
      // Проверяем API независимо от запаздывающего connectivity-события:
      // наличие сети подтверждается самим ответом сервера и его Date-header.
      // Запрос лёгкий, а 401/403/404 по-прежнему проходят обычную auth-проверку.
      await _apiService
          .getSettings()
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      try {
        // Если HTTPS/TLS ещё недоступен (например, часы сильно отстали),
        // пробуем получить реальное время через NTP и продолжаем с кэшем.
        await _attemptNtpFallback();
        // NTP не вызывает обработчик Date-header, поэтому сразу пересобираем
        // расписание на основе скорректированного времени, не дожидаясь
        // минутного playlist-tick.
        await _updateMegaPlaylist();
      } catch (ntpError) {
        debugPrint(
          '[ScheduleService] Server time check failed: $e; '
          'NTP fallback failed: $ntpError',
        );
      }
    }
  }

  /// Периодическая проверка и обновление плейлистов
  /// Форсирует свежий Date-заголовок с сервера (см. _onServerDateReceived) —
  /// используется после долгого простоя (система была в сне), когда часы
  /// устройства могли уйти в сторону, а ждать следующего планового запроса
  /// нежелательно. Без авторизации (ещё нет authCode) ничего не делает — тот
  /// же де-дуп/интернет-гейт, что и у планового тика.
  Future<void> refreshServerTime() => _checkAndUpdatePlaylists();

  /// Чистая логика де-дупа — вынесена отдельно, чтобы её можно было
  /// протестировать без реального ScheduleService (у него нет seam для
  /// подмены внутреннего ApiService, см. конструктор). sinceLast < 0 значит,
  /// что системные часы ушли НАЗАД после lastFetchedAt (реальный лог с
  /// устройства: "-10777s ago" после того, как пользователь перевёл часы
  /// на ~3ч назад) — отрицательное значение всегда < 30, так что без этой
  /// проверки де-дуп ниже пропускал бы КАЖДОЕ обновление расписания, пока
  /// реальное время не наверстает разрыв — часами тихо замороженное
  /// расписание.
  @visibleForTesting
  static bool shouldSkipPlaylistRefresh(
    DateTime? lastFetchedAt,
    DateTime now,
  ) {
    if (lastFetchedAt == null) return false;
    final sinceLast = now.difference(lastFetchedAt).inSeconds;
    return sinceLast >= 0 && sinceLast < 30;
  }

  /// Тот же класс бага, что и shouldSkipPlaylistRefresh() выше — реальный
  /// лог с устройства: "song_is_random skipped — fetched -2h ago (24h
  /// guard)" после отката часов назад. `Duration.inHours` от отрицательной
  /// разницы даёт отрицательное число, которое НЕ >= 24 — без явной
  /// проверки isNegative настройка "считалась свежей" и не перезапрашивалась
  /// столько времени, на сколько был откат часов.
  @visibleForTesting
  static bool isSongRandomStale(DateTime? lastFetchedAt, DateTime now) {
    if (lastFetchedAt == null) return true;
    final elapsed = now.difference(lastFetchedAt);
    return elapsed.isNegative || elapsed.inHours >= 24;
  }

  /// Порог, ниже которого TLS-сбой НЕ считаем поводом пугать пользователя
  /// "проверьте системные часы". Реальный сбой валидации сертификата из-за
  /// часов требует расхождения на порядки больше терпимости (обычно месяцы/
  /// годы — вне окна действия сертификата), а не единицы часов. Разница в
  /// пару часов — это почти наверняка легитимный часовой пояс устройства,
  /// отличный от пояса организации (например Бишкек UTC+6 vs Астана UTC+5),
  /// либо случайный сетевой сбой при рукопожатии, а не сломанные часы —
  /// баннер "Некорректные дата и время" в таком случае был ложным срабатыванием.
  @visibleForTesting
  static const Duration clockSkewWarningThreshold = Duration(hours: 3);

  /// true — показывать баннер "проверьте часы"; false — TLS-сбой, но
  /// известная дельта с сервером (см. _serverTimeDelta) в пределах нормы,
  /// значит дело не в часах. [serverTimeDelta] == null (ни разу не
  /// синхронизировались) — безопасный дефолт: показываем предупреждение,
  /// нет данных чтобы его исключить.
  @visibleForTesting
  static bool shouldSurfaceClockSkewWarning(Duration? serverTimeDelta) {
    if (serverTimeDelta == null) return true;
    return serverTimeDelta.abs() >= clockSkewWarningThreshold;
  }

  Future<void> _checkAndUpdatePlaylists() async {
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist check');
      return;
    }

    // Де-дуп: пропускаем тик, если плейлисты только что успешно прилетели
    // (< 30 сек назад). Чинит стартовый дубль: initialize вызывает getPlaylists,
    // и через 5 сек +5s-тик _playlistCheckTimer повторял тот же запрос.
    if (shouldSkipPlaylistRefresh(_lastPlaylistsFetchedAt, DateTime.now())) {
      final sinceLast =
          DateTime.now().difference(_lastPlaylistsFetchedAt!).inSeconds;
      debugPrint(
        '[ScheduleService] _checkAndUpdatePlaylists skipped — playlists fetched ${sinceLast}s ago',
      );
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

    // Раньше тут был отдельный getSettings()-пинг как проверка соединения и
    // токена — лишний серверный круг каждую минуту. Сам getPlaylists ниже
    // делает auth-check (checkAuth: true), а его латентность обновляет
    // _connectionIsGoodEnough внутри _fetchPlaylistsFromServer. Авто-логаут
    // по UnauthorizedException приходит из ApiService-колбэка как раньше.
    try {
      await _updatePlaylistsFromServer(_authCode!);

      // song_is_random: настройка меняется редко — проверяем не чаще раза в
      // сутки (вместо каждой минуты). Init/manual refresh трогают её отдельно.
      final songRandomStale =
          isSongRandomStale(_lastSongRandomFetchedAt, DateTime.now());
      if (_authCode != null && !songRandomStale) {
        final hoursSince = _lastSongRandomFetchedAt == null
            ? null
            : DateTime.now()
                .difference(_lastSongRandomFetchedAt!)
                .inHours;
        debugPrint(
          '[ScheduleService] song_is_random skipped — fetched ${hoursSince}h ago (24h guard)',
        );
      }
      if (_authCode != null && songRandomStale) {
        try {
          final setting = await _apiService.getSongIsRandomSetting(_authCode!);
          if (setting != null) {
            await _applySongRandomSetting(
              setting,
              source: 'periodic_check',
            );
          }
          _lastSongRandomFetchedAt = DateTime.now();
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
      _currentActivePlaylist = null;
      _megaPlaylistTracks.clear();
      _audioService.updateActivePlaylists([]);

      if (_audioService.isPlayingCommercial) {
        // ВАЖНО: см. тот же guard в _updateMegaPlaylist() (баги 61/62/63) и
        // в _updatePlaylistsFromServer (баги 6/7) — реклама может играть и
        // полностью офлайн (из локального кеша), пока этот тик срабатывает
        // каждую минуту. Не рвём её clearAllTracks()/stop().
        debugPrint(
          '[ScheduleService] (offline) Current playlist became inactive during commercial — deferring stop until commercial/track completes',
        );
        notifyListeners();
        return;
      }

      debugPrint('[ScheduleService] (offline) Current playlist became inactive, stopping');
      if (isPlaying) {
        try {
          await _audioService.fadeOut(const Duration(milliseconds: 2000));
          await _audioService.stop();
        } catch (_) {
          await _audioService.stop();
        }
      }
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
      final newPlaylists = await _fetchPlaylistsFromServer(code);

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
            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);

            if (_audioService.isPlayingCommercial) {
              // ВАЖНО: тот же guard, что и в _updateMegaPlaylist() (баги
              // 61/62/63) — реклама сейчас звучит, НЕ дёргаем
              // stop()/clearAllTracks(). clearAllTracks() стирает
              // _currentShuffledTracks, из которого CommercialPlaybackManager
              // резолвит трек для возврата к музыке после рекламы — при
              // пустом списке возврат молча не происходит. Этот путь
              // (реконсайл БЕЗ изменений с сервера, только по расписанию)
              // раньше не проверял isPlayingCommercial вообще и обрывал
              // рекламу/зависал плеер (баги 6/7 — "реклама прервалась",
              // "новый плейлист встал на паузу"). Даём треку доиграть,
              // onTrackCompleted сам остановит воспроизведение.
              debugPrint(
                '[ScheduleService] Current playlist became inactive during commercial — deferring stop until commercial/track completes',
              );
              notifyListeners();
            } else {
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
              _audioService.clearAllTracks();
              notifyListeners();
            }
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
                _triggerDownloadForEmptyActivePlaylists(active);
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
              // перед созданием нового, чтобы гарантировать чистый старт с первого трека.
              // Но если очередь уже запускает/играет трек — треки плеера НЕ трогаем:
              // clearAllTracks под идущим play() и есть зависание 29.12 (см.
              // _waitForQueueAutoStart). Ниже isPlayerActive уведёт в безопасное
              // обновление без setPlaylist.
              await _waitForQueueAutoStart();
              _megaPlaylistTracks.clear();
              final playerIdle =
                  !_audioService.playing && _audioService.currentTrack == null;
              if (playerIdle) _audioService.clearAllTracks();

              debugPrint(
                '[ScheduleService] ${playerIdle ? 'Cleared all tracks' : 'Player busy, tracks kept'}, creating fresh mega playlist from scratch',
              );

              await _createMegaPlaylist();
              _triggerDownloadForEmptyActivePlaylists(active);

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

                // _createMegaPlaylist() выше зовёт _reconcileQueue() — очередь
                // могла как раз сейчас начать auto-start. Дожидаемся его, иначе
                // setPlaylist ниже деинитит движок под ним.
                await _waitForQueueAutoStart();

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
        // ВАЖНО: Как и при обычной смене по расписанию (СЛУЧАЙ 2) — если трек
        // играет, НЕ обрываем его резким _switchToPlaylist()/stop(). Даём
        // доиграть, следующий трек естественно возьмётся из нового активного
        // плейлиста через обычный кроссфейд. Раньше здесь был безусловный
        // _switchToPlaylist() с жёстким stop() — на удалении плейлиста в
        // админке это давало тишину на время докачки нового плейлиста, затем
        // рестарт того же трека с нуля и обрыв на середине, когда новый
        // плейлист наконец становился готов.
        final isPlayingCommercial = _audioService.isPlayingCommercial;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;

        if (isPlaying && !isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Track is playing, updating mega playlist safely to let current track finish',
          );
          _currentActivePlaylist = activePlaylist;
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          await _updateMegaPlaylist();
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update to ensure next track is from active playlist',
            );
            }
        } else if (isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Commercial is playing, will update mega playlist after commercial completes',
          );
          _currentActivePlaylist = activePlaylist;
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          await _updateMegaPlaylist();
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update after commercial (next track from active playlist)',
            );
            }
        } else {
          // Плеер не играет - можно переключиться сразу
          debugPrint(
            '[ScheduleService] Player is not playing, switching to active playlist immediately',
          );
          await _switchToPlaylist(activePlaylist);
        }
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
          // ВАЖНО: НЕ вызываем clearAllTracks() здесь — реклама ещё звучит,
          // и после неё CommercialPlaybackManager резолвит трек для возврата
          // к музыке из _currentShuffledTracks (см. playCommercials() finally).
          // Если список уже пуст, возврат к музыке молча не происходит и
          // плеер зависает (баги 61/62/63). Даём треку доиграть, onTrackCompleted
          // сам остановит воспроизведение, когда обнаружит отсутствие активных
          // плейлистов.
          _currentActivePlaylist = null;
          _megaPlaylistTracks.clear();
          _audioService.updateActivePlaylists([]);
          notifyListeners();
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

  // Переключение на объединенный список активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _switchToCombinedPlaylist(List<Playlist> activePlaylists) { ... } - УДАЛЕНО

  // Обновление объединенного списка треков при изменении активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _refreshCombinedPlaylistIfNeeded() { ... } - УДАЛЕНО

  // Переключение на плейлист
  // ВАЖНО: true пока эта функция выполняется. _reconcileQueue()'s canAutoStart
  // проверяет этот флаг и не лезет с собственным play(), пока явный путь
  // переключения плейлиста уже в процессе — иначе оба пути независимо дёргают
  // forceReinit()/"Setting current track" и устраивают гонку, в которой движок
  // физически играет трек из одного вызова, а UI показывает трек из другого
  // (см. _reconcileQueue() ниже за полным объяснением; живой пример в логе —
  // "Традиции Китая" активировался по расписанию, canAutoStart сработал
  // ПАРАЛЛЕЛЬНО с уже идущим _switchToPlaylist(), оба трижды пересобирали
  // источник звука подряд).
  bool _isSwitchingPlaylist = false;

  Future<void> _switchToPlaylist(Playlist? playlist) async {
    _isSwitchingPlaylist = true;
    try {
      await _switchToPlaylistImpl(playlist);
    } finally {
      _isSwitchingPlaylist = false;
    }
  }

  Future<void> _switchToPlaylistImpl(Playlist? playlist) async {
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
        // ВАЖНО: НЕ вызываем setPlaylist() повторно здесь. _checkPlaylistReadiness()
        // выше уже вызвал его сам (мы выставили _currentActivePlaylist = playlist
        // ещё в начале этого метода, так что её внутренняя проверка
        // "_currentActivePlaylist?.id == playlist.id" всегда истинна, когда isReady
        // стал true). Второй параллельный вызов setPlaylist() на тот же плейлист
        // гонялся с ещё не завершившимся первым: forceReinit одного вызова рвал
        // _currentSource другого прямо посреди установки — play() потом молча
        // не находил источник (SoLoud-контроллер тихо не делал ничего, но
        // AudioPlayerService.play() всё равно рапортовал "Playback started").
        // Плеер застревал: воспроизведение считалось начавшимся, но из динамиков
        // ничего не звучало, и кнопка Play переставала на что-либо реагировать
        // (баги 59/65/72 — плейлист активировался по расписанию, но не заиграл).
        debugPrint(
          '[ScheduleService] Playlist ready (setPlaylist already called by _checkPlaylistReadiness)',
        );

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
        // Это нужно чтобы трек начал играть после установки нового плейлиста —
        // но только если пользователь сам не поставил паузу (иначе смена
        // активного плейлиста по расписанию будет перебивать ручную паузу).
        if (_audioService.isPausedByUser) {
          debugPrint(
            '[ScheduleService] Skipping auto-play after playlist switch — paused by user',
          );
        } else {
          debugPrint(
            '[ScheduleService] Auto-playing after playlist switch for natural flow',
          );
          await _audioService.play(
            true,
          ); // Используем быстрый режим для плавности
        }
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

            // Автоматическая смена расписания должна продолжить воспроизведение
            // после stop() предыдущего плейлиста. Ручную паузу пользователя
            // сохраняем и не снимаем.
            if (!_audioService.isPausedByUser) {
              await _audioService.play(true);
            }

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
            if (!_audioService.isPausedByUser) {
              debugPrint('[ScheduleService] Auto-playing online playlist switch');
              await _audioService.play();
            } else {
              debugPrint('[ScheduleService] Not auto-playing online playlist switch (paused by user)');
            }
          }
        }
      }
    } else {
      debugPrint('[ScheduleService] No playlist, pausing audio');
      // Системная пауза (нет плейлиста для воспроизведения) — не помечаем
      // как ручную паузу пользователя, иначе активация следующего плейлиста
      // по расписанию не запустит автоплей (баги 59/65).
      _audioService.pause(isUserAction: false);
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
    int notCachedCount = 0;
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
        }
        if (await cachedTrack.hasCover()) {
          localCoverPath = cachedTrack.coverPath;
        }
      } else {
        // Не логируем на каждый трек — с плейлистом на десятки/сотни ещё не
        // скачанных треков это была основная причина спама в логах (одна
        // строка на трек на каждый вызов этой функции, а вызывается она
        // часто из ~15 разных мест). Считаем и логируем одной строкой после
        // цикла — см. ниже.
        notCachedCount++;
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

    if (notCachedCount > 0) {
      debugPrint(
        '[ScheduleService] Playlist $playlistId: $notCachedCount/'
        '${playlist.tracks.length} tracks not yet cached',
      );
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
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel(); // Отменяем таймер проверки плейлистов
    _serverTimeSyncTimer?.cancel();
    _systemClockWatchTimer?.cancel();
    _stopMegaPlaylistUpdateTimer(); // Останавливаем таймер мега-плейлиста
    _downloadProgressController.close();
    _notificationController.close();
    _audioService.dispose();
    _connectivitySubscription?.cancel();
    _connectivityDebounceTimer?.cancel();
    super.dispose();
  }

  // Проверка авторизации
  bool get isAuthenticated => _authCode != null;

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
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel();
    _serverTimeSyncTimer?.cancel();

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

  /// Источник синхронизации времени — заголовок Date с любого успешного или
  /// неуспешного HTTP-ответа (см. ApiService.onServerDate). Раньше это был
  /// NTP/UDP-123, который на части сетей (гостевой Wi-Fi, дешёвые роутеры)
  /// молча блокируется — запрос зависал навсегда и утекал открытый сокет.
  /// HTTPS так не блокируется, а Date приходит бесплатно на каждый уже
  /// происходящий запрос (плейлисты раз в минуту и чаще).
  ///
  /// Если дельта между показаниями скакнула больше чем на 30 сек — часы
  /// устройства скорректировались (типично: ПК загрузился без сети, ОС
  /// подтянула время чуть позже) — пересчитываем расписание и размораживаем
  /// плеер, если появились активные плейлисты.
  Future<void> _restoreServerClockAnchor() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final serverMs = prefs.getInt(_serverClockUtcKey);
      final localMs = prefs.getInt(_serverClockLocalUtcKey);
      if (serverMs == null || localMs == null) return;

      final nowLocal = DateTime.now().toUtc();
      final anchorLocal = DateTime.fromMillisecondsSinceEpoch(
        localMs,
        isUtc: true,
      );
      final elapsed = nowLocal.difference(anchorLocal);
      // Если часы отстали и разница отрицательная, сохраняем последнюю
      // известную серверную точку как приблизительное время до синхронизации.
      // При нормальном ходе часов продолжаем её вперёд на elapsed.
      final estimatedServer = DateTime.fromMillisecondsSinceEpoch(
        serverMs,
        isUtc: true,
      ).add(elapsed.isNegative ? Duration.zero : elapsed);
      _serverTimeDelta = estimatedServer.difference(nowLocal);
      debugPrint(
        '[ScheduleService] Restored server clock tracker: '
        'estimated=$estimatedServer, local=$nowLocal, '
        'Δ=${_serverTimeDelta!.inSeconds}s',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Failed to restore server clock tracker: $e');
    }
  }

  void _saveServerClockAnchor(DateTime serverUtc, DateTime localUtc) {
    SharedPreferences.getInstance().then((prefs) async {
      await prefs.setInt(_serverClockUtcKey, serverUtc.millisecondsSinceEpoch);
      await prefs.setInt(_serverClockLocalUtcKey, localUtc.millisecondsSinceEpoch);
    }).catchError((e) {
      debugPrint('[ScheduleService] Failed to save server clock tracker: $e');
    });
  }

  void _onServerDateReceived(DateTime serverUtc) {
    if (_isDisposed) return;
    // Подстраховка: см. комментарий у _handleInternetRestored — успешный
    // HTTPS-ответ сам по себе доказывает, что сеть есть, даже если
    // onConnectivityChanged не сообщил об этом.
    if (!_isOnline) {
      _isOnline = true;
      _handleInternetRestored();
    }
    if (_clockSkewDetected) {
      _clockSkewDetected = false;
      notifyListeners();
    }
    final localUtc = DateTime.now().toUtc();
    final oldDelta = _serverTimeDelta;
    _serverTimeDelta = serverUtc.difference(localUtc);
    _saveServerClockAnchor(serverUtc, localUtc);

    final oldMs = oldDelta?.inMilliseconds ?? 0;
    final newMs = _serverTimeDelta!.inMilliseconds;
    final driftMs = (newMs - oldMs).abs();

    // Первый серверный Date-header тоже должен пересобрать расписание:
    // при старте из кэша локальный/сохранённый fallback мог показать, что
    // активных плейлистов нет, хотя по реальному времени они уже активны.
    if (oldDelta == null || driftMs > 30000) {
      debugPrint(
        '[ScheduleService] System clock corrected by ${driftMs ~/ 1000}s — '
        'refreshing schedule (old Δ=${oldMs ~/ 1000}s, new Δ=${newMs ~/ 1000}s)',
      );
      final now = getNowSynced();
      _currentActivePlaylist = getAllActivePlaylists(now).firstOrNull;
      // Пересобираем мега-плейлист → вызывает notifyListeners() →
      // AppProvider._onScheduleServiceChanged() разморозит плеер если
      // появились активные плейлисты.
      _updateMegaPlaylist().catchError((e) {
        debugPrint('[ScheduleService] Error refreshing schedule after clock correction: $e');
      });
    }
  }

  DateTime getNowSynced() {
    final localTime = DateTime.now();
    final localUtc = localTime.toUtc();

    // Если ещё не пришло ни одного Date-заголовка, используем TimezoneService
    if (_serverTimeDelta == null) {
      final serverTime = TimezoneService.getServerTime();
      debugPrint(
        '[ScheduleService] Using TimezoneService: local=$localTime, server=$serverTime',
      );
      return serverTime;
    }

    // Используем время, синхронизированное по заголовку Date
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

  /// Lightweight NTP fallback: query an NTP server over UDP and set
  /// `_serverTimeDelta` if successful. This is used when HTTPS Date header
  /// hasn't been observed (TLS may fail due to clock skew).
  Future<void> _attemptNtpFallback() async {
    final servers = [
      'time.google.com',
      'pool.ntp.org',
      'time.windows.com',
    ];

    for (final host in servers) {
      try {
        final address = (await InternetAddress.lookup(host)).first;
        final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        socket.readEventsEnabled = true;

        final data = Uint8List(48);
        // LI = 0 (no warning), VN = 3, Mode = 3 (client) => 0x1B
        data[0] = 0x1B;

        socket.send(data, address, 123);

        final response = await socket.firstWhere((event) => event == RawSocketEvent.read).timeout(
          const Duration(seconds: 2),
        );

        final dg = socket.receive();
        socket.close();
        if (dg == null || dg.data.length < 48) continue;

        final resp = dg.data;
        // Transmit Timestamp starts at byte 40 (seconds since 1900)
        final seconds = _bytesToUint32(resp.sublist(40, 44));
        final fraction = _bytesToUint32(resp.sublist(44, 48));

        // Convert NTP time (since 1900) to Unix epoch (since 1970)
        const ntpEpochOffset = 2208988800; // seconds between 1900 and 1970
        final millis = ((seconds - ntpEpochOffset) * 1000) + ((fraction * 1000) ~/ 0x100000000);
        final serverUtc = DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);

        final localUtc = DateTime.now().toUtc();
        _serverTimeDelta = serverUtc.difference(localUtc);
        _saveServerClockAnchor(serverUtc, localUtc);
        debugPrint('[ScheduleService] NTP fallback succeeded: serverUtc=$serverUtc, localUtc=$localUtc, Δ=${_serverTimeDelta!.inSeconds}s');
        return;
      } catch (e) {
        debugPrint('[ScheduleService] NTP server $host failed: $e');
        // try next server
      }
    }
    throw Exception('All NTP servers failed');
  }

  int _bytesToUint32(List<int> bytes) {
    final b = bytes.length >= 4 ? bytes : List<int>.filled(4, 0)..setAll(4 - bytes.length, bytes);
    return (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
  }

  /// Обработчик резкого изменения системных часов: пытаемся сначала NTP-фолбэком
  /// получить корректное время (если HTTPS/Date недоступен вследствие TLS-ошибок),
  /// затем форсируем проверку плейлистов и обновление мега-плейлиста.
  Future<void> _handleSystemClockJump(int jumpSeconds) async {
    try {
      // Попытка NTP-фолбэка — если успешен, _serverTimeDelta будет выставлен.
      await _attemptNtpFallback().catchError((e) {
        debugPrint('[ScheduleService] NTP fallback during clock jump failed: $e');
      });

      // Форсируем проверку плейлистов (запрос к серверу и возможное обновление)
      try {
        await _checkAndUpdatePlaylists();
      } catch (e) {
        debugPrint('[ScheduleService] _checkAndUpdatePlaylists failed after clock jump: $e');
      }

      // Обновляем мега-плейлист и синхронизируем аудиосервис — это заставит UI
      // перезагрузить данные (включая возможные повторные попытки загрузки обложек).
      try {
        await _updateMegaPlaylist();
        _audioService.syncCurrentTrackWithPlayer();
        notifyListeners();
      } catch (e) {
        debugPrint('[ScheduleService] Error updating mega playlist after clock jump: $e');
      }
    } catch (e) {
      debugPrint('[ScheduleService] Unexpected error handling clock jump: $e');
    }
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

    // Проверяем интернет. Connectivity может кратковременно вернуть `none`
    // сразу после старта, хотя авторизующий запрос уже успешно прошёл.
    // В этом случае делаем короткий API-пробник и не отбрасываем загрузку
    // треков только из-за запаздывающего события connectivity.
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      try {
        await _apiService.getSettings().timeout(const Duration(seconds: 5));
        _isOnline = true;
      } catch (_) {
        debugPrint('[ScheduleService] No internet connection, cannot preload');
        return;
      }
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
    //
    // Round-robin вместо "плейлист А целиком, потом Б": по одному новому
    // треку на плейлист за раунд, максимум 2 раунда (столько же треков на
    // плейлист, что и раньше). Это важно при активном лимите кэша — если
    // место кончится на середине, каждый плейлист успеет получить хотя бы
    // один трек, вместо того чтобы более поздние по списку плейлисты не
    // получили вообще ничего.
    var aborted = false;
    for (var round = 0; round < 2 && !aborted; round++) {
      var anyDownloadedThisRound = false;
      for (final playlist in sortedPlaylists) {
        if (_isDisposed || _isDownloadPaused) {
          debugPrint('[ScheduleService] Preload loop aborted (disposed=$_isDisposed, paused=$_isDownloadPaused)');
          aborted = true;
          break;
        }
        // ВАЖНО: Проверяем интернет перед каждой итерацией цикла
        if (!_isOnline && !_clockSkewDetected) {
          debugPrint(
            '[ScheduleService] Internet connection lost during preload, stopping preload',
          );
          _isDownloadPaused = true;
          _wasDownloadingWhenOffline = true;
          aborted = true;
          break; // Прерываем цикл, но продолжаем воспроизведение из кеша
        }

        if (playlist.tracks.isEmpty) {
          if (round == 0) {
            debugPrint('[ScheduleService] Skipping ${playlist.name} - no tracks');
          }
          continue;
        }

        try {
          final downloaded = await _preloadNextTrackForPlaylist(playlist);
          if (downloaded) anyDownloadedThisRound = true;
        } catch (e) {
          debugPrint('[ScheduleService] Error preloading ${playlist.name}: $e');
        }
      }
      // Никто в этом раунде ничего не скачал (лимит кэша, все плейлисты уже
      // насыщены, и т.п.) — второй раунд смысла не имеет.
      if (!anyDownloadedThisRound) break;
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

  /// Скачивает СЛЕДУЮЩИЙ недостающий трек плейлиста (не более 2 треков
  /// суммарно на плейлист — та же цель, что и в
  /// _preloadPlaylistFirstTracksForAll, но по одному треку за вызов, чтобы
  /// внешний цикл preloadAllPlaylists() мог чередовать плейлисты между
  /// собой round-robin'ом). Используется ТОЛЬКО из preloadAllPlaylists() —
  /// остальные места по-прежнему используют _preloadPlaylistFirstTracksForAll
  /// (та скачивает сразу оба трека для одного плейлиста, что и нужно при
  /// точечной активации отдельного плейлиста вне общего прохода).
  ///
  /// Возвращает true если реально скачали новый трек, false если для этого
  /// плейлиста сейчас больше нечего/некуда качать (цель достигнута, треки
  /// кончились, оффлайн, или сработал лимит кэша) — внешний цикл использует
  /// это, чтобы понять, когда прекращать раунды.
  Future<bool> _preloadNextTrackForPlaylist(Playlist playlist) async {
    if (_isDisposed || _isDownloadPaused) return false;
    if (playlist.tracks.isEmpty) return false;

    final shuffledTracks = _shuffledTracksFor(playlist);

    await _updatePlaylistDownloadProgress(playlist.id);
    final alreadyDownloaded = _playlistDownloadedCount[playlist.id] ?? 0;
    if (alreadyDownloaded >= 2) return false; // цель уже достигнута

    // Нет места по лимиту кэша — не перебираем плейлист впустую.
    if (!_cacheService.canStartNewDownload(shuffledTracks.first.id)) {
      return false;
    }

    var trackIndex = _preloadScanCursor[playlist.id] ?? 0;

    while (trackIndex < shuffledTracks.length) {
      if (_isDisposed || _isDownloadPaused) {
        _preloadScanCursor[playlist.id] = trackIndex;
        return false;
      }
      if (!_isOnline && !_clockSkewDetected) {
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        _preloadScanCursor[playlist.id] = trackIndex;
        return false;
      }

      final track = shuffledTracks[trackIndex];
      trackIndex++;

      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached && !await _cacheService.needsCoverDownload(track)) continue;

      try {
        final cachedTrack = await _cacheService.downloadSingleTrack(track);
        if (cachedTrack != null) {
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );
          final actualIndex = shuffledTracks.indexOf(track);
          if (actualIndex != -1) shuffledTracks[actualIndex] = updatedTrack;

          _preloadScanCursor[playlist.id] = trackIndex;
          await _updatePlaylistDownloadProgress(playlist.id);

          final now = getNowSynced();
          if (playlist.isActiveAt(now)) {
            _updateMegaPlaylist().catchError((e) {
              debugPrint(
                '[ScheduleService] Error updating mega playlist after preload: $e',
              );
            });
          }
          return true;
        } else {
          // Провал закачки (сеть, лимит кэша и т.п.) — пробуем следующий
          // трек в этом же вызове, не тратя отдельный раунд впустую.
          debugPrint('[ScheduleService] Failed to preload: ${track.title}');
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${track.title}: $e');
      }
    }

    _preloadScanCursor[playlist.id] = trackIndex; // дошли до конца списка
    return false;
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

    // Нет места по лимиту кэша — не перебираем плейлист впустую.
    if (!_cacheService.canStartNewDownload(shuffledTracks.first.id)) {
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

      // Проверяем, не скачан ли уже трек (и не нужно ли всё же добрать обложку)
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached && !await _cacheService.needsCoverDownload(track)) {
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
    final shuffledTracks = _shuffledTracksFor(playlist);

    // Плейлист добрал свою долю лимита кэша — новых загрузок не будет,
    // не перебираем сотни треков впустую на каждый сыгранный.
    if (shuffledTracks.isNotEmpty &&
        !_cacheService.canStartNewDownload(shuffledTracks.first.id)) {
      return;
    }

    // Находим первый нескачанный трек
    for (int i = 0; i < shuffledTracks.length; i++) {
      final track = shuffledTracks[i];

      // Проверяем, не скачан ли уже трек (и не нужно ли всё же добрать обложку)
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached && !await _cacheService.needsCoverDownload(track)) {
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

  // Удаляет трек из мега-плейлиста (например, при добавлении в черный список).
  // _megaPlaylistTracks — только для UI (счётчик/список треков).
  //
  // ВАЖНО: PlaybackQueue.banTrack() ниже — это НЕ просто дублирование.
  // Раньше комментарий здесь уверял, что бан "просто пропадёт из кэша
  // активных ID" через обычный reconcile — неверно: бан не удаляет
  // локальный аудиофайл и не обновляет _playlists немедленно (это только
  // на следующей полной синхронизации с сервером), поэтому PlaybackQueue
  // продолжал считать только что забаненный трек доступным и мог тут же
  // вернуть/забуферизировать его снова — на реальном устройстве это
  // выглядело как "TRUE CROSSFADE (blacklist): <тот же трек>" сразу после
  // его бана. banTrack() исключает трек немедленно, до следующей синхронизации.
  void removeTrackFromMegaPlaylist(int trackId) {
    final initialLength = _megaPlaylistTracks.length;
    _megaPlaylistTracks.removeWhere((track) => track.id == trackId);
    final removed = initialLength - _megaPlaylistTracks.length;

    _playbackQueue.banTrack(trackId);

    if (removed > 0) {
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
    await initializeCommercialsIfReady();

    // LRU-метка для эвикции по лимиту кэша (см. CacheService.evictLruUntilUnderLimit) —
    // fire-and-forget, не блокирует остальную логику старта трека.
    unawaited(_cacheService.markTrackPlayed(trackId));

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
          // ВАЖНО: try/catch вокруг всего цикла — раньше необработанное
          // исключение внутри _downloadFirstUndownloadedTrack() (например,
          // из isTrackCached()/needsCoverDownload() ДО их собственного
          // внутреннего try) вылетало прямо отсюда и пропускало сброс
          // _isDownloading/_currentDownloadingPlaylist ниже. Залипший
          // _isDownloading=true навсегда блокирует guard в начале этого
          // метода (isCurrentlyDownloadingThisPlaylist) — каждый следующий
          // onTrackStarted для этого плейлиста молча выходит, считая что
          // скачивание "уже идёт" — баг "тупит обновление плейлистов".
          try {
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
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error during sequential download from ${playlistToDownloadFrom.name}: $e',
            );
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
    // ВАЖНО: раньше сюда не передавался лимит пользователя, и порог был
    // defaultCacheLimitBytes — при лимите 6 ГБ снятые с расписания треки
    // практически никогда не удалялись и занимали место новых.
    final limit = CacheService.cacheLimitBytes;
    final cleanup = limit != null
        ? _cacheService.evictInactiveTracksIfOverLimit(activeTrackIds, maxBytes: limit)
        : _cacheService.evictInactiveTracksIfOverLimit(activeTrackIds);
    cleanup
        .catchError(
          (e) => debugPrint('[ScheduleService] evict error: $e'),
        );
  }
}
