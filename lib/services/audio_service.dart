import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import 'blacklist_service.dart';
import 'cache_service.dart' hide debugPrint;
import 'api_service.dart';
import '../utils/logging_config.dart';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';
import 'package:path/path.dart';
import 'audio/controllers/soloud_crossfade_controller.dart';
import 'audio/audio_service_state.dart';
import 'audio/controllers/volume_fade_controller.dart';
import 'audio/controllers/track_source_resolver.dart';
import 'audio/controllers/history_manager.dart';
import 'audio/controllers/commercial_playback_manager.dart';

class AudioPlayerService {
  /// Тот же класс бага, что и ScheduleService.shouldSkipPlaylistRefresh() /
  /// isSongRandomStale() / CommercialService.shouldFetchCommercials() — если
  /// системные часы уходят НАЗАД после eventTime, Duration становится
  /// отрицательным, и наивная проверка `elapsed < window` (или `>= window`
  /// в инвертированном виде) трактует любое отрицательное число как "ещё в
  /// окне", из-за чего гварды вроде isRecentlySeeking/isResumingRecently
  /// зависают в состоянии true навсегда — а значит детектор завершения
  /// трека перестаёт срабатывать, и плеер выглядит "зависшим" на треке.
  @visibleForTesting
  static bool isWithinRecentWindow(
    DateTime? eventTime,
    DateTime now,
    Duration window,
  ) {
    if (eventTime == null) return false;
    final elapsed = now.difference(eventTime);
    return !elapsed.isNegative && elapsed < window;
  }

  /// true, если РЕАЛЬНАЯ (декодированная SoLoud) длительность заметно
  /// короче заявленной сервером — признак обрезанного/битого файла, который
  /// прошёл мимо проверки размера при скачивании (например потому что
  /// сервер не прислал Content-Length — см. CacheService.minExpectedAudioBytes
  /// и комментарий в downloadAndCacheTrackWithCover). 10% запаса — обычные
  /// расхождения из-за VBR-кодирования или округления метаданных на
  /// сервере не должны ложно считаться обрывом.
  @visibleForTesting
  static bool isDurationSuspiciouslyShort(
    Duration actual,
    int expectedSeconds,
  ) {
    if (expectedSeconds <= 0) return false;
    final expected = Duration(seconds: expectedSeconds);
    return actual < expected * 0.9;
  }

  /// Удалять ли кешированный файл из-за короткой декодированной длительности.
  ///
  /// ВАЖНО: если при скачивании размер совпал с Content-Length
  /// ([sizeConfirmedByServer] == true), файл целый, а расхождение значит,
  /// что неверна длительность в базе (её считают по исходнику, а плееру
  /// отдают нормализованный файл). Раньше такой файл удалялся после
  /// каждого проигрывания и перекачивался — на каждой точке, бесконечно.
  @visibleForTesting
  static bool shouldDeleteForShortDuration({
    required Duration actual,
    required int expectedSeconds,
    required bool? sizeConfirmedByServer,
  }) {
    if (sizeConfirmedByServer == true) return false;
    return isDurationSuspiciouslyShort(actual, expectedSeconds);
  }

  // ── Shared state (accessed by extracted controllers) ──
  late final AudioServiceState _state;
  late final VolumeFadeController _volumeFade;
  late final TrackSourceResolver _trackResolver;
  late final PlaybackHistoryManager _historyManager;
  late final CommercialPlaybackManager _commercialManager;

  // Expose state for controllers (package-private)
  AudioServiceState get state => _state;

  // ── Local fields (will move to specific controllers in next steps) ──

  // History (→ PlaybackHistoryManager) — delegates to state
  List<int> get _playedTracksHistory => _state.playedTracksHistory;
  Map<int, Track> get _historyTrackSnapshots => _state.historyTrackSnapshots;
  int? get _historyPosition => _state.historyPosition;
  set _historyPosition(int? v) => _state.historyPosition = v;

  // ── State delegates: core audio ──
  SoLoudCrossfadeController get _audioPlayer => _state.audioPlayer;
  Playlist? get _currentPlaylist => _state.currentPlaylist;
  set _currentPlaylist(Playlist? v) => _state.currentPlaylist = v;
  List<Playlist> get _currentActivePlaylists => _state.currentActivePlaylists;
  set _currentActivePlaylists(List<Playlist> v) => _state.currentActivePlaylists = v;
  List<Track> get _currentShuffledTracks => _state.currentShuffledTracks;
  set _currentShuffledTracks(List<Track> v) => _state.currentShuffledTracks = v;
  int get _currentTrackIndex => _state.currentTrackIndex;
  set _currentTrackIndex(int v) => _state.currentTrackIndex = v;
  Map<int, String> get _localPathsCache => _state.localPathsCache;

  // ── State delegates: services ──
  CacheService? get _cacheService => _state.cacheService;
  set _cacheService(CacheService? v) => _state.cacheService = v;
  ApiService? get _apiService => _state.apiService;
  set _apiService(ApiService? v) => _state.apiService = v;
  String? get _authCode => _state.authCode;
  set _authCode(String? v) => _state.authCode = v;
  Timer? get _refreshTracksTimer => _state.refreshTracksTimer;
  set _refreshTracksTimer(Timer? v) => _state.refreshTracksTimer = v;

  // ── State delegates: commercial ──
  bool get _isPlayingCommercial => _state.isPlayingCommercial;
  set _isPlayingCommercial(bool v) => _state.isPlayingCommercial = v;
  bool get _isResumingAfterCommercial => _state.isResumingAfterCommercial;
  set _isResumingAfterCommercial(bool v) => _state.isResumingAfterCommercial = v;
  DateTime? get _resumeStartTime => _state.resumeStartTime;
  set _resumeStartTime(DateTime? v) => _state.resumeStartTime = v;
  double get _normalVolume => _state.normalVolume;
  set _normalVolume(double v) => _state.normalVolume = v;
  double? get _savedMusicVolume => _state.savedMusicVolume;
  set _savedMusicVolume(double? v) => _state.savedMusicVolume = v;

  // ── State delegates: guards ──
  bool get _isAddingToBlacklist => _state.isAddingToBlacklist;
  set _isAddingToBlacklist(bool v) => _state.isAddingToBlacklist = v;
  bool get _isRefiltering => _state.isRefiltering;
  set _isRefiltering(bool v) => _state.isRefiltering = v;
  bool get _isNavigating => _state.isNavigating;
  set _isNavigating(bool v) => _state.isNavigating = v;

  // ── State delegates: logging/tracking ──
  ProcessingState? get _lastLoggedProcessingState => _state.lastLoggedProcessingState;
  set _lastLoggedProcessingState(ProcessingState? v) => _state.lastLoggedProcessingState = v;
  bool? get _lastLoggedPlayingState => _state.lastLoggedPlayingState;
  set _lastLoggedPlayingState(bool? v) => _state.lastLoggedPlayingState = v;
  String? get _lastSentChannelStatus => _state.lastSentChannelStatus;
  set _lastSentChannelStatus(String? v) => _state.lastSentChannelStatus = v;
  StreamSubscription<bool>? get _playingStateSubscription => _state.playingStateSubscription;
  set _playingStateSubscription(StreamSubscription<bool>? v) => _state.playingStateSubscription = v;

  // ── State delegates: fade ──
  bool get _isFadingOut => _state.isFadingOut;
  set _isFadingOut(bool v) => _state.isFadingOut = v;
  bool get _isFadingIn => _state.isFadingIn;
  set _isFadingIn(bool v) => _state.isFadingIn = v;

  // ── State delegates: crossfade ──
  bool get _autoCrossfadeTriggered => _state.autoCrossfadeTriggered;
  set _autoCrossfadeTriggered(bool v) => _state.autoCrossfadeTriggered = v;
  bool get _crossfadeJustCompleted => _state.crossfadeJustCompleted;
  set _crossfadeJustCompleted(bool v) => _state.crossfadeJustCompleted = v;
  Timer? get _crossfadeGraceTimer => _state.crossfadeGraceTimer;
  set _crossfadeGraceTimer(Timer? v) => _state.crossfadeGraceTimer = v;
  Timer? get _navigationWatchdogTimer => _state.navigationWatchdogTimer;
  set _navigationWatchdogTimer(Timer? v) => _state.navigationWatchdogTimer = v;
  bool get _nextTrackPreloaded => _state.nextTrackPreloaded;
  set _nextTrackPreloaded(bool v) => _state.nextTrackPreloaded = v;
  bool get _nextTrackDownloading => _state.nextTrackDownloading;
  set _nextTrackDownloading(bool v) => _state.nextTrackDownloading = v;

  // ── Callback delegates (public API — backward compatible) ──
  Function(int)? get onTrackStarted => _state.onTrackStarted;
  set onTrackStarted(Function(int)? v) => _state.onTrackStarted = v;
  Function()? get onTrackCompleted => _state.onTrackCompleted;
  set onTrackCompleted(Function()? v) => _state.onTrackCompleted = v;
  Function()? get onTrackChanged => _state.onTrackChanged;
  set onTrackChanged(Function()? v) => _state.onTrackChanged = v;
  Function()? get onTrackSwitched => _state.onTrackSwitched;
  set onTrackSwitched(Function()? v) => _state.onTrackSwitched = v;
  Function()? get onMusicResumedAfterCommercial => _state.onMusicResumedAfterCommercial;
  set onMusicResumedAfterCommercial(Function()? v) => _state.onMusicResumedAfterCommercial = v;
  Function()? get onPlaylistChanged => _state.onPlaylistChanged;
  set onPlaylistChanged(Function()? v) => _state.onPlaylistChanged = v;
  Function()? get onPlaylistReady => _state.onPlaylistReady;
  set onPlaylistReady(Function()? v) => _state.onPlaylistReady = v;
  Function()? get onCheckActivePlaylists => _state.onCheckActivePlaylists;
  set onCheckActivePlaylists(Function()? v) => _state.onCheckActivePlaylists = v;
  Function(int)? get onGetOriginalPlaylist => _state.onGetOriginalPlaylist;
  set onGetOriginalPlaylist(Function(int)? v) => _state.onGetOriginalPlaylist = v;
  Function(int)? get onRemoveTrackFromMegaPlaylist => _state.onRemoveTrackFromMegaPlaylist;
  set onRemoveTrackFromMegaPlaylist(Function(int)? v) => _state.onRemoveTrackFromMegaPlaylist = v;
  bool Function()? get getIsOnline => _state.getIsOnline;
  set getIsOnline(bool Function()? v) => _state.getIsOnline = v;

  // ── Queue-driven selection (migration branch) ──
  Future<Track?> Function()? get onRequestNextTrack => _state.onRequestNextTrack;
  set onRequestNextTrack(Future<Track?> Function()? v) => _state.onRequestNextTrack = v;
  Track? Function()? get onRequestPreviousTrack => _state.onRequestPreviousTrack;
  set onRequestPreviousTrack(Track? Function()? v) => _state.onRequestPreviousTrack = v;
  Track? Function()? get onPeekNextTrack => _state.onPeekNextTrack;
  set onPeekNextTrack(Track? Function()? v) => _state.onPeekNextTrack = v;

  // Вспомогательный метод для условного логирования буфера
  void _logBuffer(String message) {
    LoggingConfig.logBuffer(message);
  }

  void _storeHistorySnapshot(Track track) =>
      _historyManager.storeHistorySnapshot(track);

  void _pruneHistorySnapshots() =>
      _historyManager.pruneHistorySnapshots();

  Future<Track?> _resolveHistoryTrack(int trackId) =>
      _historyManager.resolveHistoryTrack(trackId);

  Future<String?> _ensureTrackLocalFile(Track track) =>
      _trackResolver.ensureTrackLocalFile(track);

  void _logCurrentState() {
    final track = (_currentShuffledTracks.isNotEmpty && _currentTrackIndex < _currentShuffledTracks.length)
        ? _currentShuffledTracks[_currentTrackIndex]
        : null;
    debugPrint(
      '[AudioService] Playlist: ${_currentPlaylist?.name ?? "none"} | Track: ${track?.title ?? "none"} (${_currentTrackIndex + 1}/${_currentShuffledTracks.length})',
    );
  }

  // ── State delegates: playback state ──
  bool get _isSettingPlaylist => _state.isSettingPlaylist;
  set _isSettingPlaylist(bool v) => _state.isSettingPlaylist = v;
  bool get _shouldNotifyTrackStarted => _state.shouldNotifyTrackStarted;
  set _shouldNotifyTrackStarted(bool v) => _state.shouldNotifyTrackStarted = v;
  int? get _pendingTrackId => _state.pendingTrackId;
  set _pendingTrackId(int? v) => _state.pendingTrackId = v;
  bool get _isHistoryNavigation => _state.isHistoryNavigation;
  set _isHistoryNavigation(bool v) => _state.isHistoryNavigation = v;
  bool get _wasPlaying => _state.wasPlaying;
  set _wasPlaying(bool v) => _state.wasPlaying = v;
  bool get _isPausedByUser => _state.isPausedByUser;
  set _isPausedByUser(bool v) => _state.isPausedByUser = v;

  // ── State delegates: completion detection ──
  bool get _isCheckingCompletion => _state.isCheckingCompletion;
  set _isCheckingCompletion(bool v) => _state.isCheckingCompletion = v;
  Duration? get _lastPositionSnapshot => _state.lastPositionSnapshot;
  set _lastPositionSnapshot(Duration? v) => _state.lastPositionSnapshot = v;
  DateTime? get _lastPositionSnapshotTime => _state.lastPositionSnapshotTime;
  set _lastPositionSnapshotTime(DateTime? v) => _state.lastPositionSnapshotTime = v;
  Timer? get _completionGuardTimer => _state.completionGuardTimer;
  set _completionGuardTimer(Timer? v) => _state.completionGuardTimer = v;
  DateTime? get _silentFreezeStartTime => _state.silentFreezeStartTime;
  set _silentFreezeStartTime(DateTime? v) => _state.silentFreezeStartTime = v;

  // ── State delegates: seeking ──
  bool get _isSeeking => _state.isSeeking;
  set _isSeeking(bool v) => _state.isSeeking = v;
  DateTime? get _lastSeekTime => _state.lastSeekTime;
  set _lastSeekTime(DateTime? v) => _state.lastSeekTime = v;
  Timer? get _seekCompleteTimer => _state.seekCompleteTimer;
  set _seekCompleteTimer(Timer? v) => _state.seekCompleteTimer = v;

  // ── State delegates: processing state ──
  ProcessingState? get _lastProcessingState => _state.lastProcessingState;
  set _lastProcessingState(ProcessingState? v) => _state.lastProcessingState = v;
  DateTime? get _lastLoadingTransitionTime => _state.lastLoadingTransitionTime;
  set _lastLoadingTransitionTime(DateTime? v) => _state.lastLoadingTransitionTime = v;

  Future<void> _completeCurrentTrack({
    required Duration position,
    required Duration duration,
    required String reason,
  }) async {
    // ВАЖНО: Игнорируем завершение трека во время рекламы
    // Рекламные ролики не должны вызывать переключение на следующий трек
    if (_isPlayingCommercial) {
      debugPrint(
        '[AudioService] Skipping completion ($reason) - commercial in progress',
      );
      return;
    }

    // ВАЖНО: Если идёт восстановление после рекламы — проверяем, ложное ли это завершение
    if (_isResumingAfterCommercial) {
      final resumeDuration = _resumeStartTime != null
          ? DateTime.now().difference(_resumeStartTime!)
          : Duration.zero;

      if (resumeDuration.inSeconds > 30) {
        debugPrint(
          '[AudioService] Resume flag timeout (${resumeDuration.inSeconds}s), forcing reset',
        );
        _isResumingAfterCommercial = false;
        _resumeStartTime = null;
        _savedMusicVolume = null;
        // Продолжаем выполнение для переключения на следующий трек
      } else if (resumeDuration.inSeconds < 5) {
        // Ложное completion от setSource() — игнорируем
        debugPrint(
          '[AudioService] Skipping completion ($reason) - spurious event during commercial resume (${resumeDuration.inMilliseconds}ms)',
        );
        return;
      } else {
        debugPrint(
          '[AudioService] Resumed track completed ($reason), switching to next',
        );
        _isResumingAfterCommercial = false;
        _resumeStartTime = null;
        _savedMusicVolume = null;
        // Продолжаем выполнение для переключения на следующий трек
      }
    }

    if (_isCheckingCompletion) {
      debugPrint(
        '[AudioService] Skipping completion ($reason) because check already in progress',
      );
      return;
    }

    final positionMs = position.inMilliseconds;
    final durationMs = duration.inMilliseconds;
    final remainingMs = (duration - position).inMilliseconds;

    debugPrint(
      '[AudioService] ===== TRACK COMPLETION TRIGGERED ($reason) =====',
    );
    debugPrint(
      '[AudioService] Position: ${position.inSeconds}s, Duration: ${duration.inSeconds}s, Remaining: ${remainingMs}ms',
    );
    debugPrint(
      '[AudioService] Player playing: ${_audioPlayer.playing}, wasPlaying: $_wasPlaying',
    );
    debugPrint(
      '[AudioService] History position: $_historyPosition, history length: ${_playedTracksHistory.length}',
    );
    debugPrint(
      '[AudioService] Current track index: $_currentTrackIndex, total tracks: ${_currentShuffledTracks.length}',
    );

    _isCheckingCompletion = true;

    final wasPlayingBeforeCheck = _wasPlaying || _audioPlayer.playing;
    debugPrint(
      '[AudioService] wasPlayingBeforeCheck: $wasPlayingBeforeCheck (from _wasPlaying=$_wasPlaying or _audioPlayer.playing=${_audioPlayer.playing})',
    );
    _wasPlaying = wasPlayingBeforeCheck;

    await Future.delayed(const Duration(milliseconds: 100));

    final completedCallback = onTrackCompleted;
    if (completedCallback != null) {
      completedCallback();
    }

    debugPrint('[AudioService] Switching to next track (reason: $reason)');
    debugPrint(
      '[AudioService] Before next(): _wasPlaying=$_wasPlaying, _isPausedByUser=$_isPausedByUser, _historyPosition=$_historyPosition, tracks count=${_currentShuffledTracks.length}',
    );

    try {
      await next(true);
      debugPrint(
        '[AudioService] Successfully switched to next track (reason: $reason)',
      );
    } catch (e, stackTrace) {
      debugPrint('[AudioService] Error switching to next track: $e');
      debugPrint('[AudioService] Stack trace: $stackTrace');
    } finally {
      _isCheckingCompletion = false;
      _lastPositionSnapshot = null;
      _lastPositionSnapshotTime = null;
      _completionGuardTimer?.cancel();
      _completionGuardTimer = null;
    }
  }

  AudioPlayerService() {
    _state = AudioServiceState(SoLoudCrossfadeController());
    _volumeFade = VolumeFadeController(_state);
    _trackResolver = TrackSourceResolver(_state);
    _historyManager = PlaybackHistoryManager(_state, _trackResolver);
    _commercialManager = CommercialPlaybackManager(_state, _trackResolver, _volumeFade);

    // Добавляем слушатель для автоматического переключения при завершении трека
    _audioPlayer.playerStateStream.listen((playerState) async {
      final processingState = playerState.processingState;
      final isPlaying = playerState.playing;
      _lastLoggedProcessingState = processingState;
      _lastLoggedPlayingState = isPlaying;

      // Управляем foreground service на Android для предотвращения dropout на длинных треках
      if (Platform.isAndroid) {
        _updateAndroidForegroundService(isPlaying);
      }

      // PATCH /schedule/channel — даём админке знать «в эфире / на паузе».
      // Дёргаем только на смену статуса, fire-and-forget; падение запроса
      // не должно влиять на воспроизведение.
      final currentStatus = isPlaying ? 'active' : 'inactive';
      if (_lastSentChannelStatus != currentStatus &&
          _apiService != null &&
          _authCode != null &&
          _authCode!.isNotEmpty) {
        _apiService!
            .sendChannelStatus(currentStatus, _authCode!)
            .catchError((e) {
          debugPrint('[AudioService] sendChannelStatus error: $e');
        });
        _lastSentChannelStatus = currentStatus;
      }

      // ВАЖНО: Логируем все изменения состояния для отладки, особенно в офлайне
      if (processingState == ProcessingState.completed) {
        debugPrint('[AudioService] ===== PLAYER STATE: COMPLETED =====');
        debugPrint(
          '[AudioService] Player playing: ${_audioPlayer.playing}, wasPlaying: $_wasPlaying',
        );
        debugPrint(
          '[AudioService] Current track index: $_currentTrackIndex, total tracks: ${_currentShuffledTracks.length}',
        );
      }

      // Уведомляем о начале трека когда он готов к воспроизведению
      // ВАЖНО: Игнорируем уведомление во время восстановления после рекламы или во время рекламы
      if (_shouldNotifyTrackStarted &&
          !_isResumingAfterCommercial &&
          !_isPlayingCommercial &&
          processingState == ProcessingState.ready &&
          _pendingTrackId != null) {
        debugPrint(
          '[AudioService] Track is ready, notifying track started: $_pendingTrackId',
        );
        onTrackStarted?.call(_pendingTrackId!);

        // Уведомление о начале трека выполнено; отправку current_song обрабатывает ScheduleService
        // чтобы избежать дублирующих запросов к серверу.
        _shouldNotifyTrackStarted = false;
        _pendingTrackId = null;
        // ВАЖНО: Сбрасываем флаг навигации по истории после начала воспроизведения,
        // чтобы следующий трек добавлялся в историю нормально
        if (_isHistoryNavigation) {
          debugPrint(
            '[AudioService] History navigation completed, resetting flag',
          );
          _isHistoryNavigation = false;
        }
      }

      if (processingState == ProcessingState.completed) {
        // ВАЖНО: Игнорируем completion во время/после crossfade
        // Crossfade уже выполнил переключение трека; повторный next() не нужен
        if (_isNavigating || _crossfadeJustCompleted || _audioPlayer.isCrossfading) {
          debugPrint(
            '[AudioService] Ignoring completion during crossfade/navigation (isNavigating=$_isNavigating, crossfadeJustCompleted=$_crossfadeJustCompleted, isCrossfading=${_audioPlayer.isCrossfading})',
          );
          return;
        }

        // ВАЖНО: Не переключаем треки автоматически во время рекламы
        if (_isPlayingCommercial) {
          debugPrint(
            '[AudioService] Commercial in progress, ignoring completion - restoration will happen in playCommercials finally block',
          );
          return; // Выходим, не переключаем трек
        }

        // ВАЖНО: Если флаг восстановления установлен, это может быть:
        // 1. Ложное completion от setSource() (< 5 сек) → ИГНОРИРУЕМ
        // 2. Реальное завершение восстановленного трека (5-30 сек) → переключаем
        // 3. Таймаут (> 30 сек) → сбрасываем и переключаем
        if (_isResumingAfterCommercial) {
          final resumeDuration = _resumeStartTime != null
              ? DateTime.now().difference(_resumeStartTime!)
              : Duration.zero;

          if (resumeDuration.inSeconds > 30) {
            debugPrint(
              '[AudioService] Resume flag timeout (${resumeDuration.inSeconds}s), forcing reset',
            );
            _isResumingAfterCommercial = false;
            _resumeStartTime = null;
            _savedMusicVolume = null;
            // Продолжаем выполнение для переключения на следующий трек
          } else if (resumeDuration.inSeconds < 5) {
            // ВАЖНО: Ложное completion от setSource() во время восстановления
            // finally блок playCommercials ещё восстанавливает трек — не мешаем
            debugPrint(
              '[AudioService] Ignoring spurious completion during commercial resume (${resumeDuration.inMilliseconds}ms since resume start)',
            );
            return;
          } else {
            debugPrint(
              '[AudioService] Resumed track completed (${resumeDuration.inSeconds}s), switching to next track',
            );
            _isResumingAfterCommercial = false;
            _resumeStartTime = null;
            _savedMusicVolume = null;
            // Продолжаем выполнение для переключения на следующий трек
          }
        }

        debugPrint('[AudioService] Track completed');

        // ВАЖНО: Уведомляем о завершении трека перед переключением
        // Вызываем асинхронно, но не ждем завершения, чтобы не блокировать переключение
        // Особенно важно в офлайне, где скачивание не происходит
        final completedCallback = onTrackCompleted;
        if (completedCallback != null) {
          // Запускаем callback в фоне, но не ждем его завершения
          // чтобы переключение треков происходило немедленно
          completedCallback();
        }

        debugPrint('[AudioService] Switching to next track');
        try {
          // ВАЖНО: Используем try-catch чтобы переключение работало даже при свернутом приложении
          // или других ошибках, особенно в офлайне
          await next(
            true,
          ); // Используем быстрый режим для автоматического переключения
          debugPrint('[AudioService] Successfully switched to next track');
        } catch (e, stackTrace) {
          debugPrint('[AudioService] Error switching to next track: $e');
          debugPrint('[AudioService] Stack trace: $stackTrace');
          // Пытаемся переключиться еще раз через небольшую задержку
          Future.delayed(const Duration(milliseconds: 500), () async {
            try {
              debugPrint('[AudioService] Retrying track switch...');
              await next(true);
            } catch (retryError) {
              debugPrint('[AudioService] Retry failed: $retryError');
            }
          });
        }
      }
    });

    _playingStateSubscription = _audioPlayer.playingStream.listen((_) {});

    // ВАЖНО: Добавляем слушатель позиции для отслеживания завершения трека
    // Это особенно важно в офлайне, где playerStateStream может не срабатывать
    _audioPlayer.positionStream.listen((position) async {
      Duration? duration = _audioPlayer.duration;
      Track? currentTrackMetadata;
      if (_currentTrackIndex >= 0 &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        currentTrackMetadata = _currentShuffledTracks[_currentTrackIndex];
      }

      if (duration == null || duration <= Duration.zero) {
        final trackDurationSeconds = currentTrackMetadata?.duration ?? 0;
        if (trackDurationSeconds > 0) {
          duration = Duration(seconds: trackDurationSeconds);
          debugPrint(
            '[AudioService] Using fallback duration from metadata: ${duration.inMilliseconds}ms (track ID: ${currentTrackMetadata?.id})',
          );
        }
      }

      // Детектор тихого зависания вынесен сюда — до return по duration,
      // чтобы срабатывал даже когда duration не определена (крайний случай).
      if (!_audioPlayer.playing &&
          !_isPausedByUser &&
          _wasPlaying &&
          _currentShuffledTracks.isNotEmpty &&
          !_isPlayingCommercial &&
          !_isNavigating &&
          !_crossfadeJustCompleted &&
          !_audioPlayer.isCrossfading &&
          !_isCheckingCompletion) {
        _silentFreezeStartTime ??= DateTime.now();
        if (!isWithinRecentWindow(
          _silentFreezeStartTime,
          DateTime.now(),
          const Duration(seconds: 30),
        )) {
          debugPrint('[AudioService] ⚠️ Silent freeze detected (30s) — force recovering');
          _silentFreezeStartTime = null;
          _forceRecoverFromSilentFreeze();
        }
      } else {
        _silentFreezeStartTime = null;
      }

      if (duration == null || duration <= Duration.zero) {
        return;
      }
      final remaining = duration - position;
      final positionMs = position.inMilliseconds;
      final durationMs = duration.inMilliseconds;
      final remainingMs = remaining.inMilliseconds;

      // ===== ФАЗА 1: Pre-load следующего трека за ~30с до конца =====
      // Загружаем файл в SoLoud заранее, чтобы для длинных (больших) треков
      // успело отработать loadFile() до начала crossfade-окна.
      if (remainingMs <= 30000 &&
          remainingMs > 15000 &&
          durationMs > 15000 &&
          !_nextTrackPreloaded &&
          !_nextTrackDownloading &&
          !_autoCrossfadeTriggered &&
          !_isPlayingCommercial &&
          !_audioPlayer.isCrossfading &&
          _audioPlayer.playing &&
          _currentShuffledTracks.isNotEmpty) {
        _nextTrackPreloaded = true;
        debugPrint(
          '[AudioService] Pre-loading next track for crossfade (${remainingMs}ms remaining)',
        );
        _preloadNextTrackForCrossfade();
      }

      // ===== ФАЗА 2: АВТО-CROSSFADE: за ~8 секунд до конца трека =====
      // Основное окно: 4000-8500ms до конца.
      // Резервное окно: 500-4000ms — для случая когда пользователь докрутил трек
      // и позиция прыгнула мимо основного окна.
      final inMainWindow = remainingMs <= 8500 && remainingMs > 4000;
      final inFallbackWindow = remainingMs <= 4000 && remainingMs > 500;
      if ((inMainWindow || inFallbackWindow) &&
          durationMs > 15000 &&
          !_autoCrossfadeTriggered &&
          !_isPlayingCommercial &&
          !_isResumingAfterCommercial &&
          !_isSeeking &&
          !_isNavigating &&
          !_isFadingOut &&
          !_isFadingIn &&
          !_audioPlayer.isCrossfading &&
          _audioPlayer.playing &&
          _currentShuffledTracks.isNotEmpty) {
        _autoCrossfadeTriggered = true;
        debugPrint(
          '[AudioService] ===== AUTO-CROSSFADE TRIGGERED (${remainingMs}ms remaining, ${inFallbackWindow ? "fallback" : "main"} window) =====',
        );
        _triggerAutoCrossfade();
      }

      // Диагностика: если в окне crossfade но НЕ сработал — показываем причину
      if (remainingMs <= 8500 &&
          remainingMs > 4000 &&
          !_autoCrossfadeTriggered == false) {
        // Уже сработал — ОК
      } else if (remainingMs <= 8500 && remainingMs > 4000 && _autoCrossfadeTriggered) {
        // Уже запущен — ОК
      } else if (remainingMs <= 8500 && remainingMs > 4000) {
        // НЕ сработал — показываем блокирующие условия
        final blockers = <String>[];
        if (durationMs <= 15000) blockers.add('track too short (${durationMs}ms)');
        if (_isPlayingCommercial) blockers.add('playing commercial');
        if (_isResumingAfterCommercial) blockers.add('resuming after commercial');
        if (_isSeeking) blockers.add('seeking');
        if (_isNavigating) blockers.add('navigating');
        if (_isFadingOut) blockers.add('fading out');
        if (_isFadingIn) blockers.add('fading in');
        if (_audioPlayer.isCrossfading) blockers.add('already crossfading');
        if (!_audioPlayer.playing) blockers.add('not playing');
        if (_currentShuffledTracks.isEmpty) blockers.add('playlist is empty');
        if (blockers.isNotEmpty) {
          debugPrint(
            '[AudioService] CROSSFADE BLOCKED at ${remainingMs}ms: ${blockers.join(", ")}',
          );
        }
      }

      const completionWindowMs = 2000;
      
      // ВАЖНО: Для длинных треков (>10 мин) используем относительный порог
      // вместо абсолютного окна, чтобы избежать ложных срабатываний на Bluetooth
      final isLongTrack = durationMs > 600000; // > 10 минут
      final completionThresholdMs = isLongTrack
          ? (durationMs * 0.01).toInt() // 1% от длины трека
          : completionWindowMs; // 2 секунды для коротких треков
      
      // ВАЖНО: isWithinCompletionWindow всегда использует маленькое окно (2с),
      // независимо от длины трека. completionThresholdMs (большой порог для длинных треков)
      // используется только в stoppedNearEnd, чтобы не вызвать преждевременное завершение.
      final isWithinCompletionWindow =
          positionMs >= durationMs - completionWindowMs;
      
      // ВАЖНО: Проверяем stoppedNearEnd только если трек действительно остановился
      // и мы очень близко к концу (в пределах окна завершения)
      // Игнорируем эту проверку во время fade эффектов или других операций
      // Для длинных треков используем более мягкое условие (требуем, чтобы позиция была очень стабильна)
      // чтобы избежать ложных срабатываний на нестабильном Bluetooth
      final stoppedNearEnd =
          !_audioPlayer.playing &&
          !_isFadingOut &&
          !_isFadingIn &&
          !_isSeeking &&
          remainingMs <= completionThresholdMs &&
          remainingMs >= -completionThresholdMs &&
          // Для длинных треков требуем дополнительное условие: позиция должна быть очень близко к концу
          // чтобы свести к минимуму ложные срабатывания на Bluetooth
          (!isLongTrack || remainingMs <= (completionThresholdMs * 0.1).toInt());

      final now = DateTime.now();
      bool positionStalled = false;

      if (_lastPositionSnapshot != null &&
          _lastPositionSnapshotTime != null &&
          now.difference(_lastPositionSnapshotTime!).inMilliseconds >= 700) {
        final delta = (positionMs - _lastPositionSnapshot!.inMilliseconds)
            .abs();
        if (delta <= 30 && remainingMs <= completionWindowMs + 500) {
          positionStalled = true;
          debugPrint(
            '[AudioService] ⚠️ Position stall detected near end: delta=${delta}ms, remaining=${remainingMs}ms',
          );
        }
      }

      _lastPositionSnapshot = position;
      _lastPositionSnapshotTime = now;

      // ВАЖНО: Игнорируем проверку завершения во время активного перетаскивания слайдера
      // чтобы избежать ложных срабатываний и зависаний при прокрутке до конца
      final isRecentlySeeking =
          _isSeeking ||
          isWithinRecentWindow(
            _lastSeekTime,
            now,
            const Duration(milliseconds: 1000),
          );

      // ВАЖНО: Игнорируем проверку завершения во время рекламы, fade эффектов и других операций
      // Восстановление трека после рекламы происходит в finally блоке playCommercials
      // Также игнорируем проверку завершения сразу после начала восстановления (в течение 2 секунд)
      final isResumingRecently =
          _isResumingAfterCommercial &&
          isWithinRecentWindow(
            _resumeStartTime,
            DateTime.now(),
            const Duration(seconds: 2),
          );

      if (!_isCheckingCompletion &&
          !isRecentlySeeking &&
          !_isPlayingCommercial &&
          !_isFadingOut &&
          !_isFadingIn &&
          !isResumingRecently &&
          !_isNavigating &&
          !_crossfadeJustCompleted &&
          !_audioPlayer.isCrossfading &&
          positionMs >= 0 &&
          (isWithinCompletionWindow || stoppedNearEnd || positionStalled)) {
        debugPrint(
          '[AudioService] ✅ Completion condition met: position=$positionMs, duration=$durationMs, remaining=$remainingMs, stoppedNearEnd=$stoppedNearEnd, stalled=$positionStalled',
        );
        await _completeCurrentTrack(
          position: position,
          duration: duration,
          reason: positionStalled
              ? 'Position stalled near end'
              : (stoppedNearEnd
                    ? 'Player stopped near end'
                    : 'Position reached completion window'),
        );
      } else {
        if (isRecentlySeeking && remainingMs <= 1500) {
          debugPrint(
            '[AudioService] ⏸️ Skipping completion check: user is seeking (remaining=$remainingMs)',
          );
        }
        // ВАЖНО: Не запускаем completion guard timer во время активного seek
        // Для длинных треков на Bluetooth отключаем guard timer, чтобы избежать ложных срабатываний
        if (remainingMs <= completionThresholdMs && !isRecentlySeeking && !isLongTrack) {
          _completionGuardTimer ??= Timer(
            Duration(milliseconds: completionThresholdMs ~/ 2),
            () async {
              // Проверяем еще раз, что мы не в процессе seek
              if (_isSeeking ||
                  isWithinRecentWindow(
                    _lastSeekTime,
                    DateTime.now(),
                    const Duration(milliseconds: 1000),
                  )) {
                debugPrint(
                  '[AudioService] ⏸️ Completion guard timeout skipped: user is seeking',
                );
                return;
              }

              final latestPosition = _audioPlayer.position;
              final latestDuration = _audioPlayer.duration ?? Duration.zero;
              if (latestDuration <= Duration.zero) {
                return;
              }
              final latestRemaining =
                  (latestDuration - (latestPosition ?? Duration.zero)).inMilliseconds;
              if (latestRemaining <= completionThresholdMs &&
                  !_isCheckingCompletion &&
                  !_isPlayingCommercial &&
                  !_isResumingAfterCommercial &&
                  !_isNavigating &&
                  !_crossfadeJustCompleted &&
                  !_audioPlayer.isCrossfading) {
                debugPrint(
                  '[AudioService] ⚠️ Completion guard timeout triggered (remaining=${latestRemaining}ms)',
                );
                await _completeCurrentTrack(
                  position: latestPosition ?? Duration.zero,
                  duration: latestDuration,
                  reason: 'Completion guard timeout',
                );
              } else {
                _completionGuardTimer?.cancel();
                _completionGuardTimer = null;
              }
            },
          );
        } else {
          // Отменяем таймер если пользователь начал seek
          if (isRecentlySeeking) {
            _completionGuardTimer?.cancel();
            _completionGuardTimer = null;
          }
        }
      }

      if (!_audioPlayer.playing && !_isCheckingCompletion) {
        _lastPositionSnapshot = null;
        _lastPositionSnapshotTime = null;
      }
    });

    // Добавляем слушатель для обработки ошибок воспроизведения
    _audioPlayer.playbackEventStream.listen(
      (event) {
        // Просто слушаем события, без действий
      },
      onError: (Object e, StackTrace st) async {
        debugPrint('[AudioService] ===== PLAYBACK ERROR =====');
        debugPrint('[AudioService] Error: $e');
        debugPrint('[AudioService] ========================');

        // ВАЖНО: Реклама — всегда локальные файлы, никогда не стримится
        // (resolveLocalCommercialSource), поэтому "сетевая ошибка" во время
        // рекламы почти наверняка протухшее событие от НЕСВЯЗАННОЙ фоновой
        // операции (докачка/стрим следующего музыкального трека), всплывшее
        // не вовремя через общий playbackEventStream. Каждый другой
        // авто-переход в этом файле проверяет _isPlayingCommercial — здесь
        // этой проверки не было, и next() ниже безусловно рвал рекламный
        // блок (next() сбрасывает _isPlayingCommercial и запускает музыку)
        // прямо посреди рекламы — баг "второй ролик не запустился, вместо
        // него началась музыка, третий ролик вообще не прозвучал".
        if (_isPlayingCommercial) {
          debugPrint(
            '[AudioService] Ignoring playback error during commercial (likely a stale event from an unrelated stream)',
          );
          return;
        }

        // Проверяем, это ошибка сети?
        final errorString = e.toString().toLowerCase();
        final isNetworkError =
            errorString.contains('unknownhostexception') ||
            errorString.contains('no network') ||
            errorString.contains('socketexception') ||
            errorString.contains('connection');

        if (isNetworkError) {
          debugPrint('[AudioService] Network error detected during playback');

          // Проверяем наличие интернета
          final connectivity = await Connectivity().checkConnectivity();
          if (connectivity.contains(ConnectivityResult.none)) {
            debugPrint(
              '[AudioService] No internet, switching to next track (will try local files)',
            );

            // Останавливаем текущее воспроизведение. ВАЖНО: это системная,
            // не пользовательская пауза — isUserAction: false, иначе
            // _isPausedByUser залипает в true и следующая активация
            // плейлиста по расписанию молча не запускает автоплей (тот же
            // класс бага, что уже чинили для 59/65 — здесь этот вызов
            // пропустили).
            await pause(isUserAction: false);

            // Переключаемся на следующий трек (который будет искать локальный файл)
            if (_currentShuffledTracks.length > 1) {
              await next();
              // Пробуем воспроизвести следующий трек
              await play();
            } else {
              debugPrint('[AudioService] No more tracks available');
            }
            return;
          }
        }

        // Для других ошибок пытаемся перезагрузить текущий трек
        if (_currentShuffledTracks.isNotEmpty &&
            _currentTrackIndex < _currentShuffledTracks.length) {
          final wasPlaying = _audioPlayer.playing;
          debugPrint('[AudioService] Attempting to reload current track');

          // Перезагружаем текущий трек
          await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
          if (wasPlaying) {
            await play();
          }
        }
      },
    );
  }

  // Установка сервиса кеша
  void setCacheService(CacheService cacheService) {
    _cacheService = cacheService;
  }

  // Установка API сервиса
  void setApiService(ApiService apiService) {
    _apiService = apiService;
  }

  // Установка кода авторизации
  void setAuthCode(String authCode) {
    _authCode = authCode;
    debugPrint('[AudioService] AuthCode set: ${authCode.substring(0, 3)}***');
  }

  // Плавное переключение плейлиста с fade эффектами
  Future<void> switchPlaylistSmoothly(
    Playlist playlist, {
    bool isInitialization = false,
    bool useExistingShuffle = false,
  }) async {
    debugPrint('[AudioService] ===== SMOOTH PLAYLIST SWITCH =====');
    debugPrint('[AudioService] Switching to: ${playlist.name}');

    // Предотвращаем двойной вызов
    if (_isSettingPlaylist) {
      debugPrint('[AudioService] setPlaylist already in progress, skipping');
      return;
    }

    _isSettingPlaylist = true;

    try {
      // Если плеер играет, делаем fade-out
      if (_audioPlayer.playing) {
        debugPrint('[AudioService] Player is playing, performing fade-out');
        await _fadeOut(const Duration(milliseconds: 800));
      }

      // Останавливаем текущий трек
      await _audioPlayer.stop();
      debugPrint('[AudioService] Stopped current track after fade-out');

      // Устанавливаем новый плейлист (внутренний метод без проверки _isSettingPlaylist)
      await _setPlaylistInternal(
        playlist,
        isInitialization: isInitialization,
        useExistingShuffle: useExistingShuffle,
      );

      // Если это не инициализация, запускаем воспроизведение с fade-in
      if (!isInitialization) {
        debugPrint('[AudioService] Starting playback with fade-in');
        await playWithFadeIn();
      }

      debugPrint('[AudioService] ===== SMOOTH SWITCH COMPLETED =====');
    } catch (e) {
      debugPrint('[AudioService] Error during smooth switch: $e');
    } finally {
      _isSettingPlaylist = false;
    }
  }

  // Внутренний метод установки плейлиста (без проверки _isSettingPlaylist)
  Future<void> _setPlaylistInternal(
    Playlist playlist, {
    bool isInitialization = false,
    bool useExistingShuffle = false,
  }) async {
    debugPrint('[AudioService] Setting playlist: ${playlist.name}');

    // КРИТИЧЕСКИ ВАЖНО: Останавливаем текущий трек СРАЗУ
    try {
      // forceReinit вместо pause()+stop(): сбрасывает хэндлы ДО того как
      // WASAPI-поток успеет прочитать из освобождённой памяти. Именно stale-
      // указатели на уже freed AudioSource вызывают шум после быстрой смены
      // источников (disposeSource → loadFile при живом miniaudio-буфере).
      //
      // На первом setPlaylist() за жизнь процесса движок ещё ни разу не
      // инициализирован — деинитить нечего, а сам вызов forceReinit() всё
      // равно синхронно блокирует платформенный поток (тот же поток, что
      // держит цикл сообщений Win32) на самом раннем и хрупком этапе жизни
      // окна. Именно это совпадение по времени — подозреваемая причина
      // зависания кадра на офлайн-рестарте с тёплым кэшем. Пропускаем
      // вызов, если реально нечего сбрасывать.
      if (_audioPlayer.isInitialized) {
        _audioPlayer.forceReinit();
      } else {
        debugPrint('[AudioService] Engine not yet initialized — skipping forceReinit (nothing to reset)');
      }
      debugPrint('[AudioService] Stopped current track for playlist switch');
    } catch (e) {
      debugPrint('[AudioService] Error stopping current track: $e');
    }

    // КРИТИЧЕСКИ ВАЖНО: Очищаем ВСЁ состояние СРАЗУ и СИНХРОННО
    // чтобы UI не мог получить старые треки
    _currentShuffledTracks = []; // Очищаем сначала
    _currentTrackIndex = 0;
    _currentPlaylist = playlist; // Устанавливаем текущий плейлист
    _currentActivePlaylists = [
      playlist,
    ]; // Устанавливаем как единственный активный плейлист
    _localPathsCache.clear(); // Полностью очищаем кеш путей

    // Очищаем историю проигранных треков при смене плейлиста
    _playedTracksHistory.clear();
    _historyPosition = null;

    // ВАЖНО: Сбрасываем флаг рекламы при переключении плейлиста
    _isPlayingCommercial = false;

    // Сбрасываем флаги уведомления
    _shouldNotifyTrackStarted = false;
    _pendingTrackId = null;

    // Уведомляем UI об изменении состояния рекламы
    onTrackChanged?.call();

    // Останавливаем текущее воспроизведение
    try {
      await _audioPlayer.stop();
    } catch (e) {
      debugPrint('[AudioService] Error stopping player: $e');
    }

    // Плейлист уже установлен выше, просто логируем
    debugPrint(
      '[AudioService] ✅ Current playlist set to: ${_currentPlaylist!.name}',
    );

    // Обновляем локальные пути для треков
    await _updateLocalPaths();

    // ФИЛЬТРУЕМ: Берем только скачанные треки для воспроизведения
    await _filterDownloadedTracks();

    // Перемешиваем только если не используем существующее перемешивание
    if (!useExistingShuffle) {
      _shuffleTracks();
    } else {
      debugPrint('[AudioService] Using existing shuffle from ScheduleService');
      // ВАЖНО: Обновляем _currentShuffledTracks после фильтрации
      _currentShuffledTracks = _currentPlaylist?.tracks ?? [];
      debugPrint(
        '[AudioService] Updated shuffled tracks after filtering: ${_currentShuffledTracks.length} tracks',
      );
    }

    // Устанавливаем первый трек.
    // Queue-driven (migration): первый трек берём у очереди (она ведёт зеркало).
    if (onRequestNextTrack != null) {
      final first = await onRequestNextTrack!.call();
      if (first != null) {
        debugPrint('[AudioService] Setting first track from queue: ${first.title}');
        _setMirrorFromQueue(first);
        await _setCurrentTrack(0, 0, isInitialization, true, false);
        try {
          await _audioPlayer.seek(Duration.zero);
        } catch (e) {
          debugPrint('[AudioService] Error resetting track position: $e');
        }
      } else {
        debugPrint('[AudioService] Queue empty — no track to start');
      }
    } else if (_currentShuffledTracks.isNotEmpty) {
      debugPrint('[AudioService] Setting first track of new playlist');
      // При инициализации не уведомляем о начале трека, чтобы не показывать предыдущий трек
      await _setCurrentTrack(0, 0, isInitialization, true, false);

      // ВАЖНО: Принудительно сбрасываем позицию трека на начало, чтобы гарантировать старт с нуля
      try {
        await _audioPlayer.seek(Duration.zero);
      } catch (e) {
        debugPrint('[AudioService] Error resetting track position: $e');
      }
    } else {
      debugPrint('[AudioService] No tracks available for new playlist');
    }

    if (_currentShuffledTracks.isNotEmpty) {
      onPlaylistReady?.call();
    }

    debugPrint(
      '[AudioService] Playlist "${playlist.name}" set successfully with ${_currentShuffledTracks.length} tracks',
    );
    _logCurrentState();

    // Запускаем периодическую проверку новых скачанных треков
    _startRefreshTracksTimer();
  }

  // Публичный метод установки плейлиста (использует плавное переключение)
  Future<void> setPlaylist(
    Playlist playlist, {
    bool isInitialization = false,
    bool useExistingShuffle = false,
  }) async {
    // Всегда используем прямое переключение без fade эффектов
    await _setPlaylistInternal(
      playlist,
      isInitialization: isInitialization,
      useExistingShuffle: useExistingShuffle,
    );
  }

  // Установка уже перемешанных треков из ScheduleService (с сохранением текущего playing)
  /// Migration: зеркалирует состояние очереди в массив. Текущий трек — индекс 0,
  /// следующий (для preload) — индекс 1. Остальной код читает массив как раньше.
  void _setMirrorFromQueue(Track current) {
    final next = onPeekNextTrack?.call();
    _currentShuffledTracks =
        (next != null && next.id != current.id) ? [current, next] : [current];
    _currentTrackIndex = 0;
  }

  void setShuffledTracks(List<Track> shuffledTracks) {
    // Migration: когда очередь управляет выбором, она же ведёт зеркало массива —
    // игнорируем внешние push'и из ScheduleService, чтобы не перезатереть его.
    if (onRequestNextTrack != null) return;
    if (_isSettingPlaylist) {
      debugPrint(
        '[AudioService] setPlaylist in progress, skipping setShuffledTracks',
      );
      return;
    }

    // Если новый список пуст — больше нет активных плейлистов.
    // Не сохраняем текущий трек как «временный» — это даёт список из 1 трека,
    // который потом зацикливается и зависает.
    if (shuffledTracks.isEmpty) {
      debugPrint(
        '[AudioService] setShuffledTracks called with empty list — no active playlists. Stopping and clearing.',
      );
      _currentShuffledTracks = [];
      _audioPlayer.stop();
      _wasPlaying = false;
      return;
    }

    // ВАЖНО: Не обновляем треки во время воспроизведения, чтобы не прервать пользователя
    // Если плеер уже играет, пропускаем обновление или делаем его безопасно
    if (_audioPlayer.playing || _wasPlaying) {
      // Во время навигации/кроссфейда пропускаем весь update целиком.
      // Если обновить _currentShuffledTracks пока _isNavigating=true, индекс не
      // синхронизируется (sync пропускается ниже) — индекс начинает «гулять»
      // по новому списку. За 3 дня это приводит к непредсказуемому поведению.
      // Следующий тик таймера (1 мин) применит обновление после завершения навигации.
      if (_isNavigating) {
        debugPrint('[AudioService] Skipping setShuffledTracks during navigation — will apply on next timer tick');
        return;
      }

      debugPrint(
        '[AudioService] Player is playing, updating tracks list safely without interrupting playback',
      );

      // ВАЖНО: Сохраняем ТОЛЬКО текущий играющий трек, если он не найден в новом плейлисте
      // Это нужно, чтобы текущий трек доиграл до конца, но следующий трек будет из нового активного плейлиста
      final newTrackIds = shuffledTracks.map((t) => t.id).toSet();
      final temporaryTracks = <Track>[];

      // ВАЖНО: Сохраняем только текущий играющий трек, если он не в новом плейлисте
      // Это предотвращает добавление всех треков из неактивного плейлиста
      final currentTrack =
          _currentTrackIndex >= 0 &&
              _currentTrackIndex < _currentShuffledTracks.length
          ? _currentShuffledTracks[_currentTrackIndex]
          : null;

      if (currentTrack != null && !newTrackIds.contains(currentTrack.id)) {
        // Проверяем, что текущий трек действительно в кеше
        final localPath = _getLocalPathForTrack(currentTrack);
        if (localPath != null) {
          final file = File(localPath);
          if (file.existsSync()) {
            // Сохраняем только текущий трек как временный, чтобы он доиграл до конца
            temporaryTracks.add(currentTrack);
            debugPrint(
              '[AudioService] Preserving ONLY current playing track from inactive playlist: ${currentTrack.title} (ID: ${currentTrack.id})',
            );
            debugPrint(
              '[AudioService] Next track will be from new active playlist, not from inactive playlist',
            );
          }
        }
      }

      // Строим новый список треков: сначала новые треки из активных плейлистов, затем текущий трек (если есть)
      final updatedTracks = List<Track>.from(shuffledTracks);
      if (temporaryTracks.isNotEmpty) {
        // Добавляем текущий трек в начало, чтобы он доиграл, но следующий будет из нового плейлиста
        updatedTracks.insertAll(0, temporaryTracks);
      }

      // Если итоговый список содержит только 1 трек — новый плейлист ещё не скачан.
      // Не заменяем старый список: это защищает от зависания «1 трек → wrap-around → стоп».
      if (updatedTracks.length <= 1) {
        debugPrint(
          '[AudioService] Skipping setShuffledTracks: result would be ≤1 track (new playlist not downloaded yet). Keeping existing ${_currentShuffledTracks.length} tracks.',
        );
        return;
      }

      _currentShuffledTracks = updatedTracks;

      // Прогреваем _localPathsCache для треков которых там нет.
      // setShuffledTracks приходит из ScheduleService с Track-объектами у которых
      // localPath=null — без этого crossfade-preload не находит файл в кеше
      // и падает на URL-fallback (→ стрим → шум через ~55 с).
      if (_cacheService != null) {
        for (final t in updatedTracks) {
          if (!_localPathsCache.containsKey(t.id) &&
              (t.localPath == null || t.localPath!.isEmpty)) {
            _cacheService!.getTrackLocalPath(t.id).then((p) {
              if (p != null) _localPathsCache[t.id] = p;
            });
          }
        }
      }

      // Синхронизируем индекс: _isNavigating=false гарантирован проверкой выше.
      final sourceUri = _audioPlayer.currentSourceUri;
      final normalizedPlaying = sourceUri != null && sourceUri.isNotEmpty
          ? _normalizePath(sourceUri)
          : null;

      bool indexSynced = false;
      if (normalizedPlaying != null) {
        debugPrint('[AudioService] Syncing index: playing path = $normalizedPlaying');

        for (int i = 0; i < _currentShuffledTracks.length; i++) {
          final localPath = _getLocalPathForTrack(_currentShuffledTracks[i]);
          if (localPath != null) {
            final normalizedTrack = _normalizePath(localPath);
            if (normalizedPlaying == normalizedTrack) {
              _currentTrackIndex = i;
              indexSynced = true;
              debugPrint(
                '[AudioService] SYNC MATCH: index=$i, track=${_currentShuffledTracks[i].title} (ID: ${_currentShuffledTracks[i].id})',
              );
              break;
            }
          }
        }
      }

      // Если индекс не синхронизирован и текущий индекс невалидный, ищем по текущему треку
      if (!indexSynced && _currentShuffledTracks.isNotEmpty) {
        final currentTrack =
            _currentTrackIndex < _currentShuffledTracks.length &&
                _currentTrackIndex >= 0
            ? _currentShuffledTracks[_currentTrackIndex]
            : null;

        if (currentTrack == null ||
            (_currentTrackIndex >= _currentShuffledTracks.length ||
                _currentTrackIndex < 0)) {
          // Текущий индекс невалидный - ищем трек по URI или сбрасываем на 0
          if (normalizedPlaying != null) {
            for (int i = 0; i < _currentShuffledTracks.length; i++) {
              final localPath = _getLocalPathForTrack(
                _currentShuffledTracks[i],
              );
              if (localPath != null &&
                  normalizedPlaying == _normalizePath(localPath)) {
                _currentTrackIndex = i;
                indexSynced = true;
                debugPrint(
                  '[AudioService] SYNC: Correcting _currentTrackIndex to $i to match current playing source',
                );
                break;
              }
            }
          }

          // Если все еще не синхронизирован, проверяем границы и исправляем
          if (!indexSynced) {
            if (_currentTrackIndex >= _currentShuffledTracks.length) {
              _currentTrackIndex = _currentShuffledTracks.length - 1;
              debugPrint(
                '[AudioService] SYNC: Index out of bounds, corrected to ${_currentShuffledTracks.length - 1}',
              );
            } else if (_currentTrackIndex < 0) {
              _currentTrackIndex = 0;
              debugPrint('[AudioService] SYNC: Index negative, corrected to 0');
            }
          }
        }
      }

      debugPrint(
        '[AudioService] Final synced index: $_currentTrackIndex/${_currentShuffledTracks.length}',
      );

      // Если источник не загружен, но воспроизведение должно было идти —
      // первый трек только что докачался в фоне, запускаем немедленно.
      if (_wasPlaying &&
          (_audioPlayer.currentSourceUri == null ||
              _audioPlayer.currentSourceUri!.isEmpty) &&
          _currentShuffledTracks.isNotEmpty) {
        debugPrint(
          '[AudioService] No source loaded but wasPlaying=true — recovering playback immediately',
        );
        unawaited(
          _setCurrentTrack(_currentTrackIndex, 0, false, true, false),
        );
      }
      return;
    }

    // ВАЖНО: Сохраняем временно добавленные треки из кеша, которые не находятся в новом плейлисте
    // Эти треки были добавлены при переключении назад в офлайне
    final newTrackIds = shuffledTracks.map((t) => t.id).toSet();
    final temporaryTracks = <Track>[];

    // Ищем треки, которые есть в текущем плейлисте, но не в новом
    // Это могут быть временно добавленные треки из кеша
    for (final track in _currentShuffledTracks) {
      if (!newTrackIds.contains(track.id)) {
        // Проверяем, что трек действительно в кеше (временно добавленный)
        final localPath = _getLocalPathForTrack(track);
        if (localPath != null) {
          final file = File(localPath);
          if (file.existsSync()) {
            // Это временно добавленный трек из кеша - сохраняем его
            temporaryTracks.add(track);
            debugPrint(
              '[AudioService] Preserving temporary track from cache: ${track.title} (ID: ${track.id})',
            );
          }
        }
      }
    }

    // ВАЖНО: Сохраняем текущий играющий трек ДО обновления списка
    // чтобы можно было его сохранить, если он не найден в новом списке
    Track? currentPlayingTrack;
    Uri? playingUri;
    try {
      final sourceUri = _audioPlayer.currentSourceUri;
      if (sourceUri != null) {
        playingUri = Uri.parse(sourceUri);
      }
    } catch (_) {}

    // Находим текущий играющий трек в старом списке по URI
    if (playingUri != null && (_audioPlayer.playing || _wasPlaying)) {
      final playingPath = playingUri.toString();
      for (final track in _currentShuffledTracks) {
        final path = _getLocalPathForTrack(track);
        if (path != null) {
          final trackUri = Uri.file(path).toString();
          if (trackUri == playingPath || path == playingPath) {
            currentPlayingTrack = track;
            debugPrint(
              '[AudioService] Found currently playing track: ${track.title} (ID: ${track.id})',
            );
            break;
          }
        }
      }
    }

    // Обновляем список треков, добавляя временные треки
    _currentShuffledTracks = List<Track>.from(shuffledTracks);
    _currentShuffledTracks.addAll(temporaryTracks);

    debugPrint(
      '[AudioService] Updated tracks list: ${shuffledTracks.length} from mega playlist + ${temporaryTracks.length} temporary from cache = ${_currentShuffledTracks.length} total',
    );

    // СТРОГАЯ синхронизация: находим реально играющий трек по пути файла
    int newIndex = _currentTrackIndex;
    bool found = false;

    // ВАЖНО: Сначала пытаемся найти текущий играющий трек по URI
    if (playingUri != null) {
      final playingPath = playingUri.toString();
      debugPrint('[AudioService] Syncing: playingUri=$playingPath');

      for (int i = 0; i < _currentShuffledTracks.length; i++) {
        final t = _currentShuffledTracks[i];
        final path = _getLocalPathForTrack(t);
        if (path != null) {
          final trackUri = Uri.file(path).toString();
          // Сравниваем нормализованные пути (без чувствительности к регистру и слешам)
          if (trackUri.toLowerCase() == playingPath.toLowerCase() ||
              path.toLowerCase() == playingPath.toLowerCase()) {
            newIndex = i;
            found = true;
            debugPrint(
              '[AudioService] SYNC FOUND: index=$i, track=${t.title} (ID: ${t.id})',
            );
            break;
          }
        }
      }
    }

    // Fallback: URI-сравнение не сработало — ищем по track ID (надёжнее при разном регистре путей)
    if (!found && currentPlayingTrack != null) {
      final idIndex = _currentShuffledTracks.indexWhere(
        (t) => t.id == currentPlayingTrack!.id,
      );
      if (idIndex >= 0) {
        newIndex = idIndex;
        found = true;
        debugPrint(
          '[AudioService] SYNC by ID: index=$idIndex, track=${currentPlayingTrack.title} (ID: ${currentPlayingTrack.id})',
        );
      } else {
        // Трек не входит в новый список — сохраняем в начале чтобы UI не терял его
        debugPrint(
          '[AudioService] Track ${currentPlayingTrack.title} (ID: ${currentPlayingTrack.id}) not in new playlist, preserving at index 0',
        );
        _currentShuffledTracks.insert(0, currentPlayingTrack);
        newIndex = 0;
        found = true;
      }
    } else if (!found) {
      debugPrint(
        '[AudioService] WARNING: Could not sync playing track in new list, keeping index $_currentTrackIndex',
      );
    }

    // Страховка от выхода за границы
    if (newIndex >= _currentShuffledTracks.length &&
        _currentShuffledTracks.isNotEmpty) {
      newIndex = _currentShuffledTracks.length - 1;
      debugPrint('[AudioService] Corrected index to last track: $newIndex');
    } else if (newIndex < 0 && _currentShuffledTracks.isNotEmpty) {
      newIndex = 0;
      debugPrint('[AudioService] Corrected index to first track: $newIndex');
    }

    final trackAtNewIndex = newIndex < _currentShuffledTracks.length
        ? _currentShuffledTracks[newIndex]
        : null;
    debugPrint(
      '[AudioService] Final index: $newIndex, track: ${trackAtNewIndex?.title ?? "N/A"} (ID: ${trackAtNewIndex?.id ?? "N/A"})',
    );
    _currentTrackIndex = newIndex;

    // Дополнительная проверка: синхронизируем еще раз после обновления
    syncCurrentTrackWithPlayer();
  }

  // Обновление локальных путей для треков
  Future<void> _updateLocalPaths() => _trackResolver.updateLocalPaths();

  String? _getLocalPathForTrack(Track track) =>
      _trackResolver.getLocalPathForTrack(track);

  Future<void> _filterDownloadedTracks() =>
      _trackResolver.filterDownloadedTracks();

  Future<void> refreshDownloadedTracks() async {
    await _trackResolver.refreshDownloadedTracks(
      syncWithPlayer: syncCurrentTrackWithPlayer,
    );
    // После добавления новых треков: если источник не загружен но плеер должен играть,
    // восстанавливаем воспроизведение немедленно.
    if (_wasPlaying &&
        (_audioPlayer.currentSourceUri == null ||
            _audioPlayer.currentSourceUri!.isEmpty) &&
        _currentShuffledTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] refreshDownloadedTracks: no source but wasPlaying=true — recovering',
      );
      await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
    }
  }

  // Запуск таймера для обновления скачанных треков
  void _startRefreshTracksTimer() {
    // Отменяем предыдущий таймер если он есть
    _refreshTracksTimer?.cancel();

    // Запускаем новый таймер каждые 10 минут
    _refreshTracksTimer = Timer.periodic(const Duration(minutes: 10), (
      timer,
    ) async {
      if (_currentPlaylist != null) {
        // Проверяем интернет перед обновлением.
        // ВАЖНО: берём состояние сети ScheduleService (getIsOnline), а не сырой
        // Connectivity: на мини-ПК он стабильно отдавал "нет сети" при рабочем
        // интернете — лог 28.12, "Нет интернета, пропускаем обновление треков"
        // каждые 10 минут весь день, обновление треков не выполнялось ни разу.
        final online = getIsOnline != null ? getIsOnline!() : await _isOnline();
        if (online) {
          await refreshDownloadedTracks();
        } else {
          debugPrint(
            '[AudioService] Нет интернета, пропускаем обновление треков',
          );
        }
      }
    });

    debugPrint(
      '[AudioService] Запущен таймер обновления скачанных треков (каждые 10 мин)',
    );
  }

  // Остановка таймера обновления треков
  void _stopRefreshTracksTimer() {
    _refreshTracksTimer?.cancel();
    _refreshTracksTimer = null;
    debugPrint('[AudioService] Остановлен таймер обновления скачанных треков');
  }

  // Проверка интернета (как раньше)
  Future<bool> _isOnline() async {
    final connectivity = await Connectivity().checkConnectivity();
    return !connectivity.contains(ConnectivityResult.none);
  }

  /// Бросает [BlacklistOfflineException], если устройство офлайн.
  ///
  /// ВАЖНО: Предпочитаем [getIsOnline] — дебаунсированное (2с) состояние
  /// сети из ScheduleService, которое специально сглаживает флап интернета
  /// при восстановлении соединения. Сырой Connectivity().checkConnectivity()
  /// (fallback, если колбэк не подключён — например в тестах) может на
  /// секунду отдать false-negative прямо в момент флапа, из-за чего кнопка
  /// чёрного списка говорила "нет интернета", хотя соединение уже
  /// восстановилось (баг 79). Ошибка самой проверки не блокирует операцию —
  /// решить это должен реальный сетевой запрос ниже (и упасть со своей
  /// ошибкой при таймауте).
  Future<void> _throwIfOfflineForBlacklist() async {
    try {
      final online = getIsOnline != null
          ? getIsOnline!()
          : await _isOnline();
      if (!online) {
        throw BlacklistOfflineException(
          'Для работы чёрного списка требуется интернет',
        );
      }
    } on BlacklistOfflineException {
      rethrow;
    } catch (e) {
      debugPrint('[AudioService] Connectivity check failed, proceeding anyway: $e');
    }
  }

  // ── Blacklist rate limit (anti-abuse) ──
  // Заменяет старый порог "минимум 15 треков должно остаться в мега-плейлисте":
  // тот блокировал ЧС насмерть при маленьком пуле и никак не мешал банить
  // весь плейлист по одному треку, пока в нём оставалось >15. Вместо этого —
  // не больше [_blacklistMaxPerHour] банов за скользящий час, чтобы плейлист
  // не выбивало целиком случайным/импульсивным множественным нажатием.
  static const int _blacklistMaxPerHour = 10;
  static const Duration _blacklistRateLimitWindow = Duration(hours: 1);

  void _purgeOldBlacklistTimestamps() {
    final cutoff = DateTime.now().subtract(_blacklistRateLimitWindow);
    _state.recentBlacklistTimestamps.removeWhere((t) => t.isBefore(cutoff));
  }

  /// true, если лимит банов за последний час исчерпан.
  bool get isBlacklistRateLimited {
    _purgeOldBlacklistTimestamps();
    return _state.recentBlacklistTimestamps.length >= _blacklistMaxPerHour;
  }

  /// Когда лимит освободится (старейшая метка + час), или null если не лимитировано.
  DateTime? get blacklistRateLimitResetAt {
    _purgeOldBlacklistTimestamps();
    if (_state.recentBlacklistTimestamps.length < _blacklistMaxPerHour) {
      return null;
    }
    return _state.recentBlacklistTimestamps.first.add(_blacklistRateLimitWindow);
  }

  Future<void> _throwIfBlacklistRateLimited() async {
    _purgeOldBlacklistTimestamps();
    if (_state.recentBlacklistTimestamps.length >= _blacklistMaxPerHour) {
      final resetAt =
          _state.recentBlacklistTimestamps.first.add(_blacklistRateLimitWindow);
      final minutesLeft =
          (resetAt.difference(DateTime.now()).inSeconds / 60).ceil().clamp(1, 60);
      throw BlacklistLimitExceededException(
        'Лимит: не больше $_blacklistMaxPerHour треков в час. Попробуйте через $minutesLeft мин.',
        resetAt,
      );
    }
  }

  void _recordBlacklistTimestamp() {
    _state.recentBlacklistTimestamps.add(DateTime.now());
  }

  // Перемешивание треков
  void _shuffleTracks() {
    if (_currentPlaylist == null) return;

    debugPrint(
      '[AudioService] Shuffling tracks for playlist: ${_currentPlaylist!.name}',
    );

    // Получаем все треки плейлиста
    List<Track> availableTracks = _currentPlaylist!.tracks.toList();

    if (availableTracks.isEmpty) {
      debugPrint('[AudioService] No available tracks');
      _currentShuffledTracks = [];
      _currentTrackIndex = 0;
      return;
    }

    // Перемешиваем треки (как раньше)
    debugPrint(
      '[AudioService] Shuffling tracks for playlist: ${_currentPlaylist!.name}',
    );
    final random = Random();
    for (int i = availableTracks.length - 1; i > 0; i--) {
      final j = random.nextInt(i + 1);
      final temp = availableTracks[i];
      availableTracks[i] = availableTracks[j];
      availableTracks[j] = temp;
    }
    _currentShuffledTracks = availableTracks;
    _currentTrackIndex = 0;
    debugPrint(
      '[AudioService] Shuffled ${_currentShuffledTracks.length} tracks',
    );

    // Логируем первый трек для отладки
    if (_currentShuffledTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] First track after shuffle: ${_currentShuffledTracks[0].title}',
      );
    }
  }

  /// Получить валидный путь к аудиофайлу трека (для crossfade preload).
  /// Возвращает локальный путь или null если файл недоступен.
  Future<String?> _resolveTrackAudioSource(Track track) =>
      _trackResolver.resolveTrackAudioSource(track);

  /// Фаза 1 crossfade: загружает следующий трек в SoLoud за ~30с до конца.
  /// Нужно для длинных треков (большие файлы), чтобы loadFile() успел до окна crossfade.
  /// Если трек не в кеше (URL) — запускаем фоновую загрузку в кеш вместо loadUrl.
  Future<void> _preloadNextTrackForCrossfade() async {
    if (_currentShuffledTracks.isEmpty || _isNavigating || _isPlayingCommercial) return;
    // Queue-driven: следующий трек берём у очереди (не из массива по индексу).
    final nextTrack = onPeekNextTrack?.call();
    if (nextTrack == null) return;
    final audioSource = await _resolveTrackAudioSource(nextTrack);
    if (audioSource == null) {
      _nextTrackPreloaded = false;
      // Трек не в кеше — запускаем фоновую загрузку заранее (~30 с до конца текущего),
      // чтобы к переключению трек уже лежал на диске и _setCurrentTrack не ждал скачивания.
      if (_cacheService != null && !_nextTrackDownloading) {
        _nextTrackDownloading = true;
        debugPrint('[AudioService] Pre-load: track not cached, starting background download: ${nextTrack.title}');
        _cacheService!.downloadSingleTrack(nextTrack).then((_) {
          debugPrint('[AudioService] Pre-load: background download finished: ${nextTrack.title}');
        }).catchError((e) {
          debugPrint('[AudioService] Pre-load: background download failed: $e');
        });
      }
      return;
    }

    // Если следующий трек — тот же файл что и текущий, не преждевременно загружаем
    // (triggerAutoCrossfade сам найдёт другой трек)
    final currentUri = _audioPlayer.currentSourceUri;
    if (currentUri != null && audioSource == currentUri) {
      _nextTrackPreloaded = false;
      debugPrint('[AudioService] Pre-load: same file as current (${nextTrack.title}) — skipping');
      return;
    }

    // Трек в кеше — загружаем в SoLoud сразу
    try {
      await _audioPlayer.prepareNextTrack(audioSource);
      debugPrint('[AudioService] ✅ Pre-load done: ${nextTrack.title}');
    } catch (e) {
      debugPrint('[AudioService] Pre-load failed: $e');
      _nextTrackPreloaded = false;
    }
  }

  /// Авто-crossfade: выполнить crossfade за 4 секунды до конца трека.
  /// Вызывается из position stream listener когда remaining ≈ 4 секунды.
  /// Если фаза 1 (_preloadNextTrackForCrossfade) уже выполнена, пропускает prepare.
  Future<void> _triggerAutoCrossfade() async {
    if (_currentShuffledTracks.isEmpty || _isNavigating) {
      _autoCrossfadeTriggered = false;
      return;
    }

    // Определяем следующий трек (Queue-driven: у очереди, не из массива по индексу).
    final previousTrack = (_currentTrackIndex >= 0 &&
            _currentTrackIndex < _currentShuffledTracks.length)
        ? _currentShuffledTracks[_currentTrackIndex]
        : null;
    final Track? nextTrack = onPeekNextTrack?.call();
    if (previousTrack == null || nextTrack == null) {
      _autoCrossfadeTriggered = false;
      return;
    }

    // Получаем путь к аудиофайлу
    final String? audioSource = await _resolveTrackAudioSource(nextTrack);
    if (audioSource == null) {
      debugPrint(
        '[AudioService] Auto-crossfade: next track not available, will use normal completion',
      );
      _autoCrossfadeTriggered = false;
      return;
    }

    // Если следующий трек — тот же файл что и текущий — пропускаем crossfade;
    // обычное завершение (next()) продвинет очередь к другому треку.
    final currentUri = _audioPlayer.currentSourceUri;
    if (currentUri != null && audioSource == currentUri) {
      debugPrint('[AudioService] Auto-crossfade: same file as current — skipping, normal completion will advance');
      _autoCrossfadeTriggered = false;
      return;
    }

    _isNavigating = true;
    // ВАЖНО: prepareNextTrack() следующего 20-минутного микса (loadFile)
    // на слабом мини-ПК/TV-боксе может идти дольше 20 с. Раньше watchdog
    // в этот момент сбрасывал _isNavigating/_autoCrossfadeTriggered прямо
    // посреди живого кроссфейда — таймер позиции запускал второй
    // кроссфейд, и очередь сдвигалась дважды. Пока идёт загрузка — длинный
    // страховочный таймаут; после неё — обычные 20 с на сам кроссфейд.
    _startNavWatchdog(const Duration(minutes: 2));
    // Отменяем completion guard timer — crossfade сам обработает переключение трека
    _completionGuardTimer?.cancel();
    _completionGuardTimer = null;
    try {
      debugPrint(
        '[AudioService] ===== AUTO-CROSSFADE: ${previousTrack.title} → ${nextTrack.title} =====',
      );

      // История (аналогично next())
      _storeHistorySnapshot(previousTrack);
      if (!_isHistoryNavigation) {
        _playedTracksHistory.add(previousTrack.id);
      }
      if (_historyPosition != null) {
        _historyPosition = null;
      }
      _isHistoryNavigation = false;

      // Фаза 2: если фаза 1 (pre-load) не выполнила prepare — делаем сейчас
      if (!_nextTrackPreloaded) {
        // Если фаза 1 запустила фоновую загрузку — повторно проверяем кеш.
        // За ~30с трек мог успеть скачаться.
        String effectiveSource = audioSource!;
        if (_nextTrackDownloading) {
          final freshSource = await _resolveTrackAudioSource(nextTrack);
          final isFreshLocal = freshSource != null &&
              !freshSource.startsWith('http://') &&
              !freshSource.startsWith('https://');
          if (isFreshLocal) {
            effectiveSource = freshSource;
            debugPrint('[AudioService] Phase 2: background download completed, using local file');
          } else {
            // Трек всё ещё не в кеше — crossfade невозможен, пропускаем
            debugPrint('[AudioService] Phase 2: background download not ready, skipping crossfade');
            _autoCrossfadeTriggered = false;
            _nextTrackDownloading = false;
            _isNavigating = false;
            return;
          }
        }
        await _audioPlayer.prepareNextTrack(effectiveSource);
      } else {
        debugPrint('[AudioService] Skipping prepareNextTrack (pre-loaded in phase 1)');
      }
      debugPrint('[AudioService] Standby player ready, starting 6s crossfade overlay');
      _startNavWatchdog(const Duration(seconds: 20)); // crossfade до 6с + запас
      await _audioPlayer.executeCrossfade(
        duration: const Duration(seconds: 6),
        normalVolume: _normalVolume,
      );

      // Коммитим переход в очереди и зеркалим (раньше: _currentTrackIndex = nextIndex).
      await onRequestNextTrack?.call();
      _setMirrorFromQueue(nextTrack);

      // UI уведомления
      _shouldNotifyTrackStarted = true;
      _pendingTrackId = nextTrack.id;
      onTrackSwitched?.call();
      onTrackChanged?.call();
      _updateTrackCoverPath(nextTrack).catchError((_) {});
      if (_currentPlaylist != null && _currentShuffledTracks.isNotEmpty) {
        onPlaylistReady?.call();
      }

      // Уведомляем о завершении предыдущего трека
      onTrackCompleted?.call();

      debugPrint('[AudioService] ✅ AUTO-CROSSFADE completed successfully');

      // ВАЖНО: Устанавливаем грейс-период после crossfade
      // Предотвращает ложные pause/stop/next от коллбеков и слушателей
      _crossfadeJustCompleted = true;
      _crossfadeGraceTimer?.cancel();
      _crossfadeGraceTimer = Timer(const Duration(seconds: 2), () {
        _crossfadeJustCompleted = false;
        debugPrint('[AudioService] Crossfade grace period ended');
      });
    } catch (e) {
      debugPrint('[AudioService] Auto-crossfade failed: $e');
      // Fallback: нормальное завершение обработает переключение
    } finally {
      _autoCrossfadeTriggered = false;
      _nextTrackPreloaded = false;
      _nextTrackDownloading = false;
      _isNavigating = false;
      _navigationWatchdogTimer?.cancel();
      _navigationWatchdogTimer = null;
    }
  }

  // Установка текущего трека
  Future<void> _setCurrentTrack(
    int index, [
    int skipAttempts = 0,
    bool isInitialization = false,
    bool allowDownload = true,
    bool isQuickMode = false,
  ]) async {
    if (_currentShuffledTracks.isEmpty ||
        index >= _currentShuffledTracks.length) {
      debugPrint('[AudioService] Invalid track index: $index');
      return;
    }

    // ВАЖНО: Сбрасываем флаги seek и crossfade при установке нового трека
    _isSeeking = false;
    _lastSeekTime = null;
    _seekCompleteTimer?.cancel();
    _seekCompleteTimer = null;
    _autoCrossfadeTriggered = false;
    _nextTrackPreloaded = false;
    _nextTrackDownloading = false;

    final track = _currentShuffledTracks[index];
    debugPrint(
      '[AudioService] Setting current track: ${track.title} (ID: ${track.id})',
    );

    String? audioSource;
    final localPath = _getLocalPathForTrack(track);

    // ВАЖНО: Плеер ВСЕГДА использует ТОЛЬКО локальные файлы из кеша
    if (localPath != null) {
      // Проверяем валидность файла через метаданные
      final cachedTrack = await _cacheService?.loadCachedTrack(track.id);
      bool isValid = false;

      if (cachedTrack != null) {
        // ВАЖНО: Используем строгую валидацию с проверкой ожидаемого размера
        // Это гарантирует, что файл скачан полностью и не поврежден
        isValid = await cachedTrack.isAudioValid();
        if (!isValid) {
          final actualFile = File(localPath);
          final actualSize = await actualFile.length();
          debugPrint(
            '[AudioService] ⚠️ Файл поврежден или неполный: $localPath',
          );
          debugPrint(
            '[AudioService] Ожидаемый размер: ${cachedTrack.expectedAudioSize ?? 'unknown'} байт, фактический: $actualSize байт',
          );
          try {
            // Удаляем поврежденный файл
            if (await actualFile.exists()) {
              await actualFile.delete();
              debugPrint('[AudioService] Поврежденный файл удален: $localPath');
            }
            // Удаляем из кеша путей
            _localPathsCache.remove(track.id);
            // Удаляем из кеша треков истории
            _historyTrackSnapshots.remove(track.id);
            debugPrint(
              '[AudioService] Файл удален из всех кешей, будет перезагружен при следующем использовании',
            );
          } catch (e) {
            debugPrint(
              '[AudioService] Ошибка удаления поврежденного файла: $e',
            );
          }
        } else {
          debugPrint(
            '[AudioService] ✅ Файл валиден: $localPath (размер: ${cachedTrack.expectedAudioSize ?? 'unknown'} байт)',
          );
        }
      } else {
        // Fallback для файлов без метаданных - проверяем минимальный размер
        final file = File(localPath);
        if (await file.exists()) {
          final fileSize = await file.length();
          // ВАЖНО: Файл должен быть минимум 10 KB (как при скачивании)
          // Это защита от пустых или неполных файлов
          isValid = fileSize >= 10240;
          if (!isValid) {
            debugPrint(
              '[AudioService] ⚠️ Файл слишком маленький (возможно неполный): $localPath (размер: $fileSize байт, требуется минимум: 10240 байт)',
            );
            try {
              await file.delete();
              _localPathsCache.remove(track.id);
              _historyTrackSnapshots.remove(track.id);
              debugPrint(
                '[AudioService] Неполный файл удален, будет перезагружен',
              );
            } catch (e) {
              debugPrint('[AudioService] Ошибка удаления неполного файла: $e');
            }
          }
        } else {
          debugPrint(
            '[AudioService] Local file not found in cache: $localPath',
          );
          _localPathsCache.remove(track.id);
        }
      }

      if (isValid) {
        audioSource = localPath;
      }
    }

    // Если локальный файл не найден в кеше
    if (audioSource == null) {
      debugPrint(
        '[AudioService] No local file for track: ${track.title}, need to download first',
      );

      // Проверяем интернет
      final connectivity = await Connectivity().checkConnectivity();
      if (connectivity.contains(ConnectivityResult.none)) {
        debugPrint(
          '[AudioService] No internet and no local file, skipping track',
        );
        // Переходим к следующему треку (который может быть в кеше)
        if (_currentShuffledTracks.length > 1) {
          await next(true);
        } else {
          debugPrint('[AudioService] No more tracks available');
        }
        return;
      } else if (allowDownload) {
        // Есть интернет - нужно скачать трек в кеш ПЕРЕД воспроизведением
        debugPrint(
          '[AudioService] Internet available, need to download track to cache first',
        );

        // Скачиваем трек в кеш через CacheService с полными метаданными
        if (_cacheService != null) {
          try {
            debugPrint(
              '[AudioService] Downloading track ${track.id} with metadata to cache...',
            );
            final cachedTrack = await _cacheService!
                .downloadAndCacheTrackWithCover(
                  trackId: track.id,
                  title: track.title,
                  artist: track.artist,
                  audioUrl: track.url,
                  coverUrl: track.coverUrl,
                  duration: track.duration,
                );

            if (cachedTrack != null && await cachedTrack.hasAudio()) {
              audioSource = cachedTrack.audioPath;
              _localPathsCache[track.id] = cachedTrack.audioPath;
              debugPrint(
                '[AudioService] Track "${track.title}" downloaded to cache successfully with metadata',
              );
            }
          } catch (e) {
            debugPrint('[AudioService] Error downloading track to cache: $e');
          }
        }

        // Если скачивание не удалось, добавляем в очередь фоновой докачки
        if (audioSource == null) {
          debugPrint(
            '[AudioService] Failed to download track ${track.id}, adding to background queue',
          );

          // Фоновая загрузка отключена - треки загружаются только по требованию через ScheduleService
          debugPrint(
            '[AudioService] Фоновая загрузка отключена для трека ${track.id}',
          );

          // Переходим к следующему треку
          if (_currentShuffledTracks.length > 1) {
            await next(true);
          }
          return;
        }
      } else {
        // Загрузка не разрешена - переходим к следующему треку
        debugPrint('[AudioService] Download not allowed, skipping track');
        if (_currentShuffledTracks.length > 1) {
          await next(true);
        }
        return;
      }
    }

    try {
      // Останавливаем текущий трек (только если не quick mode)
      if (!isQuickMode) {
        await _audioPlayer.stop();

        // Дополнительная проверка остановки
        await Future.delayed(const Duration(milliseconds: 50));
        if (_audioPlayer.playing) {
          debugPrint(
            '[AudioService] WARNING: Player still playing in _setCurrentTrack, forcing stop',
          );
          await _audioPlayer.stop();
        }
      }

      // ВСЕГДА устанавливаем источник как локальный файл из кеша
      debugPrint(
        '[AudioService] Setting audio source from cache: $audioSource',
      );

      // ВАЖНО: Дополнительная проверка целостности файла перед установкой
      // ВАЖНО: Строгая проверка файла перед установкой источника
      final file = File(audioSource);
      if (await file.exists()) {
        final fileSize = await file.length();

        // Проверка 1: Файл не должен быть пустым
        if (fileSize == 0) {
          throw Exception('Audio file is empty (0 bytes)');
        }

        // Проверка 2: Файл должен быть минимум 10 KB (защита от неполных файлов)
        if (fileSize < 10240) {
          debugPrint(
            '[AudioService] ⚠️ Audio file is too small (possibly incomplete): $fileSize bytes (minimum: 10240 bytes)',
          );
          throw Exception(
            'Audio file is too small (possibly incomplete): $fileSize bytes',
          );
        }

        // Проверка 3: Если есть метаданные трека - используем isAudioValid для проверки
        // Это более надежная проверка, которая учитывает допустимые отклонения
        final cachedTrack = await _cacheService?.loadCachedTrack(track.id);
        if (cachedTrack != null) {
          final isValid = await cachedTrack.isAudioValid();
          if (!isValid) {
            debugPrint(
              '[AudioService] ⚠️ Audio file failed validation: expected ${cachedTrack.expectedAudioSize ?? 'unknown'} bytes, got $fileSize bytes',
            );
            throw Exception(
              'Audio file failed validation: file may be incomplete or corrupted',
            );
          }
        }

        debugPrint(
          '[AudioService] ✅ Audio file validated: $fileSize bytes before setting source',
        );
      } else {
        throw Exception('Audio file does not exist: $audioSource');
      }

      // Передаём fallback duration из метаданных трека (на случай если SoLoud не сможет определить)
      _audioPlayer.setFallbackDuration(
        track.duration > 0 ? Duration(seconds: track.duration) : null,
      );
      await _audioPlayer.setSource(audioSource);

      // ВАЖНО: Восстанавливаем громкость сразу после установки источника
      // чтобы избежать проблем с отсутствием звука
      await _audioPlayer.setVolume(_normalVolume);
      debugPrint(
        '[AudioService] Volume restored to normal: $_normalVolume after setting audio source',
      );

      // ВАЖНО: Загружаем метаданные в фоне, чтобы не блокировать воспроизведение
      // Это предотвращает паузы во время воспроизведения
      _audioPlayer.durationStream
          .where((duration) => duration != null && duration > Duration.zero)
          .timeout(const Duration(seconds: 5))
          .first
          .then((resolvedDuration) {
            debugPrint(
              '[AudioService] Track metadata loaded successfully (duration: ${_audioPlayer.duration})',
            );
            // ВАЖНО: ловит обрезанные скачивания, которые прошли мимо
            // проверки размера при скачивании (сервер не прислал
            // Content-Length — см. CacheService.minExpectedAudioBytes).
            // Реальная декодированная длина заметно короче заявленной
            // сервером — скорее всего файл обрублен на недокачанном
            // MP3-фрейме (баг: "шум в длинных миксах" на медленном канале).
            // Удаляем битый файл, чтобы естественные циклы докачки
            // перекачали трек заново — саму уже начавшуюся заглючившую
            // проигрышку это не чинит (поздно), но следующий заход будет
            // нормальным.
            //
            // Но если сервер подтвердил полный размер файла при скачивании —
            // файл целый, неверна длительность в базе: не удаляем (см.
            // shouldDeleteForShortDuration), иначе бесконечная перекачка.
            final cache = _cacheService;
            if (cache != null &&
                resolvedDuration != null &&
                isDurationSuspiciouslyShort(resolvedDuration, track.duration)) {
              Future(() async {
                final meta = await cache.loadCachedTrack(track.id);
                if (shouldDeleteForShortDuration(
                  actual: resolvedDuration,
                  expectedSeconds: track.duration,
                  sizeConfirmedByServer: meta?.audioSizeConfirmedByServer,
                )) {
                  debugPrint(
                    '[AudioService] ⚠️ Decoded duration ($resolvedDuration) much shorter than '
                    'expected (${track.duration}s) for track ${track.id} "${track.title}" — '
                    'likely a truncated download. Deleting cached file for re-download.',
                  );
                  await cache.deleteCorruptTrackFile(track.id);
                } else {
                  debugPrint(
                    '[AudioService] ⚠️ Track ${track.id} "${track.title}": decoded '
                    'duration $resolvedDuration vs ${track.duration}s from API, but the '
                    'file size was confirmed by the server — duration in DB is likely '
                    'wrong. Keeping the file.',
                  );
                }
              }).catchError((e) {
                debugPrint('[AudioService] Error handling short decoded duration: $e');
              });
            }
          })
          .catchError((e) {
            debugPrint(
              '[AudioService] WARNING: Could not load track metadata: $e',
            );
            // Продолжаем воспроизведение, но duration может быть неточным
            // Используем duration из трека как fallback
            if (track.duration > 0) {
              debugPrint(
                '[AudioService] Using track duration from metadata: ${track.duration} seconds',
              );
            }
          });


      // Уведомляем UI о смене трека сразу
      if (!isInitialization) {
        onTrackSwitched?.call();
        onTrackChanged?.call(); // Также уведомляем о смене трека
        debugPrint(
          '[AudioService] Notified UI about track switch: ${track.id}',
        );
      }

      // Устанавливаем флаги для уведомления о начале трека когда он будет готов
      if (!isInitialization) {
        _shouldNotifyTrackStarted = true;
        _pendingTrackId = track.id;
        debugPrint(
          '[AudioService] Track set, will notify when ready: ${track.id}',
        );
      } else {
        debugPrint(
          '[AudioService] Skipping track started notification during initialization',
        );
      }

      // Обновляем localCoverPath для трека в фоне (не блокируем переключение)
      _updateTrackCoverPath(track).catchError((e) {
        debugPrint('[AudioService] Error updating cover path: $e');
      });

      debugPrint('[AudioService] ✅ TRACK SET SUCCESSFULLY');

      // ВАЖНО: Убеждаемся, что индекс обновлен
      _currentTrackIndex = index;

      // ВАЖНО: Уведомляем о готовности плейлиста после успешной установки трека
      // Это нужно для активации кнопки play/pause, особенно при инициализации
      if (_currentPlaylist != null &&
          _currentShuffledTracks.isNotEmpty &&
          currentTrack != null) {
        debugPrint(
          '[AudioService] Track set successfully, notifying playlist ready (track: ${currentTrack?.title})',
        );
        onPlaylistReady?.call();
      }

      // ВАЖНО: Отменяем все fade-эффекты при установке нового трека
      // чтобы избежать смешивания треков при старте
      _cancelFadeOut();
      _cancelFadeIn();
    } catch (e) {
      debugPrint('[AudioService] Error setting track: $e');
      // При ошибке переходим к следующему треку
      if (_currentShuffledTracks.length > 1) {
        await next(true);
      }
    }
  }

  // Быстрая установка текущего трека (без fade эффектов) - обертка для совместимости
  Future<void> _setCurrentTrackQuick(
    int index, [
    int skipAttempts = 0,
    bool isInitialization = false,
  ]) async {
    await _setCurrentTrack(index, skipAttempts, isInitialization, true, true);
  }

  // Обновление localCoverPath для трека
  Future<void> _updateTrackCoverPath(Track track) async {
    if (track.coverUrl == null) return;

    try {
      // Проверяем, есть ли уже локальная обложка
      final dir = await getAppCacheDirectory();
      final coverPath = join(dir.path, 'cover_cache', '${track.id}.jpg');
      final coverFile = File(coverPath);

      if (await coverFile.exists()) {
        // Обновляем localCoverPath в треке
        final trackIndex = _currentShuffledTracks.indexWhere(
          (t) => t.id == track.id,
        );
        if (trackIndex != -1) {
          final updatedTrack = Track(
            id: track.id,
            title: track.title,
            artist: track.artist,
            url: track.url,
            localPath: track.localPath,
            coverUrl: track.coverUrl,
            localCoverPath: coverPath,
            duration: track.duration,
          );
          _currentShuffledTracks[trackIndex] = updatedTrack;
          debugPrint(
            '[AudioService] Updated localCoverPath for track ${track.id}: $coverPath',
          );
        }
      }
      // Убираем скачивание обложки - это должно происходить заранее при загрузке плейлиста
    } catch (e) {
      debugPrint(
        '[AudioService] Error updating cover path for track ${track.id}: $e',
      );
    }
  }

  // Перефильтрация текущего плейлиста (черный список удален, метод-заглушка)
  void refilterCurrentPlaylist() {}

  // Воспроизведение (универсальный метод)
  Future<void> play([bool useQuickMode = false]) async {
    try {
      // ВАЖНО: Проверяем, есть ли текущий трек для воспроизведения
      if (_currentShuffledTracks.isEmpty ||
          _currentTrackIndex >= _currentShuffledTracks.length) {
        // Queue-driven режим: зеркало могло остаться пустым, если очередь
        // ещё не успела наполниться в момент setPlaylist() (например сразу
        // после активации плейлиста по расписанию, пока идёт докачка). С тех
        // пор ничто больше не перечитывает очередь — кнопка Play выглядела
        // зависшей навсегда, хотя треки к этому моменту уже могли скачаться
        // (баг 74). Пробуем получить трек прямо сейчас, прежде чем сдаваться.
        if (onRequestNextTrack != null) {
          final track = await onRequestNextTrack!.call();
          if (track != null) {
            debugPrint(
              '[AudioService] play(): mirror was empty, pulled a track from queue',
            );
            _setMirrorFromQueue(track);
            // Зеркало обновили, но движку ещё не задан источник — без этого
            // ниже был бы play() без setSource() (тишина или устаревший трек).
            await _setCurrentTrack(0, 0, false, true, false);
            try {
              await _audioPlayer.seek(Duration.zero);
            } catch (e) {
              debugPrint('[AudioService] Error resetting track position: $e');
            }
          }
        }
        if (_currentShuffledTracks.isEmpty ||
            _currentTrackIndex >= _currentShuffledTracks.length) {
          debugPrint('[AudioService] No current track available for playback');
          return;
        }
      }

      // ВАЖНО: play() дёргается из нескольких независимых мест (ScheduleService
      // после переключения плейлиста, AppProvider.StartupAutoplay при старте
      // приложения) без координации между собой. Если движок уже реально
      // играет — это повторный/гоночный вызов, а не новая команда пользователя;
      // выполнять его заново (отмена fade, сброс громкости, повторный лог)
      // не нужно и приводило к видимому рассинхрону UI при старте.
      if (_audioPlayer.playing) {
        debugPrint(
          '[AudioService] play() called while already playing — skipping duplicate start',
        );
        return;
      }

      // ВАЖНО: Отменяем все fade-эффекты перед запуском воспроизведения
      // чтобы избежать смешивания треков при старте
      _cancelFadeOut();
      _cancelFadeIn();

      // Убеждаемся, что громкость установлена правильно
      await _audioPlayer.setVolume(_normalVolume);

      // ВАЖНО: play() вызывается из нескольких мест без координации (см. выше),
      // а setVolume() выше — это await, отдающий управление event loop. Если
      // за это время параллельно отработал _setPlaylistInternal() (синхронно
      // обнуляющий _currentShuffledTracks при смене плейлиста), проверка на
      // 2114 уже устарела — перепроверяем перед самим использованием индекса,
      // иначе RangeError (наблюдалось вживую сразу после forceReinit при
      // смене плейлиста на реальном устройстве).
      if (_currentShuffledTracks.isEmpty ||
          _currentTrackIndex >= _currentShuffledTracks.length) {
        debugPrint(
          '[AudioService] Track list changed during play() startup — aborting this attempt',
        );
        return;
      }

      // ВАЖНО: Не добавляем трек в историю в play() - это будет сделано в next()
      // когда трек действительно завершится. Это позволяет видеть реальную историю воспроизведения
      // где каждый трек записывается только после того, как он действительно проиграл
      final currentTrack = _currentShuffledTracks[_currentTrackIndex];
      _storeHistorySnapshot(currentTrack);

      if (_historyPosition != null) {
        // Мы вернулись назад по истории - просто проигрываем
        debugPrint(
          '[AudioService] Playing track from history position $_historyPosition (not adding to history)',
        );
      }

      await _audioPlayer.play();

      // ВАЖНО: _audioPlayer.play() может тихо ничего не сделать, если
      // нативный движок остался без загруженного источника — например из-за
      // гонки двух параллельных вызовов setPlaylist()/play() на один и тот
      // же плейлист (баги 59/65/72: плейлист активировался по расписанию,
      // но не заиграл, и кнопка Play переставала на что-либо реагировать).
      // Раньше код слепо верил, что play() отработал — выставлял
      // _wasPlaying=true и логировал "Playback started", хотя из динамиков
      // ничего не звучало и _audioPlayer.playing оставался false. Каждый
      // следующий play() (хоть кнопка, хоть автостарт) повторял тот же
      // молчаливый цикл навсегда, потому что ничто не замечало неудачу.
      // Проверяем факт и один раз пробуем переустановить трек перед тем,
      // как сдаться — тот же паттерн самолечения, что и выше для пустого
      // зеркала очереди.
      if (!_audioPlayer.playing) {
        debugPrint(
          '[AudioService] play() returned but engine is not actually playing — retrying once with a fresh source',
        );
        try {
          await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
          await _audioPlayer.play();
        } catch (e) {
          debugPrint('[AudioService] Retry after silent play() failure errored: $e');
        }
        if (!_audioPlayer.playing) {
          debugPrint(
            '[AudioService] play() still not actually playing after retry — giving up for this attempt',
          );
          return;
        }
      }

      _wasPlaying = true;
      _isPausedByUser =
          false; // Сбрасываем флаг паузы при явном запуске пользователем

      if (useQuickMode) {
        debugPrint('[AudioService] Quick playback started');
      } else {
        debugPrint('[AudioService] Playback started');
      }
    } catch (e) {
      debugPrint('[AudioService] Error starting playback: $e');
    }
  }

  // Быстрое воспроизведение (для обратной совместимости)
  Future<void> playQuick() async {
    await play(true);
  }

  // Воспроизведение с fade-in эффектом
  Future<void> playWithFadeIn([Duration? fadeDuration]) async {
    try {
      final duration = fadeDuration ?? const Duration(milliseconds: 3000);

      // Устанавливаем минимальную громкость для начала
      await _audioPlayer.setVolume(0.0);

      // Начинаем воспроизведение
      await _audioPlayer.play();
      debugPrint(
        '[AudioService] Playback started with fade-in (${duration.inMilliseconds}ms)',
      );

      // Плавно увеличиваем громкость до нормальной
      await _fadeIn(duration);
    } catch (e) {
      debugPrint('[AudioService] Error starting playback with fade-in: $e');
    }
  }

  // Пауза
  // [isUserAction] — false для системных пауз (например, "нет активного
  // плейлиста по расписанию"), которые не должны выглядеть как ручная пауза
  // пользователя. Иначе _isPausedByUser застревает в true и следующая
  // активация плейлиста по расписанию молча не запускает автоплей
  // (баги 59/65 — "плейлист активировался, но встал на паузу").
  Future<void> pause({bool isUserAction = true}) async {
    // ВАЖНО: Игнорируем вызовы pause во время грейс-периода после crossfade
    // Crossfade уже корректно переключил трек; ложный pause приводит к остановке воспроизведения
    if (_crossfadeJustCompleted || _audioPlayer.isCrossfading) {
      debugPrint(
        '[AudioService] ⚠️ Ignoring pause() during crossfade grace period (crossfadeJustCompleted=$_crossfadeJustCompleted, isCrossfading=${_audioPlayer.isCrossfading})',
      );
      debugPrint('[AudioService] ⚠️ Pause caller stack: ${StackTrace.current.toString().split('\n').take(5).join(' | ')}');
      return;
    }

    try {
      _cancelFadeOut();
      _cancelFadeIn();

      // Восстанавливаем нормальную громкость
      await _audioPlayer.setVolume(_normalVolume);

      await _audioPlayer.pause();
      _wasPlaying = false;
      if (isUserAction) {
        _isPausedByUser = true; // Помечаем, что пользователь явно поставил на паузу
      }
      debugPrint(
        '[AudioService] Playback paused (isUserAction=$isUserAction, all fade effects cancelled) caller: '
        '${StackTrace.current.toString().split('\n').skip(1).take(3).join(' | ')}',
      );
    } catch (e) {
      debugPrint('[AudioService] Error pausing playback: $e');
    }
  }

  // Остановка
  Future<void> stop() async {
    try {
      // Кто именно остановил — ключевой вопрос при разборе "плеер встал".
      debugPrint(
        '[AudioService] ===== STOPPING PLAYBACK ===== caller: '
        '${StackTrace.current.toString().split('\n').skip(1).take(3).join(' | ')}',
      );

      await _audioPlayer.stop();
      _wasPlaying = false;

      // Сбрасываем флаги уведомления при остановке
      _shouldNotifyTrackStarted = false;
      _pendingTrackId = null;

      // Дополнительная проверка - убеждаемся, что плеер действительно остановлен
      await Future.delayed(const Duration(milliseconds: 100));
      if (_audioPlayer.playing) {
        debugPrint(
          '[AudioService] WARNING: Player still playing after stop, forcing stop again',
        );
        await _audioPlayer.stop();
      }

      debugPrint('[AudioService] ===== PLAYBACK STOPPED SUCCESSFULLY =====');
    } catch (e) {
      debugPrint('[AudioService] Error stopping playback: $e');
    }
  }

  /// Принудительно освобождает SoLoud engine и все file handles.
  /// Вызывается при logout ПЕРЕД clearCache() — иначе на Windows
  /// Directory.delete() падает потому что открытый аудиофайл заблокирован.
  /// После следующего login forceReinit внутри setPlaylist() поднимет движок снова.
  void releaseEngineHandles() {
    _audioPlayer.forceReinit();
  }

  // Очистка всех треков и состояния (используется при logout)
  void clearAllTracks() {
    debugPrint('[AudioService] ===== CLEARING ALL TRACKS =====');
    _currentShuffledTracks = [];
    _currentTrackIndex = 0;
    _currentPlaylist = null;
    _currentActivePlaylists = [];
    _localPathsCache.clear();
    _shouldNotifyTrackStarted = false;
    _pendingTrackId = null;
    _playedTracksHistory.clear();
    _historyPosition = null; // Очищаем историю проигранных треков
    _historyTrackSnapshots.clear();
    _lastLoggedProcessingState = null;
    _lastLoggedPlayingState = null;

    // Сбрасываем флаги seek при очистке
    _isSeeking = false;
    _lastSeekTime = null;
    _seekCompleteTimer?.cancel();
    _seekCompleteTimer = null;

    debugPrint('[AudioService] ===== ALL TRACKS CLEARED =====');
  }

  // Переход к определенной позиции
  Future<void> seek(Duration position) async {
    // Предотвращаем seek во время переключения треков или проверки завершения
    if (_isNavigating || _isCheckingCompletion) {
      debugPrint(
        '[AudioService] Skipping seek: _isNavigating=$_isNavigating, _isCheckingCompletion=$_isCheckingCompletion',
      );
      return;
    }

    try {
      // Устанавливаем флаг активного seek
      _isSeeking = true;
      _lastSeekTime = DateTime.now();

      // Отменяем предыдущий таймер завершения seek
      _seekCompleteTimer?.cancel();

      // Устанавливаем таймер для сброса флага seek после завершения операции
      _seekCompleteTimer = Timer(const Duration(milliseconds: 500), () {
        _isSeeking = false;
        _lastSeekTime = null;
        debugPrint('[AudioService] Seek operation completed, flag reset');
      });

      await _audioPlayer.seek(position);
      debugPrint('[AudioService] Seeked to position: $position');
    } catch (e) {
      debugPrint('[AudioService] Error seeking: $e');
      // В случае ошибки сбрасываем флаг немедленно
      _isSeeking = false;
      _lastSeekTime = null;
      _seekCompleteTimer?.cancel();
      _seekCompleteTimer = null;
    }
  }

  // Начало перетаскивания слайдера
  void startSeeking() {
    _isSeeking = true;
    _lastSeekTime = DateTime.now();
    _seekCompleteTimer?.cancel();
    debugPrint('[AudioService] User started seeking');
  }

  // Завершение перетаскивания слайдера
  void endSeeking() {
    // Устанавливаем таймер для сброса флага после небольшой задержки
    // чтобы дать плееру время обработать последний seek
    _seekCompleteTimer?.cancel();
    _seekCompleteTimer = Timer(const Duration(milliseconds: 800), () {
      _isSeeking = false;
      _lastSeekTime = null;
      debugPrint('[AudioService] User finished seeking, flag reset');
    });
  }

  // Установка индекса трека для следующего переключения
  // Используется при изменении расписания, когда текущий трек доигрывает до конца
  // и следующий должен быть из нового активного плейлиста
  void setCurrentTrackIndexForNext(int index) {
    if (index >= 0 && index < _currentShuffledTracks.length) {
      _currentTrackIndex = index;
      debugPrint(
        '[AudioService] Set current track index for next switch: $index (will switch to ${(index + 1) % _currentShuffledTracks.length})',
      );
    } else {
      debugPrint(
        '[AudioService] Invalid index for next track: $index (playlist length: ${_currentShuffledTracks.length})',
      );
    }
  }

  // Следующий трек (упрощенная версия для мега-плейлиста)
  Future<void> next([bool useQuickMode = false]) async {
    debugPrint(
      '[AudioService] History BEFORE next: $_playedTracksHistory (len ${_playedTracksHistory.length}), position=$_historyPosition, currentIndex=$_currentTrackIndex',
    );

    if (_currentShuffledTracks.isEmpty) {
      debugPrint(
        '[AudioService] Cannot switch to next track: playlist is empty',
      );
      return;
    }

    // Защита от множественных одновременных вызовов
    if (_isNavigating) {
      debugPrint(
        '[AudioService] Next navigation already in progress, will retry after current navigation',
      );
      int waitAttempts = 0;
      const int maxWaitAttempts = 100; // 100 * 50мс = 5 секунд
      while (_isNavigating && waitAttempts < maxWaitAttempts) {
        await Future.delayed(const Duration(milliseconds: 50));
        waitAttempts++;
      }
      if (_isNavigating) {
        debugPrint(
          '[AudioService] Next navigation still in progress after ${waitAttempts * 50}ms, skipping re-entry',
        );
        return;
      }
      debugPrint(
        '[AudioService] Navigation completed after waiting ${waitAttempts * 50}ms, continuing next() call',
      );
    }

    // Устанавливаем флаг навигации
    _isNavigating = true;
    _startNavWatchdog();
    try {
      // ВАЖНО: Синхронизируем индекс трека перед переключением
      // Это особенно важно после восстановления интернета и обновления мега-плейлиста
      await syncCurrentTrackWithPlayer();

      // ВАЖНО: Проверяем и исправляем индекс, если он невалидный
      if (_currentTrackIndex < 0 ||
          _currentTrackIndex >= _currentShuffledTracks.length) {
        debugPrint(
          '[AudioService] WARNING: Invalid track index $_currentTrackIndex (valid range: 0-${_currentShuffledTracks.length - 1}), correcting...',
        );
        // Пытаемся найти текущий трек по URI
        bool found = false;
        try {
          final sourceUri = _audioPlayer.currentSourceUri;
          Uri? playingUri;
          if (sourceUri != null) {
            playingUri = Uri.parse(sourceUri);
          }

          if (playingUri != null) {
            final playingPath = playingUri.toString();
            for (int i = 0; i < _currentShuffledTracks.length; i++) {
              final localPath = _getLocalPathForTrack(
                _currentShuffledTracks[i],
              );
              if (localPath != null) {
                final trackUri = Uri.file(localPath).toString();
                if (trackUri == playingPath || localPath == playingPath) {
                  _currentTrackIndex = i;
                  found = true;
                  debugPrint(
                    '[AudioService] Corrected track index to $i based on playing file',
                  );
                  break;
                }
              }
            }
          }
        } catch (e) {
          debugPrint('[AudioService] Error correcting track index: $e');
        }

        // Если не нашли, сбрасываем на 0
        if (!found) {
          _currentTrackIndex = 0;
          debugPrint('[AudioService] Reset track index to 0 (fallback)');
        }
      }

      // ВАЖНО: Синхронизируем индекс перед переключением, чтобы убедиться, что он корректен
      await syncCurrentTrackWithPlayer();

      // ВАЖНО: Если играет реклама, прерываем её перед переключением
      if (_isPlayingCommercial) {
        debugPrint(
          '[AudioService] Interrupting commercial playback for next()',
        );
        try {
          await _audioPlayer.stop();
          _isPlayingCommercial = false;
        } catch (e) {
          debugPrint('[AudioService] Error stopping commercial: $e');
        }
      }

      // ВАЖНО: Сохраняем состояние воспроизведения ПЕРЕД переключением
      // Это критично для автоматического запуска следующего трека
      final wasPlaying = _audioPlayer.playing || _wasPlaying;
      debugPrint(
        '[AudioService] Saving playback state: _audioPlayer.playing=${_audioPlayer.playing}, _wasPlaying=$_wasPlaying, wasPlaying=$wasPlaying',
      );
      debugPrint(
        '[AudioService] Next: _historyPosition=$_historyPosition, history length=${_playedTracksHistory.length}, _isPausedByUser=$_isPausedByUser',
      );

      debugPrint('[AudioService] ===== NEXT TRACK IN MEGA PLAYLIST =====');
      debugPrint(
        '[AudioService] Current playlist has ${_currentShuffledTracks.length} tracks',
      );
      debugPrint('[AudioService] Current track index: $_currentTrackIndex');

      // ВАЖНО: В офлайне проверяем, что список треков не пуст
      if (_currentShuffledTracks.isEmpty) {
        debugPrint(
          '[AudioService] ERROR: No tracks in playlist, cannot switch to next track',
        );
        await _audioPlayer.stop();
        // Сбрасываем флаги seek при ошибке
        _isSeeking = false;
        _lastSeekTime = null;
        _seekCompleteTimer?.cancel();
        _seekCompleteTimer = null;
        _isNavigating = false;
        return;
      }

      // ВАЖНО: Сбрасываем флаги seek при переключении треков
      // чтобы избежать ложных срабатываний completion при загрузке нового трека
      _isSeeking = false;
      _lastSeekTime = null;
      _seekCompleteTimer?.cancel();
      _seekCompleteTimer = null;

      // Сохраняем текущий индекс трека ПЕРЕД переключением
      final previousTrackIndex = _currentTrackIndex;
      final previousTrack = _currentShuffledTracks[previousTrackIndex];
      final previousTrackId = previousTrack.id;
      _storeHistorySnapshot(previousTrack);

      debugPrint(
        '[AudioService] Previous track: index=$previousTrackIndex, ID=$previousTrackId, title=${_currentShuffledTracks[previousTrackIndex].title}',
      );

      // ВАЖНО: Добавляем предыдущий трек в историю при завершении и переходе на следующий,
      // НО только если это не навигация по истории (чтобы избежать двойного добавления)
      // Если трек был переключен назад через previous(), он уже в истории, и мы не добавляем его снова
      if (!_isHistoryNavigation) {
        _playedTracksHistory.add(previousTrackId);
        debugPrint(
          '[AudioService] Added previous track ID $previousTrackId to history (history length: ${_playedTracksHistory.length}, history position: $_historyPosition)',
        );
      } else {
        debugPrint(
          '[AudioService] Skipping history add for track $previousTrackId (history navigation)',
        );
        _isHistoryNavigation = false; // Сбрасываем флаг после использования
      }

      // ВАЖНО: Если мы были в режиме истории (переключились назад), после завершения трека
      // сбрасываем _historyPosition и выбираем следующий рандомный трек, а не продолжаем по истории
      // Это предотвращает повторное проигрывание того же трека
      if (_historyPosition != null) {
        debugPrint(
          '[AudioService] Track from history completed, resetting history position and selecting next random track',
        );
        _historyPosition = null;
      }

      // После завершения трека всегда выбираем следующий рандомный трек
      // Навигация по истории используется только для ручного переключения назад через previous()
      // Поэтому просто переходим к следующему треку в плейлисте
      // Queue-driven selection (migration): PlaybackQueue выбирает следующий
      // СКАЧАННЫЙ трек (балансировка + расписание). Доступность гарантирована
      // очередью, поэтому wrap-around/проверки кэша/поиск доступного убраны.
      final picked = await onRequestNextTrack?.call();
      if (picked == null) {
        debugPrint('[AudioService] Queue: nothing to play next — stopping');
        await _audioPlayer.stop();
        _wasPlaying = false;
        _isNavigating = false;
        return;
      }
      _setMirrorFromQueue(picked);

      if (useQuickMode) {
        // Для быстрого режима отменяем любые fade
        _cancelFadeOut();
        _cancelFadeIn();
        _audioPlayer.cancelCrossfade();
        await _audioPlayer.setVolume(_normalVolume);
      }

      // ===== Устанавливаем новый трек =====
      if (useQuickMode) {
        // БЫСТРЫЙ РЕЖИМ: обычная установка трека
        await _setCurrentTrackQuick(_currentTrackIndex);
        debugPrint(
          '[AudioService] Quick moved to next track: ${_currentShuffledTracks[_currentTrackIndex].title}',
        );

        if (wasPlaying && !_isPausedByUser) {
          debugPrint('[AudioService] Starting playback in quick mode');
          await play(useQuickMode);
        }
      } else if (wasPlaying && !_isPausedByUser) {
        // ИСТИННЫЙ CROSSFADE: два плеера одновременно
        final crossfadeTrack = _currentShuffledTracks[_currentTrackIndex];
        final audioSource = await _resolveTrackAudioSource(crossfadeTrack);

        if (audioSource != null) {
          try {
            debugPrint(
              '[AudioService] ===== TRUE CROSSFADE: ${crossfadeTrack.title} =====',
            );

            // Подготавливаем следующий трек на standby плеере
            await _audioPlayer.prepareNextTrack(audioSource);

            // Выполняем crossfade (параллельный fade-out/fade-in, 6 секунд)
            await _audioPlayer.executeCrossfade(
              duration: const Duration(seconds: 6),
              normalVolume: _normalVolume,
            );

            // UI уведомления (аналог _setCurrentTrack)
            _currentTrackIndex = _currentTrackIndex; // Уже установлен
            _shouldNotifyTrackStarted = true;
            _pendingTrackId = crossfadeTrack.id;
            onTrackSwitched?.call();
            onTrackChanged?.call();
            _updateTrackCoverPath(crossfadeTrack).catchError((_) {});
            if (_currentPlaylist != null && _currentShuffledTracks.isNotEmpty) {
              onPlaylistReady?.call();
            }

            debugPrint('[AudioService] ✅ TRUE CROSSFADE completed');

            // Грейс-период после crossfade (аналогично auto-crossfade)
            _crossfadeJustCompleted = true;
            _crossfadeGraceTimer?.cancel();
            _crossfadeGraceTimer = Timer(const Duration(seconds: 2), () {
              _crossfadeJustCompleted = false;
              debugPrint('[AudioService] Crossfade grace period ended');
            });
          } catch (e) {
            debugPrint(
              '[AudioService] Crossfade failed: $e, falling back to regular switch',
            );
            // Fallback: обычная установка трека
            _cancelFadeOut();
            _cancelFadeIn();
            await _audioPlayer.setVolume(_normalVolume);
            await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
            await play();
          }
        } else {
          // Файл трека не найден — обычная установка (с возможным скачиванием)
          debugPrint(
            '[AudioService] Track file not resolved for crossfade, using regular switch',
          );
          await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
          await play();
          await _fadeIn(const Duration(milliseconds: 1000));
        }
      } else {
        // Плеер не играл — просто устанавливаем трек без воспроизведения
        debugPrint(
          '[AudioService] Player was not playing, setting track without playback',
        );
        await _setCurrentTrack(_currentTrackIndex, 0, false, true, false);
      }

      // Проверяем, что воспроизведение запустилось (для всех режимов)
      if (wasPlaying && !_isPausedByUser) {
        await Future.delayed(const Duration(milliseconds: 300));
        if (!_isPausedByUser && !_audioPlayer.playing) {
          debugPrint(
            '[AudioService] WARNING: Playback did not start, retrying...',
          );
          try {
            await _audioPlayer.play();
          } catch (e) {
            debugPrint('[AudioService] Playback retry failed: $e');
          }
        } else {
          debugPrint('[AudioService] ✅ Playback running successfully');
        }
      }
    } finally {
      debugPrint(
        '[AudioService] History AFTER next: $_playedTracksHistory (len ${_playedTracksHistory.length}), position=$_historyPosition, currentIndex=$_currentTrackIndex',
      );
      _isNavigating = false;
      _navigationWatchdogTimer?.cancel();
      _navigationWatchdogTimer = null;
    }
  }

  // Сброс флага навигации (алиас для обратной совместимости)
  void _finishPreviousNavigation() {
    _isNavigating = false;
    _navigationWatchdogTimer?.cancel();
    _navigationWatchdogTimer = null;
  }

  /// Watchdog: если _isNavigating завис дольше [timeout] — сбрасываем принудительно.
  /// Страхует от незакрытых code path (exception до finally, race condition и т.д.)
  void _startNavWatchdog([Duration timeout = const Duration(seconds: 15)]) {
    _navigationWatchdogTimer?.cancel();
    _navigationWatchdogTimer = Timer(timeout, () {
      if (_isNavigating) {
        debugPrint('[AudioService] ⚠️ Navigation watchdog: _isNavigating stuck for ${timeout.inSeconds}s — force reset');
        _isNavigating = false;
        _autoCrossfadeTriggered = false;
        _navigationWatchdogTimer = null;
      }
    });
  }

  // Перезапуск текущего трека с начала
  Future<void> _restartCurrentTrack(bool wasPlaying) async {
    _cancelFadeOut();
    _cancelFadeIn();
    await _audioPlayer.seek(Duration.zero);

    if (wasPlaying) {
      _isPausedByUser = false;
      // Всегда вызываем play() — seek мог завершить трек или handle стал невалидным
      try {
        await _audioPlayer.play();
      } catch (e) {
        debugPrint('[AudioService] ERROR: Failed to restart playback: $e');
      }
      _wasPlaying = true;
    } else {
      _wasPlaying = false;
    }
  }

  // Запуск воспроизведения с проверкой и повторами
  // ВАЖНО: Не запускает воспроизведение, если пользователь поставил на паузу
  Future<void> _ensurePlaybackStarted() async {
    // ВАЖНО: Проверяем, не поставил ли пользователь на паузу
    if (_isPausedByUser) {
      debugPrint(
        '[AudioService] Skipping _ensurePlaybackStarted - user has paused playback',
      );
      return;
    }

    await Future.delayed(const Duration(milliseconds: 300));

    // ВАЖНО: Повторно проверяем паузу после задержки
    if (_isPausedByUser) {
      debugPrint(
        '[AudioService] Skipping _ensurePlaybackStarted - user paused during delay',
      );
      return;
    }

    if (!_audioPlayer.playing) {
      debugPrint('[AudioService] WARNING: Playback did not start, retrying...');
      try {
        await _audioPlayer.play();
      } catch (e) {
        debugPrint('[AudioService] ERROR: Failed to start playback: $e');
        // Второй повтор через задержку
        Future.delayed(const Duration(milliseconds: 500), () async {
          // ВАЖНО: Проверяем паузу перед повторной попыткой
          if (!_isPausedByUser && !_audioPlayer.playing) {
            try {
              await _audioPlayer.play();
            } catch (e2) {
              debugPrint('[AudioService] ERROR: Second retry also failed: $e2');
            }
          }
        });
      }
    }
    _wasPlaying = _audioPlayer.playing;
  }

  Future<void> previous([bool fromPendingRequest = false]) async {
    debugPrint(
      '[AudioService] ===== PREVIOUS CALLED ===== (fromPending=$fromPendingRequest)',
    );
    debugPrint(
      '[AudioService] State: _historyPosition=$_historyPosition, history length=${_playedTracksHistory.length}, _isNavigating=$_isNavigating',
    );
    debugPrint('[AudioService] History: $_playedTracksHistory');

    // Проверка наличия треков
    if (_currentShuffledTracks.isEmpty) {
      debugPrint('[AudioService] ⚠️ No tracks available');
      _finishPreviousNavigation();
      return;
    }

    // ВАЖНО: Если играет реклама, прерываем её перед переключением
    if (_isPlayingCommercial) {
      debugPrint(
        '[AudioService] Interrupting commercial playback for previous()',
      );
      try {
        await _audioPlayer.stop();
        _isPlayingCommercial = false;
      } catch (e) {
        debugPrint('[AudioService] Error stopping commercial: $e');
      }
    }

    // Защита от множественных одновременных вызовов (аналогично next())
    if (_isNavigating) {
      debugPrint(
        '[AudioService] Previous navigation already in progress, will retry after current navigation',
      );
      int waitAttempts = 0;
      const int maxWaitAttempts = 60; // 60 * 50мс = 3 секунды
      while (_isNavigating && waitAttempts < maxWaitAttempts) {
        await Future.delayed(const Duration(milliseconds: 50));
        waitAttempts++;
      }
      if (_isNavigating) {
        debugPrint(
          '[AudioService] Previous navigation still in progress after ${waitAttempts * 50}ms, skipping re-entry',
        );
        return;
      }
      debugPrint(
        '[AudioService] Navigation completed after waiting ${waitAttempts * 50}ms, continuing previous() call',
      );
    }

    _isNavigating = true;
    _startNavWatchdog();
    try {
      // Используем !_isPausedByUser вместо _audioPlayer.playing:
      // при быстрых повторных нажатиях _audioPlayer.playing = false
      // (stop вызван, play ещё нет) — трек грузится но не играет.
      // _isPausedByUser = true только если пользователь явно нажал паузу.
      final wasPlaying = !_isPausedByUser;
      final currentPosition = _audioPlayer.position;

      // ВАЖНО: Для плейлиста с 1 треком (длинный микс) — всегда перемотка в начало.
      // История не помогает — там всегда тот же трек, навигация зависает.
      if (_currentShuffledTracks.length == 1) {
        debugPrint('[AudioService] Single-track playlist: seeking to start');
        await _restartCurrentTrack(wasPlaying);
        _finishPreviousNavigation();
        return;
      }

      // ЛОГИКА: Если трек только начал играть (< 2 сек) и это первый трек - перезапускаем
      final currentTrackId = _currentShuffledTracks[_currentTrackIndex].id;
      final isFirstTrackAndJustStarted =
          _playedTracksHistory.isEmpty ||
          (_playedTracksHistory.length == 1 &&
              _playedTracksHistory.last == currentTrackId &&
              (currentPosition?.inSeconds ?? 0) < 2);

      if (isFirstTrackAndJustStarted) {
        await _restartCurrentTrack(wasPlaying);
        _finishPreviousNavigation();
        return;
      }

      // Queue-driven previous (migration): очередь сама ведёт историю.
      // Старый блок истории ниже становится недостижимым (почистится отдельно).
      final prevTrack = onRequestPreviousTrack?.call();
      if (prevTrack == null) {
        debugPrint('[AudioService] Queue: no previous track — restarting current');
        await _restartCurrentTrack(wasPlaying);
        _finishPreviousNavigation();
        return;
      }
      _isHistoryNavigation = true;
      _isPausedByUser = false;
      _setMirrorFromQueue(prevTrack);
      _shouldNotifyTrackStarted = true;
      _pendingTrackId = prevTrack.id;
      onTrackSwitched?.call();
      onTrackChanged?.call();
      _updateTrackCoverPath(prevTrack).catchError((_) {});
      if (_currentPlaylist != null && _currentShuffledTracks.isNotEmpty) {
        onPlaylistReady?.call();
      }
      await Future.delayed(Duration.zero); // отдать кадр UI
      final prevPath = _getLocalPathForTrack(prevTrack);
      if (prevPath != null) {
        try {
          await _audioPlayer.stop();
          await _audioPlayer.setSource(prevPath);
          await _audioPlayer.setVolume(_normalVolume);
        } catch (e) {
          debugPrint('[AudioService] Error loading previous track audio: $e');
        }
      }
      if (wasPlaying) {
        await play();
        _fadeIn(const Duration(milliseconds: 500)).catchError(
          (e) => debugPrint('[AudioService] Error during fade-in: $e'),
        );
      } else {
        _wasPlaying = false;
      }
      _finishPreviousNavigation();
      return;
    } catch (e) {
      debugPrint('[AudioService] ERROR in previous(): $e');
      _finishPreviousNavigation();
      return;
    } finally {
      if (_isNavigating) {
        _finishPreviousNavigation();
      }
    }
  }

  /// Включать ли звук после бана трека, который НЕ играл в момент бана.
  ///
  /// ВАЖНО: раньше play() звался всегда, когда трек не играл. Но "не играл"
  /// — это не только пауза пользователя: плеер мог быть остановлен вне
  /// расписания (бан включал музыку в нерабочие часы), а бан из списка песен
  /// в попапе молча снимал паузу, которую пользователь поставил специально.
  /// Продолжаем только после паузы пользователя и только для кнопки бана
  /// на "Сейчас в эфире" — там ЧС означает "убери трек и играй дальше".
  @visibleForTesting
  static bool shouldResumeAfterBan({
    required bool wasPlaying,
    required bool isPausedByUser,
    required bool fromNowPlaying,
  }) =>
      !wasPlaying && isPausedByUser && fromNowPlaying;

  // Добавление текущего трека в черный список (оптимизированная версия)
  // [fromNowPlaying] — бан с кнопки "Сейчас в эфире" (false — из списка
  // песен попапа, см. addTrackToBlacklist).
  Future<void> addCurrentTrackToBlacklist({bool fromNowPlaying = true}) async {
    // Защита от множественных вызовов - проверяем в начале
    if (_isAddingToBlacklist) {
      debugPrint(
        '[AudioService] Already adding to blacklist, skipping duplicate call',
      );
      return;
    }

    // Дополнительная проверка: если треков нет, не обрабатываем
    if (_currentShuffledTracks.isEmpty) {
      debugPrint(
        '[AudioService] No tracks available, skipping blacklist operation',
      );
      return;
    }

    // Anti-abuse: не больше _blacklistMaxPerHour банов за скользящий час
    // (заменяет старый порог "минимум 15 треков должно остаться").
    await _throwIfBlacklistRateLimited();

    await _throwIfOfflineForBlacklist();

    // ВАЖНО: currentTrack — это чисто бухгалтерия (_currentShuffledTracks[
    // _currentTrackIndex]), а не то, что реально звучит в движке. Если в
    // момент тапа по ЧС всё ещё не разрешилась гонка индекса/движка (см.
    // recoverAfterSystemResume()/_isNavigating fix) — названием в UI могло
    // быть не то, что реально "в эфире", и бан улетал на невиновный трек,
    // а настоящий виновник продолжал играть как ни в чём не бывало.
    // syncCurrentTrackWithPlayer() — уже существующий self-healing путь
    // (использует currentSourceUri движка, чтобы поправить индекс под
    // реально играющий файл) — просто не вызывался именно здесь.
    await syncCurrentTrackWithPlayer();

    // Сохраняем текущий трек ДО установки флага, чтобы избежать race condition
    final track = currentTrack;
    if (track == null) {
      debugPrint(
        '[AudioService] Current track is null, skipping blacklist operation',
      );
      return;
    }

    // Устанавливаем флаг только после всех проверок
    _isAddingToBlacklist = true;

    try {
      final wasPlaying = _audioPlayer.playing;

      // ВАЖНО: Сначала отправляем запрос на сервер и ждем успешного ответа (201)
      // Только после успешного ответа добавляем трек в локальный черный список
      bool serverBanSuccess = false;
      if (_apiService != null && _authCode != null) {
        try {
          await _apiService!.banSong(track.id, _authCode!).timeout(
            const Duration(seconds: 8),
            onTimeout: () => throw Exception('Тайм-аут запроса на сервер (нет соединения)'),
          );
          serverBanSuccess = true;
          _recordBlacklistTimestamp();
        } catch (e) {
          throw Exception('Не удалось добавить трек в черный список на сервере: $e');
        }
      } else {
        throw Exception('Не настроен ApiService или authCode для отправки запроса на сервер');
      }

      final currentTrackNow = currentTrack;
      if (currentTrackNow?.id != track.id) {
        return;
      }

      // Удаляем трек из плейлиста
      _currentShuffledTracks.removeWhere((t) => t.id == track.id);

      if (onRemoveTrackFromMegaPlaylist != null) {
        onRemoveTrackFromMegaPlaylist!(track.id);
      }

      // ВАЖНО: В queue-driven режиме ВСЕГДА коммитим переход через
      // onRequestNextTrack (= PlaybackQueue.advance()), а не просто
      // доедаем то, что случайно осталось в зеркале [current, next?].
      // Раньше, если "next" уже был подгружен в зеркало, код crossfade'ился
      // прямо на него, ни разу не вызвав advance() — PlaybackQueue.current
      // оставался протухшим (всё ещё указывал на только что забаненный
      // трек). При следующем вызове advance() (или refill()) очередь,
      // ничего не зная о бане, могла тут же вернуть/добавить в буфер ТОТ
      // ЖЕ забаненный трек — на реальном устройстве наблюдалось буквально
      // "TRUE CROSSFADE (blacklist): <тот же трек>" сразу после его бана.
      // Это тот же коммит, что next() уже делает на каждом естественном
      // завершении трека — здесь просто применяем его последовательно.
      if (onRequestNextTrack != null) {
        final picked = await onRequestNextTrack!.call();
        if (picked != null) {
          _setMirrorFromQueue(picked);
        } else {
          _currentShuffledTracks = [];
        }
      }

      if (_currentShuffledTracks.isEmpty) {
        await _audioPlayer.stop();
        return;
      }

      if (_currentTrackIndex >= _currentShuffledTracks.length) {
        _currentTrackIndex = 0;
      }

      // CROSSFADE при добавлении в черный список (3 секунды — быстрее чем между треками)
      if (wasPlaying) {
        final nextTrack = _currentShuffledTracks[_currentTrackIndex];
        final audioSource = await _resolveTrackAudioSource(nextTrack);

        if (audioSource != null) {
          try {
            debugPrint(
              '[AudioService] ===== TRUE CROSSFADE (blacklist): ${nextTrack.title} =====',
            );

            await _audioPlayer.prepareNextTrack(audioSource);
            await _audioPlayer.executeCrossfade(
              duration: const Duration(seconds: 3),
              normalVolume: _normalVolume,
            );

            // UI уведомления
            _shouldNotifyTrackStarted = true;
            _pendingTrackId = nextTrack.id;
            onTrackSwitched?.call();
            onTrackChanged?.call();
            _updateTrackCoverPath(nextTrack).catchError((_) {});
            if (_currentPlaylist != null && _currentShuffledTracks.isNotEmpty) {
              onPlaylistReady?.call();
            }

            // Грейс-период
            _crossfadeJustCompleted = true;
            _crossfadeGraceTimer?.cancel();
            _crossfadeGraceTimer = Timer(const Duration(seconds: 2), () {
              _crossfadeJustCompleted = false;
              debugPrint('[AudioService] Crossfade grace period ended (blacklist)');
            });

            _wasPlaying = true;
            debugPrint('[AudioService] ✅ TRUE CROSSFADE (blacklist) completed');
          } catch (e) {
            debugPrint(
              '[AudioService] Crossfade failed for blacklist: $e, falling back to regular switch',
            );
            // Fallback: обычное переключение
            await _setCurrentTrackQuick(_currentTrackIndex);
            await playWithFadeIn(const Duration(milliseconds: 4500));
            _wasPlaying = true;
          }
        } else {
          // Нет аудио источника — обычное переключение
          await _setCurrentTrackQuick(_currentTrackIndex);
          await playWithFadeIn(const Duration(milliseconds: 4500));
          _wasPlaying = true;
        }
      } else {
        // Не играл. ЧС с кнопки "Сейчас в эфире" на паузе — это «убери трек
        // и играй дальше»: раньше плеер молча оставался на следующем треке
        // без звука (наблюдалось на телефоне). Но только после паузы
        // пользователя — см. shouldResumeAfterBan.
        await _setCurrentTrackQuick(_currentTrackIndex);
        if (shouldResumeAfterBan(
          wasPlaying: wasPlaying,
          isPausedByUser: _isPausedByUser,
          fromNowPlaying: fromNowPlaying,
        )) {
          await play();
        }
      }
    } catch (e) {
      debugPrint('[AudioService] Error adding to blacklist: $e');
      rethrow;
    } finally {
      _isAddingToBlacklist = false;
    }
  }

  // Добавление ПРОИЗВОЛЬНОГО трека (по id) в черный список — для кнопки в
  // списке песен попапа плейлиста, где трек не обязательно сейчас играет.
  // Если это всё же текущий трек — делегируем в addCurrentTrackToBlacklist(),
  // чтобы сохранить её кроссфейд/переключение; для остальных треков просто
  // баним на сервере и убираем из мега-плейлиста, не трогая воспроизведение.
  Future<void> addTrackToBlacklist(int trackId) async {
    // ВАЖНО: тот же self-heal, что и в addCurrentTrackToBlacklist() — эта
    // проверка решает, по какому пути банить, и на устаревшем currentTrack
    // могла и ошибочно решить, что кликнутый в списке трек сейчас играет
    // (роутинг в кроссфейд-ветку), и наоборот. syncCurrentTrackWithPlayer()
    // дёшев (no-op если нечего поправлять) и убирает этот edge case.
    await syncCurrentTrackWithPlayer();
    if (currentTrack?.id == trackId) {
      return addCurrentTrackToBlacklist(fromNowPlaying: false);
    }

    if (_isAddingToBlacklist) {
      debugPrint(
        '[AudioService] Already adding to blacklist, skipping duplicate call',
      );
      return;
    }

    // Anti-abuse: не больше _blacklistMaxPerHour банов за скользящий час.
    await _throwIfBlacklistRateLimited();

    await _throwIfOfflineForBlacklist();

    _isAddingToBlacklist = true;
    try {
      if (_apiService != null && _authCode != null) {
        try {
          await _apiService!.banSong(trackId, _authCode!).timeout(
            const Duration(seconds: 8),
            onTimeout: () => throw Exception('Тайм-аут запроса на сервер (нет соединения)'),
          );
          _recordBlacklistTimestamp();
        } catch (e) {
          throw Exception('Не удалось добавить трек в черный список на сервере: $e');
        }
      } else {
        throw Exception('Не настроен ApiService или authCode для отправки запроса на сервер');
      }

      _currentShuffledTracks.removeWhere((t) => t.id == trackId);
      onRemoveTrackFromMegaPlaylist?.call(trackId);
    } catch (e) {
      debugPrint('[AudioService] Error adding track $trackId to blacklist: $e');
      rethrow;
    } finally {
      _isAddingToBlacklist = false;
    }
  }

  // Обновление списка активных плейлистов (для внешнего использования)
  void updateActivePlaylists(List<Playlist> activePlaylists) {
    _currentActivePlaylists = List.from(activePlaylists);
    debugPrint(
      '[AudioService] Updated active playlists: ${activePlaylists.length} playlists',
    );
    for (final playlist in activePlaylists) {
      debugPrint('[AudioService] - Active: ${playlist.name}');
    }
  }

  // Геттеры
  Playlist? get currentPlaylist => _currentPlaylist;
  List<Playlist> get currentActivePlaylists => _currentActivePlaylists;
  String get currentPlaylistName {
    if (_currentActivePlaylists.isEmpty) {
      // Если нет активных плейлистов, возвращаем пустую строку
      // так как в этом случае плеер не отображается
      return '';
    }
    if (_currentActivePlaylists.length == 1)
      return _currentActivePlaylists.first.name;
    return 'Микс (${_currentActivePlaylists.length} плейлистов)';
  }

  List<Track> get currentShuffledTracks => _currentShuffledTracks;
  int get currentTrackIndex => _currentTrackIndex;
  Track? get currentTrack {
    // УДАЛЕНО: Логика замены трека на рекламный
    // Теперь всегда возвращаем обычный трек, даже во время рекламы

    // Страховка от невалидного индекса
    if (_currentShuffledTracks.isEmpty) return null;
    if (_currentTrackIndex < 0 ||
        _currentTrackIndex >= _currentShuffledTracks.length) {
      debugPrint(
        '[AudioService] WARNING: Invalid currentTrackIndex $_currentTrackIndex (max: ${_currentShuffledTracks.length}), syncing...',
      );
      // Синхронизируем асинхронно (не блокируем геттер)
      syncCurrentTrackWithPlayer();
      // Возвращаем первый трек как fallback
      return _currentShuffledTracks.isNotEmpty
          ? _currentShuffledTracks[0]
          : null;
    }

    return _currentShuffledTracks[_currentTrackIndex];
  }

  List<int> get playedTracksHistoryIds =>
      List.unmodifiable(_playedTracksHistory);
  int? get currentHistoryPosition => _historyPosition;

  bool get isPlaying => _audioPlayer.playing;
  bool get isPaused => !_audioPlayer.playing;
  bool get playing => _audioPlayer.playing;
  bool get isCrossfading => _audioPlayer.isCrossfading || _crossfadeJustCompleted;
  double get volume => _normalVolume;
  Future<void> setVolume(double v) async {
    _normalVolume = v.clamp(0.0, 1.0);
    // If a commercial is playing, the audible ad volume is computed as
    // savedMusicVolume * boost(db). When the user adjusts the global
    // volume during a commercial, update the saved music volume and
    // apply the boosted target so the ad volume follows user intent.
    if (_state.isPlayingCommercial) {
      _state.savedMusicVolume = _normalVolume;
      final gain = pow(10, _state.commercialVolumeBoostDb / 20).toDouble();
      final liveTarget = _normalVolume <= 0.0
          ? 0.0
          : (_normalVolume * gain).clamp(0.0, 3.0);
      await _audioPlayer.setVolume(liveTarget);
    } else {
      await _audioPlayer.setVolume(_normalVolume);
    }
  }

  /// Буст громкости рекламы над громкостью музыки, в НАСТОЯЩИХ dB (см.
  /// AudioServiceState.commercialVolumeBoostDb — применяется как
  /// мультипликативный коэффициент 10^(dB/20), не аддитивная прибавка).
  /// Настраивается пользователем в Настройках. Если реклама играет прямо
  /// сейчас, применяем новую громкость немедленно — не нужно ждать
  /// следующего рекламного блока.
  double get commercialVolumeBoostDb => _state.commercialVolumeBoostDb;
  set commercialVolumeBoostDb(double db) {
    _state.commercialVolumeBoostDb = db;
    debugPrint(
      '[AudioService] commercialVolumeBoostDb set to $db dB (isPlayingCommercial=${_state.isPlayingCommercial})',
    );
    if (_state.isPlayingCommercial) {
      final savedVolume = _state.savedMusicVolume ?? _state.normalVolume;
      final gain = pow(10, db / 20).toDouble();
      final liveTarget =
          savedVolume <= 0.0 ? 0.0 : (savedVolume * gain).clamp(0.0, 3.0);
      debugPrint(
        '[AudioService] Applying live commercial volume: savedVolume=$savedVolume '
        'boost=${db}dB (×${gain.toStringAsFixed(2)}) -> $liveTarget',
      );
      _audioPlayer.setVolume(liveTarget);
    }
  }
  Duration get position => _audioPlayer.position ?? Duration.zero;
  Duration get duration => _audioPlayer.duration ?? Duration.zero;

  // Возвращает just_audio PlayerState (для совместимости с существующим кодом)
  dynamic get playerState => _audioPlayer.playerState;

  Stream<Track?> get currentTrackStream {
    return Stream.periodic(
      const Duration(milliseconds: 100),
      (_) => currentTrack,
    );
  }

  Stream<Duration> get positionStream => _audioPlayer.positionStream;
  Stream<Duration?> get durationStream => _audioPlayer.durationStream;
  // Возвращаем raw just_audio PlayerState stream для совместимости с UI
  Stream<dynamic> get playerStateStream => _audioPlayer.playerStateStream;

  // ========== РЕКЛАМА ==========

  /// Проигрывание рекламных роликов.
  /// Возвращает true если реклама реально проигралась, false если пропущена
  /// (пауза, navigation, и т.д.). Caller использует это чтобы не отмечать
  /// пропущенную рекламу как "проигранную" в дедуп-карте.
  Future<bool> playCommercials(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) => _commercialManager.playCommercials(commercialTracks, commercialName);

  /// Плавное уменьшение громкости (fade out)
  // ── Volume fade (delegated to VolumeFadeController) ──
  Future<void> _fadeOut(Duration duration) => _volumeFade.fadeOut(duration);
  void _cancelFadeOut() => _volumeFade.cancelFadeOut();
  Future<void> _fadeIn(Duration duration) => _volumeFade.fadeIn(duration);
  void _cancelFadeIn() => _volumeFade.cancelFadeIn();
  Future<void> _fadeToVolume(double targetVolume, Duration duration) =>
      _volumeFade.fadeToVolume(targetVolume, duration);

  /// Проверка, проигрывается ли сейчас реклама
  bool get isPlayingCommercial => _isPlayingCommercial;

  // Геттер для проверки, восстанавливается ли трек после рекламы
  bool get isResumingAfterCommercial => _isResumingAfterCommercial;

  // Проверка, должен ли плеер автоматически воспроизводиться при переключении
  bool get shouldAutoPlay =>
      _wasPlaying && !_isPlayingCommercial && !_isPausedByUser;

  // Геттер для проверки, поставлен ли плеер на паузу пользователем
  bool get isPausedByUser => _isPausedByUser;

  /// Сбросить флаг "пользователь поставил паузу".
  /// Вызывается когда расписание переходит из неактивного в активное —
  /// старое намерение паузы было в другом контексте (нет расписания).
  void clearPausedByUser() {
    if (_isPausedByUser) {
      debugPrint('[AudioService] Clearing isPausedByUser — schedule became active');
      _isPausedByUser = false;
    }
  }

  /// Восстановление после тихого зависания: playing=false, пользователь не паузил.
  /// Пробует простой play(), при неудаче — полный reinit через recoverAfterSystemResume.
  Future<void> _forceRecoverFromSilentFreeze() async {
    if (_isNavigating) return;
    _isNavigating = true;
    try {
      debugPrint('[AudioService] Silent freeze recovery: calling play()');
      await _audioPlayer.play();
      await Future.delayed(const Duration(milliseconds: 500));
      if (!_audioPlayer.playing && _wasPlaying && !_isPausedByUser) {
        debugPrint('[AudioService] Silent freeze recovery: play() failed, doing full reinit');
        _isNavigating = false;
        await recoverAfterSystemResume(forceFullReinit: true);
      }
    } catch (e) {
      debugPrint('[AudioService] Silent freeze recovery error: $e — doing full reinit');
      _isNavigating = false;
      try { await recoverAfterSystemResume(forceFullReinit: true); } catch (_) {}
    } finally {
      _isNavigating = false;
    }
  }

  /// Восстановление после пробуждения ПК из сна / разлогина Windows.
  /// SoLoud C++ движок может быть уничтожен ОС — сбрасываем флаг инита,
  /// перезагружаем источник и возобновляем воспроизведение если нужно.
  ///
  /// [forceFullReinit] — принудительный reinit даже если движок сообщает что жив.
  /// Используется из _forceRecoverFromSilentFreeze: если play() не помог,
  /// значит MINIAUDIO backend сломан несмотря на mInited=true.
  Future<void> recoverAfterSystemResume({bool forceFullReinit = false}) async {
    debugPrint('[AudioService] recoverAfterSystemResume called (forceFullReinit=$forceFullReinit)');

    // ВАЖНО: _isNavigating здесь раньше сбрасывался БЕЗУСЛОВНО и немедленно —
    // рассчитано на случай, когда флаг застрял ИЗ-ЗА сна (finally-блок
    // кроссфейда/навигации не успел выполниться). Но пробуждение системы и
    // плановый тик расписания (ScheduleService) могут сработать практически
    // одновременно — если именно в этот момент уже идёт ДРУГОЙ, живой и
    // реально выполняющийся переход трека (next()/_switchToPlaylist() и т.п.,
    // которые тоже держат _isNavigating), безусловный сброс здесь срывал его
    // прямо на лету: эта функция сразу же дальше сама читает
    // _currentShuffledTracks[_currentTrackIndex] и зовёт setSource()/play()
    // на том же движке — гонка той же природы, что чинили в ba90299, только
    // в обход его guard'ов (_isSwitchingPlaylist/suppressAutoStartOnInit),
    // которые про recoverAfterSystemResume() ничего не знают. Отсюда
    // "играет один трек — показывается другой" именно "после сна".
    // Короткое ожидание (как в next()/previous()) даёт реальному переходу
    // договорить и снять флаг самому; если за это время не снялся — он
    // действительно "висит" из-за сна, и тогда форсируем сброс как раньше.
    if (_isNavigating) {
      debugPrint('[AudioService] Recovery: navigation in progress, waiting briefly before resetting');
      int waitAttempts = 0;
      const int maxWaitAttempts = 20; // 20 * 50мс = 1 секунда
      while (_isNavigating && waitAttempts < maxWaitAttempts) {
        await Future.delayed(const Duration(milliseconds: 50));
        waitAttempts++;
      }
      if (!_isNavigating) {
        debugPrint('[AudioService] Recovery: in-flight navigation completed on its own after ${waitAttempts * 50}ms');
      }
    }

    // Сбрасываем флаги которые могли застрять из-за прерывания сном.
    // (finally-блоки кроссфейда/навигации не успевают выполниться при sleep)
    _navigationWatchdogTimer?.cancel(); // отменяем watchdog ДО сброса _isNavigating
    _navigationWatchdogTimer = null;    // чтобы он не сработал после пробуждения
    _isNavigating = false;
    _crossfadeJustCompleted = false;
    _crossfadeGraceTimer?.cancel();
    _crossfadeGraceTimer = null;
    _autoCrossfadeTriggered = false;
    _isCheckingCompletion = false;
    _completionGuardTimer?.cancel();
    _completionGuardTimer = null;
    _silentFreezeStartTime = null;
    debugPrint('[AudioService] Recovery: stuck guards reset');

    if (_currentShuffledTracks.isEmpty ||
        _currentTrackIndex >= _currentShuffledTracks.length) {
      debugPrint('[AudioService] No current track — skipping recovery');
      return;
    }

    // resetInitializationFlag() обнаруживает только полную гибель движка
    // (когда ОС уничтожает процесс, например при hibernate).
    // После долгого сна SoLoud.mInited может оставаться true, но MINIAUDIO
    // бэкенд сломан — тогда resetInitializationFlag() возвращает false.
    //
    // Стратегия:
    //   • Движок "погиб" (mInited=false) → всегда recovery
    //   • Движок "жив" + плеер играл → stuck detector обработает через 3с
    //   • Движок "жив" + плеер на паузе → recovery всегда: прерывать нечего,
    //     но после долгого сна стейл-хэндл/источник нужно пересоздать,
    //     иначе кнопка play не сработает
    final engineDied = _audioPlayer.resetInitializationFlag();
    final wasPaused = _isPausedByUser;

    if (!engineDied && !wasPaused && !forceFullReinit) {
      // Плеер играл и движок числится живым — stuck detector обнаружит
      // заморозку (если MINIAUDIO сломан) и сам сделает recovery через ~3с.
      debugPrint('[AudioService] Recovery: engine alive, playing — stuck detector will handle if needed');
      return;
    }

    if (!engineDied && !wasPaused && forceFullReinit) {
      // play() не помог (stuck detector уже пробовал) — MINIAUDIO сломан несмотря
      // на mInited=true. Форсируем полный reinit.
      debugPrint('[AudioService] Recovery: engine reports alive but play() failed — forcing reinit (MINIAUDIO likely broken)');
    } else if (!engineDied && wasPaused) {
      // Плеер был на паузе и движок "жив". После долгого сна хэндл/источник
      // могут быть невалидны (MINIAUDIO сбросил устройство), но mInited=true.
      // forceReinit() ниже сделает deinit+reinit для чистого старта.
      debugPrint('[AudioService] Recovery: engine alive but paused — forcing reinit to clear stale handle');
    } else {
      debugPrint('[AudioService] Recovery: engine died — full recovery');
    }

    final track = _currentShuffledTracks[_currentTrackIndex];

    // Sync lookup first; if not found, fall back to async cache lookup.
    // Never use track.url as audio source — streaming causes noise when the
    // HTTP buffer runs out (typically after ~55 s).
    String? trackPath = _trackResolver.getLocalPathForTrack(track) ??
        track.localPath;
    if (trackPath == null && _cacheService != null) {
      trackPath = await _cacheService!.getTrackLocalPath(track.id);
      if (trackPath != null) {
        _localPathsCache[track.id] = trackPath;
        debugPrint('[AudioService] Recovery: found track path via CacheService: $trackPath');
      }
    }
    if (trackPath == null) {
      debugPrint('[AudioService] Recovery: no local file for "${track.title}" — skipping, next track will be loaded on play');
      return;
    }

    final savedPosition = _audioPlayer.position ?? Duration.zero;
    debugPrint('[AudioService] Recovery: reloading "${track.title}" at ${savedPosition.inSeconds}s (wasPaused=$wasPaused)');
    try {
      // Принудительный deinit перед reinit — гарантирует чистый старт
      // даже если движок числился живым (после долгого сна)
      _audioPlayer.forceReinit();

      await _audioPlayer.setSource(trackPath);
      await _audioPlayer.setVolume(_normalVolume);

      if (!wasPaused) {
        debugPrint('[AudioService] Recovery: resuming playback');
        await _audioPlayer.play();
        _wasPlaying = true;
        if (savedPosition > Duration.zero) {
          await _audioPlayer.seek(savedPosition);
          debugPrint('[AudioService] Recovery: seeked to ${savedPosition.inSeconds}s');
        }
      } else {
        // Создаём хэндл через play(), перематываем, ставим паузу
        await _audioPlayer.play();
        if (savedPosition > Duration.zero) {
          await _audioPlayer.seek(savedPosition);
          debugPrint('[AudioService] Recovery: seeked to ${savedPosition.inSeconds}s');
        }
        await _audioPlayer.pause();
        debugPrint('[AudioService] Recovery: staying paused at ${savedPosition.inSeconds}s');
      }
    } catch (e) {
      debugPrint('[AudioService] Recovery failed: $e');
    }
  }

  /// Плавное уменьшение громкости (публичный метод)
  Future<void> fadeOut(Duration duration) => _volumeFade.fadeOut(duration);

  /// Плавное увеличение громкости (публичный метод)
  Future<void> fadeIn(Duration duration) => _volumeFade.fadeIn(duration);

  // ── Android Foreground Service ──────────────────────────────────────────────

  static const _androidChannel = MethodChannel('com.example.music_player_v3/audio');
  bool _foregroundServiceRunning = false;

  void _updateAndroidForegroundService(bool isPlaying) {
    if (isPlaying && !_foregroundServiceRunning) {
      _foregroundServiceRunning = true;
      final title = currentTrack?.title ?? 'Music Player';
      _androidChannel.invokeMethod('startForeground', {'title': title}).catchError((e) {
        debugPrint('[AudioService] startForeground error: $e');
        _foregroundServiceRunning = false;
      });
    }
    // ВАЖНО: НЕ останавливаем foreground service при паузе —
    // без него Android может убить Flutter-процесс и пересобрать всё с нуля.
    // Сервис останавливается только при dispose() приложения.
  }

  void stopAndroidForegroundService() {
    if (_foregroundServiceRunning) {
      _foregroundServiceRunning = false;
      _androidChannel.invokeMethod('stopForeground').catchError((e) {
        debugPrint('[AudioService] stopForeground error: $e');
      });
    }
  }

  // Освобождение ресурсов
  void dispose() {
    _stopRefreshTracksTimer();
    _crossfadeGraceTimer?.cancel();
    _silentFreezeStartTime = null;
    _wasPlaying = false;
    _isPausedByUser = false;
    _playingStateSubscription?.cancel();
    _playingStateSubscription = null;
    _volumeFade.dispose();
    _audioPlayer.dispose();
    if (Platform.isAndroid) stopAndroidForegroundService();
  }

  // --- ЭТОТ МЕТОД синхронизирует _currentTrackIndex с реально играющим аудиофайлом ---
  Future<void> syncCurrentTrackWithPlayer() async {
    try {
      if (_currentShuffledTracks.isEmpty) return;
      // Пропускаем sync во время навигации: just_audio ещё воспроизводит старый трек
      if (_isNavigating) {
        debugPrint('[AudioService] SYNC: skipped during navigation');
        return;
      }

      // Получаем путь текущего source (через абстракцию)
      final sourceUri = _audioPlayer.currentSourceUri;
      if (sourceUri == null || sourceUri.isEmpty) {
        debugPrint('[AudioService] SYNC: No playing URI available');
        return;
      }

      final normalizedPlaying = _normalizePath(sourceUri);
      debugPrint('[AudioService] SYNC: Playing path = $normalizedPlaying');

      // Находим соответствующий трек в _currentShuffledTracks
      int found = _currentTrackIndex; // дефолтно не меняем индекс
      bool matched = false;

      for (int i = 0; i < _currentShuffledTracks.length; i++) {
        final t = _currentShuffledTracks[i];
        final path = _getLocalPathForTrack(t);
        if (path != null) {
          final normalizedTrack = _normalizePath(path);
          if (normalizedPlaying == normalizedTrack) {
            found = i;
            matched = true;
            debugPrint(
              '[AudioService] SYNC MATCH: index=$i, track=${t.title} (ID: ${t.id})',
            );
            break;
          }
        }
      }

      if (!matched) {
        debugPrint(
          '[AudioService] SYNC: No match found, keeping index $_currentTrackIndex',
        );
        // Если не нашли, проверяем что текущий индекс валидный
        if (_currentTrackIndex >= _currentShuffledTracks.length) {
          debugPrint(
            '[AudioService] SYNC: Current index $_currentTrackIndex out of bounds, correcting to 0',
          );
          _currentTrackIndex = 0;
          onTrackChanged?.call();
        }
      } else if (found != _currentTrackIndex) {
        debugPrint(
          '[AudioService] SYNC: Correcting _currentTrackIndex ${_currentTrackIndex} → ${found} to match current playing source',
        );
        _currentTrackIndex = found;
        onTrackChanged?.call(); // явно уведомим UI
      } else {
        debugPrint(
          '[AudioService] SYNC: Index already correct ($_currentTrackIndex)',
        );
      }
    } catch (e) {
      debugPrint('[AudioService] ERROR in syncCurrentTrackWithPlayer: $e');
    }
  }

  /// Нормализует путь для корректного сравнения (убирает file:// префикс, приводит слеши)
  static String _normalizePath(String path) {
    var normalized = path;
    // Убираем file:/// или file://
    if (normalized.startsWith('file:///')) {
      normalized = normalized.substring(8); // file:///C:/... -> C:/...
    } else if (normalized.startsWith('file://')) {
      normalized = normalized.substring(7);
    }
    // Декодируем URL-encoded символы (%20 -> пробел и т.д.)
    normalized = Uri.decodeFull(normalized);
    // Приводим все слеши к единому формату
    normalized = normalized.replaceAll('\\', '/');
    // Убираем trailing slash
    if (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized.toLowerCase();
  }
}
