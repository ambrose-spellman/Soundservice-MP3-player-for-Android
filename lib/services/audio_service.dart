import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:flutter/foundation.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import 'blacklist_service.dart';
import 'cache_service.dart' hide debugPrint;
import 'api_service.dart';
import '../utils/logging_config.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart';
import 'audio/controllers/crossfade_controller.dart';

class AudioPlayerService {
  final CrossfadeController _audioPlayer = CrossfadeController();
  Playlist? _currentPlaylist;
  List<Playlist> _currentActivePlaylists = []; // Список активных плейлистов
  List<Track> _currentShuffledTracks = [];
  int _currentTrackIndex = 0;

  // Кеш локальных путей для треков
  final Map<int, String> _localPathsCache = {};

  // Callback для уведомления о начале воспроизведения трека
  Function(int)? onTrackStarted;

  // Callback для уведомления о завершении трека
  Function()? onTrackCompleted;

  // Callback для уведомления о том, что все треки заблокированы
  Function(Playlist?)? onAllTracksBlacklisted;

  // Callback для уведомления об изменении текущего трека (включая рекламу)
  Function()? onTrackChanged;

  // Callback для уведомления UI о смене трека (вызывается сразу при смене)
  Function()? onTrackSwitched;

  // Callback для уведомления о смене плейлиста (для обновления UI)
  Function()? onPlaylistChanged;

  // Callback для уведомления о готовности плейлиста (для активации кнопок)
  Function()? onPlaylistReady;

  // Callback для проверки активных плейлистов при завершении треков
  Function()? onCheckActivePlaylists;

  // Callback для переключения на следующий активный плейлист
  Function()? onSwitchToNextPlaylist;

  // Callback для получения оригинального плейлиста
  Function(int playlistId)? onGetOriginalPlaylist;

  // Callback для удаления трека из мега-плейлиста (при добавлении в черный список)
  Function(int trackId)? onRemoveTrackFromMegaPlaylist;

  BlacklistService? _blacklistService;
  CacheService? _cacheService;
  ApiService? _apiService;
  String? _authCode; // Код авторизации для отправки треков на сервер
  Timer? _refreshTracksTimer;

  // Реклама
  bool _isPlayingCommercial = false;
  bool _isResumingAfterCommercial =
      false; // Флаг восстановления трека после рекламы
  DateTime?
  _resumeStartTime; // Время начала восстановления для защиты от зависания
  double _normalVolume = 1.0; // Нормальная громкость музыки
  double? _savedMusicVolume; // Сохраненная громкость музыки перед рекламой

  // Предварительная подготовка к переключению плейлистов
  bool _isPreparingNextPlaylist = false;

  // Защита от множественных вызовов добавления в черный список
  bool _isAddingToBlacklist = false;

  // Защита от множественных вызовов refilterCurrentPlaylist
  bool _isRefiltering = false;

  // Защита от множественных вызовов previous/next
  bool _isNavigating = false;
  final List<int> _playedTracksHistory = [];
  final Map<int, Track> _historyTrackSnapshots = {};
  static const int _historySnapshotLimit = 300;
  ProcessingState? _lastLoggedProcessingState;
  bool? _lastLoggedPlayingState;
  StreamSubscription<bool>? _playingStateSubscription;
  // Последний отправленный статус канала ("active" / "inactive")
  String? _lastSentChannelStatus;

  // Таймеры для fade-эффектов (чтобы можно было отменить)
  Timer? _fadeOutTimer;
  Timer? _fadeInTimer;
  bool _isFadingOut = false;
  bool _isFadingIn = false;

  // Флаг авто-crossfade (предотвращает повторное срабатывание)
  bool _autoCrossfadeTriggered = false;
  Playlist? _preparedNextPlaylist;
  List<Track>? _preparedShuffledTracks;
  Timer? _preparationTimer;

  // История проигранных треков (для правильной работы кнопки "назад")
  // История хранит ID проигранных треков (не индексы!) для стабильности при обновлении мега-плейлиста
  // Индекс текущей позиции в истории (для навигации назад/вперед)
  // Если null, значит мы находимся в "конце" истории (на самом последнем проигранном треке)
  int? _historyPosition;

  // Вспомогательный метод для условного логирования буфера
  void _logBuffer(String message) {
    LoggingConfig.logBuffer(message);
  }

  void _storeHistorySnapshot(Track track) {
    final resolvedLocalPath = _getLocalPathForTrack(track) ?? track.localPath;
    final snapshot = track.copyWith(
      localPath: resolvedLocalPath,
      localCoverPath: track.localCoverPath,
    );
    _historyTrackSnapshots[track.id] = snapshot;
    _pruneHistorySnapshots();
  }

  void _pruneHistorySnapshots() {
    if (_historyTrackSnapshots.length <= _historySnapshotLimit) {
      return;
    }

    final historySet = _playedTracksHistory.toSet();
    final removable = <int>[];

    for (final entryId in _historyTrackSnapshots.keys) {
      if (!historySet.contains(entryId)) {
        removable.add(entryId);
      }
    }

    for (final trackId in removable) {
      if (_historyTrackSnapshots.length <= _historySnapshotLimit) {
        return;
      }
      _historyTrackSnapshots.remove(trackId);
    }

    if (_historyTrackSnapshots.length <= _historySnapshotLimit) {
      return;
    }

    for (final trackId in _playedTracksHistory) {
      if (_historyTrackSnapshots.length <= _historySnapshotLimit) {
        break;
      }
      _historyTrackSnapshots.remove(trackId);
    }
  }

  Future<Track?> _resolveHistoryTrack(int trackId) async {
    Track? snapshot = _historyTrackSnapshots[trackId];
    String? localPath = snapshot?.localPath ?? _localPathsCache[trackId];

    if (localPath == null && _cacheService != null) {
      try {
        localPath = await _cacheService!.getTrackLocalPath(trackId);
        if (localPath != null) {
          _localPathsCache[trackId] = localPath;
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error resolving local path for history track $trackId: $e',
        );
      }
    }

    if (localPath != null) {
      final file = File(localPath);
      if (!await file.exists() || await file.length() == 0) {
        debugPrint(
          '[AudioService] Local file for history track $trackId is missing or empty: $localPath',
        );
        localPath = null;
      }
    }

    if (snapshot != null) {
      return snapshot.copyWith(localPath: localPath ?? snapshot.localPath);
    }

    if (localPath != null && _cacheService != null) {
      try {
        final cachedTrack = await _cacheService!.loadCachedTrack(trackId);
        if (cachedTrack != null) {
          return Track(
            id: cachedTrack.id,
            title: cachedTrack.title,
            artist: cachedTrack.artist,
            url: cachedTrack.url,
            coverUrl: cachedTrack.coverUrl,
            duration: cachedTrack.duration,
            localPath: localPath,
            localCoverPath: cachedTrack.coverPath,
          );
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error loading cached track for history $trackId: $e',
        );
      }
    }

    return null;
  }

  Future<String?> _ensureTrackLocalFile(Track track) async {
    String? localPath = _getLocalPathForTrack(track) ?? track.localPath;

    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists()) {
        final fileSize = await file.length();
        // ВАЖНО: Строгая проверка целостности файла
        // Файл должен быть минимум 10 KB (защита от неполных файлов)
        if (fileSize >= 10240) {
          // Если есть метаданные - проверяем через isAudioValid
          final cachedTrack = await _cacheService?.loadCachedTrack(track.id);
          if (cachedTrack != null) {
            final isValid = await cachedTrack.isAudioValid();
            if (isValid) {
              _localPathsCache[track.id] = localPath;
              debugPrint(
                '[AudioService] ✅ Track file validated: ${track.id} (${cachedTrack.expectedAudioSize ?? fileSize} bytes)',
              );
              return localPath;
            } else {
              debugPrint(
                '[AudioService] ⚠️ Track file invalid (will be re-downloaded): ${track.id}',
              );
              // Удаляем невалидный файл
              try {
                await file.delete();
                _localPathsCache.remove(track.id);
                _historyTrackSnapshots.remove(track.id);
              } catch (e) {
                debugPrint('[AudioService] Error deleting invalid file: $e');
              }
            }
          } else {
            // Нет метаданных, но файл достаточно большой - используем его
            _localPathsCache[track.id] = localPath;
            debugPrint(
              '[AudioService] Track file found (no metadata): ${track.id} ($fileSize bytes)',
            );
            return localPath;
          }
        } else {
          debugPrint(
            '[AudioService] ⚠️ Track file too small (incomplete): ${track.id} ($fileSize bytes, minimum: 10240 bytes)',
          );
          // Удаляем неполный файл
          try {
            await file.delete();
            _localPathsCache.remove(track.id);
            _historyTrackSnapshots.remove(track.id);
          } catch (e) {
            debugPrint('[AudioService] Error deleting incomplete file: $e');
          }
        }
      } else {
        _localPathsCache.remove(track.id);
      }
    }

    // Пытаемся получить файл через CacheService
    if (_cacheService != null) {
      try {
        final cachedPath = await _cacheService!.getTrackLocalPath(track.id);
        if (cachedPath != null) {
          final file = File(cachedPath);
          if (await file.exists()) {
            final fileSize = await file.length();
            // ВАЖНО: Проверяем, что файл полный (минимум 10 KB)
            if (fileSize >= 10240) {
              // Проверяем через isAudioValid если есть метаданные
              final cachedTrack = await _cacheService!.loadCachedTrack(
                track.id,
              );
              bool isValid = true;
              if (cachedTrack != null) {
                isValid = await cachedTrack.isAudioValid();
                if (!isValid) {
                  debugPrint(
                    '[AudioService] ⚠️ Track file from cache is invalid: ${track.id}',
                  );
                  // Удаляем невалидный файл
                  try {
                    await file.delete();
                    _localPathsCache.remove(track.id);
                    _historyTrackSnapshots.remove(track.id);
                  } catch (e) {
                    debugPrint(
                      '[AudioService] Error deleting invalid file: $e',
                    );
                  }
                  return null;
                }
              }
              if (isValid) {
                _localPathsCache[track.id] = cachedPath;
                debugPrint(
                  '[AudioService] ✅ Track file from cache validated: ${track.id} (${cachedTrack?.expectedAudioSize ?? fileSize} bytes)',
                );
                return cachedPath;
              }
            } else {
              debugPrint(
                '[AudioService] ⚠️ Track file from cache too small (incomplete): ${track.id} ($fileSize bytes)',
              );
            }
          }
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error ensuring local file for track ${track.id}: $e',
        );
      }
    }

    return null;
  }

  // Начало предварительной подготовки к переключению плейлиста
  void _startPlaylistPreparation() {
    if (_isPreparingNextPlaylist) {
      debugPrint('[AudioService] Playlist preparation already in progress');
      _finishPreviousNavigation();
      return;
    }

    _isPreparingNextPlaylist = true;
    debugPrint('[AudioService] 🚀 Starting smooth playlist preparation...');

    // Уведомляем ScheduleService о необходимости подготовки следующего плейлиста
    onSwitchToNextPlaylist?.call();
  }

  // Установка подготовленного плейлиста для плавного переключения
  void setPreparedPlaylist(Playlist playlist, List<Track> shuffledTracks) {
    _preparedNextPlaylist = playlist;
    _preparedShuffledTracks = shuffledTracks;
    debugPrint(
      '[AudioService] ✅ Prepared playlist: ${playlist.name} with ${shuffledTracks.length} tracks',
    );
  }

  // Плавное переключение на подготовленный плейлист
  Future<void> _switchToPreparedPlaylist([bool wasPlaying = true]) async {
    if (_preparedNextPlaylist == null || _preparedShuffledTracks == null) {
      debugPrint(
        '[AudioService] No prepared playlist available for smooth switch',
      );
      return;
    }

    debugPrint(
      '[AudioService] 🎵 SMOOTH SWITCHING to prepared playlist: ${_preparedNextPlaylist!.name}',
    );

    // Останавливаем текущий трек
    try {
      await _audioPlayer.stop();
      _wasPlaying = false; // Сбрасываем флаг при остановке
      debugPrint('[AudioService] Stopped current track for smooth switch');
    } catch (e) {
      debugPrint('[AudioService] Error stopping track for smooth switch: $e');
    }

    // Устанавливаем подготовленный плейлист
    _currentPlaylist = _preparedNextPlaylist!;
    _currentShuffledTracks = _preparedShuffledTracks!;
    _currentTrackIndex = 0;
    _tracksPlayedFromCurrentPlaylist = 0;

    // ВАЖНО: Уведомляем ScheduleService о смене плейлиста для обновления UI
    debugPrint(
      '[AudioService] Notifying ScheduleService about playlist change to: ${_currentPlaylist!.name}',
    );
    onPlaylistChanged?.call();

    // ВАЖНО: Уведомляем ScheduleService о готовности плейлиста для активации кнопок
    debugPrint(
      '[AudioService] Notifying ScheduleService about playlist readiness',
    );
    onPlaylistReady?.call();

    // Генерируем новое случайное количество треков
    _generateRandomTrackCount();

    // Устанавливаем первый трек
    if (_currentShuffledTracks.isNotEmpty) {
      await _setCurrentTrack(0, 0, false, true, false);
      debugPrint(
        '[AudioService] ✅ Smooth switch completed to: ${_currentPlaylist!.name}',
      );
      debugPrint(
        '[AudioService] Current track index: $_currentTrackIndex, total tracks: ${_currentShuffledTracks.length}',
      );

      // ВАЖНО: Уведомляем UI о смене плейлиста и трека
      onTrackSwitched?.call();
      debugPrint(
        '[AudioService] Notified UI about playlist switch to: ${_currentPlaylist!.name}',
      );

      // ВАЖНО: Автоматически запускаем воспроизведение если плеер был в состоянии воспроизведения
      if (wasPlaying) {
        debugPrint(
          '[AudioService] Was playing before switch, starting playback...',
        );
        await play(true); // Используем быстрый режим для плавности
        debugPrint('[AudioService] Auto-started playing after smooth switch');
      } else {
        debugPrint(
          '[AudioService] Was not playing before switch, skipping auto-play',
        );
      }
    } else {
      debugPrint('[AudioService] No tracks available in prepared playlist');
    }

    // Очищаем подготовленные данные
    _preparedNextPlaylist = null;
    _preparedShuffledTracks = null;
    _isPreparingNextPlaylist = false;
  }

  // Проверка необходимости предварительной подготовки плейлиста
  void _checkForPlaylistPreparation(Duration position) {
    // Проверяем только если играет музыка (не реклама) и есть текущий трек
    if (_isPlayingCommercial || _currentShuffledTracks.isEmpty) return;

    // Проверяем, нужно ли переключиться на следующий плейлист
    if (_tracksPlayedFromCurrentPlaylist >= _maxTracksPerPlaylist - 1) {
      // Если это последний трек в плейлисте, начинаем подготовку за 15 секунд до конца
      final currentTrack = _currentShuffledTracks[_currentTrackIndex];
      // ВАЖНО: Используем duration из плеера, если доступен, иначе из трека
      // Это гарантирует корректное определение завершения трека
      final playerDuration = _audioPlayer.duration;
      final trackDuration =
          playerDuration != null && playerDuration > Duration.zero
          ? playerDuration
          : Duration(seconds: currentTrack.duration);
      final remainingTime = trackDuration - position;

      if (remainingTime.inSeconds <= 15 && !_isPreparingNextPlaylist) {
        debugPrint(
          '[AudioService] ⏰ Starting playlist preparation: ${remainingTime.inSeconds}s remaining',
        );
        _startPlaylistPreparation();
      }
    }
  }

  // Генерация случайного количества треков для воспроизведения из плейлиста (1-5)
  void _generateRandomTrackCount() {
    final random = Random();
    _maxTracksPerPlaylist = random.nextInt(5) + 1; // От 1 до 5 треков
    _tracksPlayedFromCurrentPlaylist = 0; // Сбрасываем счетчик
    debugPrint(
      '[AudioService] 🎲 RANDOM TRACK COUNT: Will play $_maxTracksPerPlaylist tracks from current playlist',
    );
  }

  // Логирование текущего состояния плеера
  void _logCurrentState() {
    if (_currentPlaylist != null) {
      debugPrint('[AudioService] ===== CURRENT STATE =====');
      debugPrint(
        '[AudioService] 🎵 CURRENT PLAYLIST: ${_currentPlaylist!.name}',
      );
      debugPrint(
        '[AudioService] 🎲 RANDOM LIMIT: $_maxTracksPerPlaylist tracks',
      );
      debugPrint(
        '[AudioService] Active playlists: ${_currentActivePlaylists.length}',
      );
      for (final playlist in _currentActivePlaylists) {
        debugPrint('[AudioService] - Active: ${playlist.name}');
      }

      if (_currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        final currentTrack = _currentShuffledTracks[_currentTrackIndex];
        debugPrint(
          '[AudioService] Current track: ${currentTrack.title} (ID: ${currentTrack.id})',
        );
        debugPrint(
          '[AudioService] Track index: $_currentTrackIndex/${_currentShuffledTracks.length}',
        );
        debugPrint(
          '[AudioService] 🎵 TRACKS PROGRESS: $_tracksPlayedFromCurrentPlaylist/$_maxTracksPerPlaylist (random limit)',
        );
      } else {
        debugPrint('[AudioService] No current track or invalid index');
      }

      debugPrint('[AudioService] Player playing: ${_audioPlayer.playing}');
      debugPrint('[AudioService] Player state: ${_audioPlayer.playerState}');
      debugPrint('[AudioService] =========================');
    } else {
      debugPrint('[AudioService] No current playlist set');
    }
  }

  // Флаг для предотвращения двойного вызова setPlaylist
  bool _isSettingPlaylist = false;

  // Флаг для отслеживания необходимости уведомления о начале трека
  bool _shouldNotifyTrackStarted = false;
  int? _pendingTrackId;

  // Флаг для отслеживания навигации по истории (чтобы не добавлять трек в историю дважды)
  bool _isHistoryNavigation = false;

  // Логика переключения между плейлистами
  int _tracksPlayedFromCurrentPlaylist = 0;
  int _maxTracksPerPlaylist = 0; // Будет установлено рандомно (1-5)

  // Фоновое воспроизведение (удалено)
  // BackgroundAudioHandler? _backgroundHandler;
  bool _wasPlaying = false; // Флаг для отслеживания состояния воспроизведения
  bool _isPausedByUser =
      false; // Флаг для отслеживания явной паузы пользователем

  // Переменная для отслеживания завершения трека через positionStream
  bool _isCheckingCompletion = false;
  Duration? _lastPositionSnapshot;
  DateTime? _lastPositionSnapshotTime;
  Timer? _completionGuardTimer;

  // Флаг для отслеживания активного перетаскивания слайдера
  bool _isSeeking = false;
  DateTime? _lastSeekTime;
  Timer? _seekCompleteTimer;

  // Защита от неожиданных переходов в loading состояние во время воспроизведения
  ProcessingState? _lastProcessingState;
  DateTime? _lastLoadingTransitionTime;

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

    // ВАЖНО: Если флаг восстановления установлен, но трек завершился,
    // это означает, что восстановленный трек закончился - нужно переключиться на следующий
    // Также проверяем таймаут - если флаг установлен слишком долго (больше 30 секунд), сбрасываем его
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
      } else {
        debugPrint(
          '[AudioService] Resumed track completed ($reason), resetting resume flag and proceeding with completion',
        );
        _isResumingAfterCommercial = false;
        _resumeStartTime = null;
        _savedMusicVolume = null;
      }
      // Продолжаем выполнение для переключения на следующий трек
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
    // Добавляем слушатель для автоматического переключения при завершении трека
    _audioPlayer.playerStateStream.listen((playerState) async {
      final processingState = playerState.processingState;
      final isPlaying = playerState.playing;
      if (_lastLoggedProcessingState != processingState ||
          _lastLoggedPlayingState != isPlaying) {
        final positionMs = _audioPlayer.position?.inMilliseconds ?? 0;
        debugPrint(
          '[AudioService] PLAYER STATE -> processing=$processingState, playing=$isPlaying, position=${positionMs}ms',
        );
        if (processingState == ProcessingState.buffering) {
          debugPrint(
            '[AudioService] Player buffering (wasPlaying=$_wasPlaying, currentIndex=$_currentTrackIndex)',
          );
        }
        _lastLoggedProcessingState = processingState;
        _lastLoggedPlayingState = isPlaying;
      }

      // Отправляем статус канала при изменении состояния воспроизведения
      try {
        final currentStatus = isPlaying ? 'active' : 'inactive';
        if (_lastSentChannelStatus != currentStatus) {
          if (_apiService != null && _authCode != null && _authCode!.isNotEmpty) {
            _apiService!.sendChannelStatus(currentStatus, _authCode!).catchError((e) {
              debugPrint('[AudioService] Error sending channel status: $e');
            });
            debugPrint('[AudioService] Channel status sent: $currentStatus');
            _lastSentChannelStatus = currentStatus;
          } else {
            debugPrint('[AudioService] ApiService or authCode not ready, skipping channel status send');
          }
        }
      } catch (e) {
        debugPrint('[AudioService] Exception while sending channel status: $e');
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
        // ВАЖНО: Не переключаем треки автоматически во время рекламы
        if (_isPlayingCommercial) {
          debugPrint(
            '[AudioService] Commercial in progress, ignoring completion - restoration will happen in playCommercials finally block',
          );
          return; // Выходим, не переключаем трек
        }

        // ВАЖНО: Если флаг восстановления установлен, но трек завершился,
        // это означает, что восстановленный трек закончился - нужно переключиться на следующий
        // Также проверяем таймаут - если флаг установлен слишком долго (больше 30 секунд), сбрасываем его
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
          } else {
            debugPrint(
              '[AudioService] Resumed track completed, resetting resume flag and switching to next track',
            );
            _isResumingAfterCommercial = false;
            _resumeStartTime = null;
            _savedMusicVolume = null;
          }
          // Продолжаем выполнение для переключения на следующий трек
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

    _playingStateSubscription = _audioPlayer.playingStream.listen((isPlaying) {
      final positionMs = _audioPlayer.position?.inMilliseconds ?? 0;
      debugPrint(
        '[AudioService] playingStream update: playing=$isPlaying at ${positionMs}ms',
      );
    });

    // ВАЖНО: Добавляем слушатель позиции для отслеживания завершения трека
    // Это особенно важно в офлайне, где playerStateStream может не срабатывать
    _audioPlayer.positionStream.listen((position) async {
      _checkForPlaylistPreparation(position);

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

      if (duration == null || duration <= Duration.zero) {
        return;
      }
      final remaining = duration - position;
      final positionMs = position.inMilliseconds;
      final durationMs = duration.inMilliseconds;
      final remainingMs = remaining.inMilliseconds;

      if (remainingMs <= 8000) {
        debugPrint(
          '[AudioService] POSITION RAW: $positionMs/$durationMs (remaining=${remainingMs}ms, playing=${_audioPlayer.playing})',
        );
      }

      // ===== АВТО-CROSSFADE: за 4 секунды до конца трека =====
      // Условие: трек длиннее 8 секунд, плеер играет, нет рекламы/навигации/crossfade
      if (remainingMs <= 4200 &&
          remainingMs > 3500 &&
          durationMs > 8000 &&
          !_autoCrossfadeTriggered &&
          !_isPlayingCommercial &&
          !_isResumingAfterCommercial &&
          !_isSeeking &&
          !_isNavigating &&
          !_isFadingOut &&
          !_isFadingIn &&
          !_audioPlayer.isCrossfading &&
          _audioPlayer.playing &&
          _currentShuffledTracks.length > 1) {
        _autoCrossfadeTriggered = true;
        debugPrint(
          '[AudioService] ===== AUTO-CROSSFADE TRIGGERED (${remainingMs}ms remaining) =====',
        );
        _triggerAutoCrossfade();
      }

      const completionWindowMs = 2000;
      
      // ВАЖНО: Для длинных треков (>10 мин) используем относительный порог
      // вместо абсолютного окна, чтобы избежать ложных срабатываний на Bluetooth
      final isLongTrack = durationMs > 600000; // > 10 минут
      final completionThresholdMs = isLongTrack
          ? (durationMs * 0.01).toInt() // 1% от длины трека
          : completionWindowMs; // 2 секунды для коротких треков
      
      final isWithinCompletionWindow =
          positionMs >= durationMs - completionThresholdMs;
      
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
          (_lastSeekTime != null &&
              now.difference(_lastSeekTime!).inMilliseconds < 1000);

      // ВАЖНО: Игнорируем проверку завершения во время рекламы, fade эффектов и других операций
      // Восстановление трека после рекламы происходит в finally блоке playCommercials
      // Также игнорируем проверку завершения сразу после начала восстановления (в течение 2 секунд)
      final isResumingRecently =
          _isResumingAfterCommercial &&
          _resumeStartTime != null &&
          DateTime.now().difference(_resumeStartTime!).inSeconds < 2;

      if (!_isCheckingCompletion &&
          !isRecentlySeeking &&
          !_isPlayingCommercial &&
          !_isFadingOut &&
          !_isFadingIn &&
          !isResumingRecently &&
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
                  (_lastSeekTime != null &&
                      DateTime.now().difference(_lastSeekTime!).inMilliseconds <
                          1000)) {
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
                  !_isResumingAfterCommercial) {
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

            // Останавливаем текущее воспроизведение
            await pause();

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

  // Установка сервиса черного списка
  void setBlacklistService(BlacklistService blacklistService) {
    _blacklistService = blacklistService;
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
    debugPrint('[AudioService] ========================================');
    debugPrint('[AudioService] Setting NEW playlist: ${playlist.name}');
    debugPrint('[AudioService] ========================================');

    // Логируем текущее состояние перед переключением
    _logCurrentState();

    // КРИТИЧЕСКИ ВАЖНО: Останавливаем текущий трек СРАЗУ
    try {
      // Сначала пауза, затем остановка для плавности
      if (_audioPlayer.playing) {
        await _audioPlayer.pause();
        debugPrint('[AudioService] Paused current track for playlist switch');
        await Future.delayed(const Duration(milliseconds: 50));
      }

      await _audioPlayer.stop();
      debugPrint('[AudioService] Stopped current track for playlist switch');

      // Дополнительная проверка - убеждаемся, что плеер действительно остановлен
      await Future.delayed(const Duration(milliseconds: 100));
      if (_audioPlayer.playing) {
        debugPrint(
          '[AudioService] WARNING: Player still playing after stop, forcing stop',
        );
        await _audioPlayer.stop();
      }

      debugPrint(
        '[AudioService] Player state after stop: ${_audioPlayer.playerState}',
      );
      debugPrint(
        '[AudioService] Player playing after stop: ${_audioPlayer.playing}',
      );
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

    // Генерируем случайное количество треков для воспроизведения из этого плейлиста
    debugPrint(
      '[AudioService] 🎲 Generating random track count for playlist: ${playlist.name}',
    );
    _generateRandomTrackCount();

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

    // Устанавливаем первый трек (уже перемешанный)
    if (_currentShuffledTracks.isNotEmpty) {
      debugPrint('[AudioService] Setting first track of new playlist');
      // При инициализации не уведомляем о начале трека, чтобы не показывать предыдущий трек
      await _setCurrentTrack(0, 0, isInitialization, true, false);

      // ВАЖНО: Принудительно сбрасываем позицию трека на начало, чтобы гарантировать старт с нуля
      try {
        await _audioPlayer.seek(Duration.zero);
        debugPrint(
          '[AudioService] ✅ Reset track position to zero for fresh start',
        );
      } catch (e) {
        debugPrint('[AudioService] Error resetting track position: $e');
      }

      // ВАЖНО: Принудительно устанавливаем первый трек из нового плейлиста
      // чтобы избежать воспроизведения трека из предыдущего плейлиста
      if (_currentShuffledTracks.isNotEmpty) {
        final firstTrack = _currentShuffledTracks[0];
        debugPrint(
          '[AudioService] ✅ FORCED FIRST TRACK: ${firstTrack.title} from ${_currentPlaylist?.name}',
        );
      }
    } else {
      debugPrint('[AudioService] No tracks available for new playlist');
    }

    if (_currentShuffledTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] Playlist set, waiting for user to start playback',
      );
      // Уведомляем о готовности плейлиста сразу после установки первого трека,
      // чтобы UI мог активировать кнопку плей/пауза без ожиданий
      debugPrint('[AudioService] Notifying readiness after direct setPlaylist');
      onPlaylistReady?.call();
    } else {
      debugPrint('[AudioService] No tracks available for playback');
    }

    debugPrint(
      '[AudioService] Playlist "${playlist.name}" set successfully with ${_currentShuffledTracks.length} tracks',
    );

    // Запускаем периодическую проверку новых скачанных треков
    _startRefreshTracksTimer();

    // Флаг _isSettingPlaylist управляется вызывающим методом

    // Логируем состояние после установки плейлиста
    debugPrint('[AudioService] Playlist set successfully');
    _logCurrentState();
  }

  // Публичный метод установки плейлиста (использует плавное переключение)
  Future<void> setPlaylist(
    Playlist playlist, {
    bool isInitialization = false,
    bool useExistingShuffle = false,
  }) async {
    // Всегда используем прямое переключение без fade эффектов
    debugPrint('[AudioService] Using direct switch without fade effects');
    await _setPlaylistInternal(
      playlist,
      isInitialization: isInitialization,
      useExistingShuffle: useExistingShuffle,
    );
  }

  // Установка уже перемешанных треков из ScheduleService (с сохранением текущего playing)
  void setShuffledTracks(List<Track> shuffledTracks) {
    if (_isSettingPlaylist) {
      debugPrint(
        '[AudioService] setPlaylist in progress, skipping setShuffledTracks',
      );
      return;
    }

    // ВАЖНО: Не обновляем треки во время воспроизведения, чтобы не прервать пользователя
    // Если плеер уже играет, пропускаем обновление или делаем его безопасно
    if (_audioPlayer.playing || _wasPlaying) {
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

      // Обновляем список треков: сначала новые треки из активных плейлистов, затем текущий трек (если есть)
      _currentShuffledTracks = List<Track>.from(shuffledTracks);
      if (temporaryTracks.isNotEmpty) {
        // Добавляем текущий трек в начало, чтобы он доиграл, но следующий будет из нового плейлиста
        _currentShuffledTracks.insertAll(0, temporaryTracks);
      }

      debugPrint(
        '[AudioService] Updated tracks list: ${shuffledTracks.length} from mega playlist + ${temporaryTracks.length} temporary from cache = ${_currentShuffledTracks.length} total',
      );

      // ВАЖНО: Всегда синхронизируем индекс после обновления списка треков
      // Это критично для корректного переключения после восстановления интернета
      Uri? playingUri;
      try {
        final sourceUri = _audioPlayer.currentSourceUri;
        if (sourceUri != null) {
          playingUri = Uri.parse(sourceUri);
        }
      } catch (_) {}

      bool indexSynced = false;
      if (playingUri != null) {
        final playingPath = playingUri.toString();
        debugPrint('[AudioService] Syncing index: playing URI = $playingPath');

        for (int i = 0; i < _currentShuffledTracks.length; i++) {
          final localPath = _getLocalPathForTrack(_currentShuffledTracks[i]);
          if (localPath != null) {
            final trackUri = Uri.file(localPath).toString();
            // Сравниваем нормализованные пути (без чувствительности к слешам/экранированию)
            if (trackUri == playingPath ||
                playingPath.contains(localPath) ||
                localPath == playingPath) {
              _currentTrackIndex = i;
              indexSynced = true;
              debugPrint(
                '[AudioService] SYNC MATCH: index=$i, track=${_currentShuffledTracks[i].title} (ID: ${_currentShuffledTracks[i].id}), path=$localPath',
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
          if (playingUri != null) {
            final playingPath = playingUri.toString();
            for (int i = 0; i < _currentShuffledTracks.length; i++) {
              final localPath = _getLocalPathForTrack(
                _currentShuffledTracks[i],
              );
              if (localPath != null &&
                  (playingPath.contains(localPath) ||
                      localPath == playingPath)) {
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
      return;
    }

    debugPrint(
      '[AudioService] Setting pre-shuffled tracks: ${shuffledTracks.length} tracks',
    );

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
          // Сравниваем нормализованные пути (без чувствительности к слешам/экранированию)
          if (trackUri == playingPath || path == playingPath) {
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

    // ВАЖНО: Если текущий трек не найден в новом списке, но плеер играет,
    // сохраняем его как временный трек в начале списка, чтобы UI показывал правильный трек
    if (!found && currentPlayingTrack != null) {
      // Проверяем, есть ли текущий трек в новом списке
      final isInNewList = shuffledTracks.any(
        (t) => t.id == currentPlayingTrack!.id,
      );

      if (!isInNewList) {
        debugPrint(
          '[AudioService] Current playing track ${currentPlayingTrack.title} (ID: ${currentPlayingTrack.id}) not found in new mega playlist, preserving it at index 0',
        );
        // Добавляем текущий трек в начало списка, чтобы UI показывал правильный трек
        _currentShuffledTracks.insert(0, currentPlayingTrack);
        newIndex = 0;
        found = true;
        debugPrint(
          '[AudioService] Preserved current track at index 0, will switch to new playlist after completion',
        );
      } else if (!found) {
        debugPrint(
          '[AudioService] WARNING: Could not sync playing track in new list, keeping index $_currentTrackIndex',
        );
        // Если не нашли, оставляем текущий индекс, но проверяем границы
      }
    } else if (!found) {
      debugPrint(
        '[AudioService] WARNING: Could not sync playing track in new list, keeping index $_currentTrackIndex',
      );
      // Если не нашли, оставляем текущий индекс, но проверяем границы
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
  Future<void> _updateLocalPaths() async {
    if (_currentPlaylist == null || _cacheService == null) return;

    debugPrint(
      '[AudioService] Updating local paths for playlist: ${_currentPlaylist!.name}',
    );

    // Для отладки - показываем все локальные файлы
    await _cacheService!.getAllLocalFiles();

    int foundFiles = 0;
    for (final track in _currentPlaylist!.tracks) {
      // Проверяем, есть ли уже локальный путь в кеше
      if (_localPathsCache.containsKey(track.id)) {
        final cachedPath = _localPathsCache[track.id]!;
        final file = File(cachedPath);
        if (await file.exists()) {
          foundFiles++;
          debugPrint('[AudioService] Using cached local path: $cachedPath');
          continue;
        } else {
          // Файл не существует, удаляем из кеша
          _localPathsCache.remove(track.id);
        }
      }

      // Проверяем, есть ли уже локальный путь в треке
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        final file = File(track.localPath!);
        if (await file.exists()) {
          _localPathsCache[track.id] = track.localPath!;
          foundFiles++;
          debugPrint(
            '[AudioService] Using existing local path: ${track.localPath}',
          );
          continue;
        }
      }

      // Пытаемся найти локальный файл через CacheService
      final localPath = await _cacheService!.getTrackLocalPath(track.id);
      if (localPath != null) {
        final file = File(localPath);
        if (await file.exists()) {
          _localPathsCache[track.id] = localPath;
          foundFiles++;
          debugPrint(
            '[AudioService] Found local path via CacheService: $localPath',
          );
        }
      }
    }

    debugPrint(
      '[AudioService] Found $foundFiles local files out of ${_currentPlaylist!.tracks.length} tracks',
    );
  }

  // Получение локального пути для трека
  String? _getLocalPathForTrack(Track track) {
    // Сначала проверяем кеш
    if (_localPathsCache.containsKey(track.id)) {
      return _localPathsCache[track.id];
    }

    // Затем проверяем localPath в треке
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      return track.localPath;
    }

    return null;
  }

  // Фильтрация только скачанных треков
  Future<void> _filterDownloadedTracks() async {
    if (_currentPlaylist == null || _cacheService == null) return;

    debugPrint('[AudioService] Фильтруем скачанные треки...');

    final originalTracks = _currentPlaylist!.tracks;
    final downloadedTracks = <Track>[];
    final missingTracks = <Track>[];

    // Проверяем каждый трек на наличие в кеше
    for (final track in originalTracks) {
      final isCached = await _cacheService!.isTrackCached(track.id);
      if (isCached) {
        downloadedTracks.add(track);
        debugPrint('[AudioService] Трек "${track.title}" скачан');
      } else {
        missingTracks.add(track);
        debugPrint(
          '[AudioService] Трек "${track.title}" недоскачен, добавляем в фоновую докачку',
        );
      }
    }

    debugPrint(
      '[AudioService] Скачано: ${downloadedTracks.length}/${originalTracks.length} треков',
    );

    // Обновляем плейлист только скачанными треками
    if (downloadedTracks.isNotEmpty) {
      // Создаем временный плейлист только со скачанными треками
      final filteredPlaylist = Playlist(
        id: _currentPlaylist!.id,
        name: _currentPlaylist!.name,
        startTime: _currentPlaylist!.startTime,
        endTime: _currentPlaylist!.endTime,
        days: _currentPlaylist!.days,
        startDate: _currentPlaylist!.startDate,
        endDate: _currentPlaylist!.endDate,
        tracks: downloadedTracks,
      );
      _currentPlaylist = filteredPlaylist;
    }

    // Добавляем недоскаченные треки в фоновую докачку
    if (missingTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] Найдено ${missingTracks.length} недоскаченных треков, но фоновая загрузка отключена',
      );
      // Фоновая загрузка отключена - треки загружаются только по требованию через ScheduleService
    }
  }

  // Обновление плейлиста с новыми скачанными треками
  Future<void> refreshDownloadedTracks() async {
    if (_currentPlaylist == null || _cacheService == null) return;

    debugPrint('[AudioService] Обновляем список скачанных треков...');

    // ВАЖНО: НЕ обновляем плейлист во время воспроизведения, чтобы не переключать треки на середине
    // Обновление произойдет только после завершения текущего трека
    if (_audioPlayer.playing || _wasPlaying) {
      debugPrint(
        '[AudioService] Skipping playlist refresh during playback to avoid track switching',
      );
      return;
    }

    // Получаем оригинальные треки через callback или используем текущий плейлист
    List<Track> originalTracks;
    if (onGetOriginalPlaylist != null) {
      final originalPlaylist = onGetOriginalPlaylist!(_currentPlaylist!.id);
      originalTracks = originalPlaylist?.tracks ?? _currentPlaylist!.tracks;
    } else {
      originalTracks = _currentPlaylist!.tracks;
    }

    final newDownloadedTracks = <Track>[];

    // Проверяем, какие треки теперь скачаны
    for (final track in originalTracks) {
      final isCached = await _cacheService!.isTrackCached(track.id);
      if (isCached) {
        newDownloadedTracks.add(track);
      }
    }

    // Если появились новые скачанные треки, обновляем плейлист
    if (newDownloadedTracks.length > _currentPlaylist!.tracks.length) {
      debugPrint(
        '[AudioService] Найдены новые скачанные треки: ${newDownloadedTracks.length} vs ${_currentPlaylist!.tracks.length}',
      );

      // Создаем обновленный плейлист
      final updatedPlaylist = Playlist(
        id: _currentPlaylist!.id,
        name: _currentPlaylist!.name,
        startTime: _currentPlaylist!.startTime,
        endTime: _currentPlaylist!.endTime,
        days: _currentPlaylist!.days,
        startDate: _currentPlaylist!.startDate,
        endDate: _currentPlaylist!.endDate,
        tracks: newDownloadedTracks,
      );

      _currentPlaylist = updatedPlaylist;

      // Обновляем _currentShuffledTracks, добавляя новые треки в конец
      // но сохраняя существующий порядок уже перемешанных треков
      final existingTrackIds = _currentShuffledTracks.map((t) => t.id).toSet();
      final newTracks = newDownloadedTracks
          .where((track) => !existingTrackIds.contains(track.id))
          .toList();

      if (newTracks.isNotEmpty) {
        _currentShuffledTracks.addAll(newTracks);
        debugPrint(
          '[AudioService] Добавлено ${newTracks.length} новых треков в существующий порядок',
        );
      }

      debugPrint(
        '[AudioService] Плейлист обновлен с ${newDownloadedTracks.length} скачанными треками (порядок сохранен)',
      );
    }
    await syncCurrentTrackWithPlayer(); // <-- CRUCIAL: Синхронизируем индекс после обновления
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
        // Проверяем интернет перед обновлением
        if (await _isOnline()) {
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

  // Поиск следующего доступного трека в плейлисте
  // ВАЖНО: В офлайне ищет только скачанные треки из кеша
  Future<bool> _findNextAvailableTrack() async {
    if (_currentShuffledTracks.isEmpty) {
      debugPrint('[AudioService] No tracks in playlist to search');
      return false;
    }

    int attempts = 0;
    bool found = false;
    final startIndex = _currentTrackIndex;

    debugPrint(
      '[AudioService] Searching for available track starting from index $startIndex (${_currentShuffledTracks.length} tracks total)',
    );

    while (attempts < _currentShuffledTracks.length && !found) {
      // Переходим к следующему треку (циклически)
      _currentTrackIndex =
          (_currentTrackIndex + 1) % _currentShuffledTracks.length;

      // Если вернулись к начальному индексу, значит прошли весь список
      if (_currentTrackIndex == startIndex && attempts > 0) {
        debugPrint(
          '[AudioService] Searched all tracks, no available track found',
        );
        break;
      }

      final candidateTrack = _currentShuffledTracks[_currentTrackIndex];
      bool trackAvailable = false;

      // Проверяем через локальный путь
      final candidatePath = _getLocalPathForTrack(candidateTrack);
      if (candidatePath != null) {
        final file = File(candidatePath);
        if (await file.exists() && await file.length() > 0) {
          trackAvailable = true;
        }
      }

      // Если не нашли, проверяем через cacheService
      if (!trackAvailable && _cacheService != null) {
        try {
          final directPath = await _cacheService!.getTrackLocalPath(
            candidateTrack.id,
          );
          if (directPath != null) {
            final file = File(directPath);
            if (await file.exists() && await file.length() > 0) {
              _localPathsCache[candidateTrack.id] = directPath;
              trackAvailable = true;
            }
          }
        } catch (e) {
          debugPrint(
            '[AudioService] Error checking track ${candidateTrack.id} in cache: $e',
          );
        }
      }

      if (trackAvailable) {
        found = true;
        debugPrint(
          '[AudioService] ✅ Found available track: ${candidateTrack.title} (ID: ${candidateTrack.id}) at index $_currentTrackIndex (attempt $attempts)',
        );
        break;
      } else {
        debugPrint(
          '[AudioService] Track ${candidateTrack.title} (ID: ${candidateTrack.id}) at index $_currentTrackIndex not available, continuing search...',
        );
      }

      attempts++;
    }

    if (!found) {
      debugPrint(
        '[AudioService] ❌ No available tracks found after searching ${attempts} tracks',
      );
    }

    return found;
  }

  // Перемешивание треков
  void _shuffleTracks() {
    if (_currentPlaylist == null) return;

    debugPrint(
      '[AudioService] Shuffling tracks for playlist: ${_currentPlaylist!.name}',
    );

    // Получаем все треки плейлиста
    List<Track> availableTracks = _currentPlaylist!.tracks.toList();

    // Фильтруем заблокированные треки
    if (_blacklistService != null) {
      availableTracks = availableTracks
          .where((track) => !_blacklistService!.isTrackBlacklisted(track.id))
          .toList();
    }

    if (availableTracks.isEmpty) {
      debugPrint(
        '[AudioService] No available tracks after blacklist filtering',
      );
      _currentShuffledTracks = [];
      _currentTrackIndex = 0;

      // Уведомляем о том, что все треки заблокированы
      onAllTracksBlacklisted?.call(_currentPlaylist);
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
  Future<String?> _resolveTrackAudioSource(Track track) async {
    // Проверяем черный список
    if (_blacklistService != null &&
        _blacklistService!.isTrackBlacklisted(track.id)) {
      return null;
    }

    // Проверяем кеш путей
    final localPath = _getLocalPathForTrack(track);
    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists() && await file.length() >= 10240) {
        return localPath;
      }
    }

    // Проверяем через cacheService
    if (_cacheService != null) {
      try {
        final cachedPath = await _cacheService!.getTrackLocalPath(track.id);
        if (cachedPath != null) {
          final file = File(cachedPath);
          if (await file.exists() && await file.length() >= 10240) {
            _localPathsCache[track.id] = cachedPath;
            return cachedPath;
          }
        }
      } catch (_) {}
    }

    return null;
  }

  /// Авто-crossfade: подготовить и выполнить crossfade за 4 секунды до конца трека.
  /// Вызывается из position stream listener когда remaining ≈ 4 секунды.
  Future<void> _triggerAutoCrossfade() async {
    if (_currentShuffledTracks.isEmpty || _isNavigating) {
      _autoCrossfadeTriggered = false;
      return;
    }

    // Определяем следующий трек
    final previousIndex = _currentTrackIndex;
    final previousTrack = _currentShuffledTracks[previousIndex];
    final nextIndex = (_currentTrackIndex + 1) % _currentShuffledTracks.length;
    final nextTrack = _currentShuffledTracks[nextIndex];

    // Получаем путь к аудиофайлу
    final audioSource = await _resolveTrackAudioSource(nextTrack);
    if (audioSource == null) {
      debugPrint(
        '[AudioService] Auto-crossfade: next track not available, will use normal completion',
      );
      _autoCrossfadeTriggered = false;
      return;
    }

    _isNavigating = true;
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

      // Подготавливаем и выполняем crossfade
      await _audioPlayer.prepareNextTrack(audioSource);
      await _audioPlayer.executeCrossfade(
        duration: const Duration(seconds: 4),
        normalVolume: _normalVolume,
      );

      // Обновляем индекс и состояние
      _currentTrackIndex = nextIndex;
      _tracksPlayedFromCurrentPlaylist++;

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
    } catch (e) {
      debugPrint('[AudioService] Auto-crossfade failed: $e');
      // Fallback: нормальное завершение обработает переключение
    } finally {
      _autoCrossfadeTriggered = false;
      _isNavigating = false;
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

    final track = _currentShuffledTracks[index];
    debugPrint(
      '[AudioService] Setting current track: ${track.title} (ID: ${track.id})',
    );

    // Логируем детальную информацию о треке
    debugPrint('[AudioService] Track details:');
    debugPrint('[AudioService] - Title: ${track.title}');
    debugPrint('[AudioService] - Artist: ${track.artist}');
    debugPrint(
      '[AudioService] - Playlist: ${_currentPlaylist?.name ?? "Unknown"}',
    );
    debugPrint(
      '[AudioService] - Index: $index/${_currentShuffledTracks.length}',
    );

    // Проверяем, не заблокирован ли трек
    if (_blacklistService != null &&
        _blacklistService!.isTrackBlacklisted(track.id)) {
      debugPrint(
        '[AudioService] Track ${track.title} is blacklisted, skipping (attempt $skipAttempts)',
      );

      // Предотвращаем бесконечную рекурсию
      if (skipAttempts >= _currentShuffledTracks.length) {
        debugPrint('[AudioService] All tracks are blacklisted, stopping');
        await _audioPlayer.stop();
        onAllTracksBlacklisted?.call(_currentPlaylist);
        return;
      }

      if (_currentShuffledTracks.length > 1) {
        final nextIndex = (index + 1) % _currentShuffledTracks.length;
        _currentTrackIndex = nextIndex;
        await _setCurrentTrack(nextIndex, skipAttempts + 1, false, true, false);
      }
      return;
    }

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
          } else {
            debugPrint(
              '[AudioService] Using local file (no metadata, size validated): $localPath (size: $fileSize bytes)',
            );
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
        debugPrint(
          '[AudioService] Using validated local file from cache: $audioSource',
        );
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
        debugPrint('[AudioService] Stopped current track before switching');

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
          .then((_) {
            debugPrint(
              '[AudioService] Track metadata loaded successfully (duration: ${_audioPlayer.duration})',
            );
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

      debugPrint(
        '[AudioService] Audio source set successfully for: ${track.title}',
      );
      debugPrint(
        '[AudioService] Player state after setAudioSource: ${_audioPlayer.playerState}',
      );
      debugPrint(
        '[AudioService] Player playing after setAudioSource: ${_audioPlayer.playing}',
      );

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

      debugPrint('[AudioService] Track set successfully from cache');

      // ФИНАЛЬНАЯ ПРОВЕРКА: Убеждаемся, что трек установлен правильно
      debugPrint('[AudioService] ✅ TRACK SET SUCCESSFULLY');
      debugPrint('[AudioService] Current track index: $_currentTrackIndex');
      debugPrint(
        '[AudioService] Total shuffled tracks: ${_currentShuffledTracks.length}',
      );
      debugPrint('[AudioService] Player state: ${_audioPlayer.playerState}');
      debugPrint('[AudioService] Player playing: ${_audioPlayer.playing}');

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
      final dir = await getApplicationDocumentsDirectory();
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

  // Перефильтрация текущего плейлиста (при изменении черного списка)
  void refilterCurrentPlaylist() async {
    if (_currentPlaylist == null) return;

    // Защита от множественных вызовов
    if (_isRefiltering) {
      debugPrint(
        '[AudioService] Refiltering already in progress, skipping duplicate call',
      );
      return;
    }

    _isRefiltering = true;

    try {
      debugPrint(
        '[AudioService] Refiltering current playlist due to blacklist changes',
      );

      // Сохраняем текущий трек для синхронизации
      final currentPlayingTrack = currentTrack;
      final wasPlaying = _audioPlayer.playing;

      // Если это мега-плейлист (ID = -1), нужно добавить обратно треки из черного списка в конец
      if (_currentPlaylist!.id == -1) {
        debugPrint(
          '[AudioService] Mega playlist detected, adding back unblacklisted tracks to end',
        );

        // Получаем оригинальные треки через callback или из текущего плейлиста
        List<Track> originalTracks;
        if (onGetOriginalPlaylist != null) {
          final originalPlaylist = onGetOriginalPlaylist!(_currentPlaylist!.id);
          originalTracks = originalPlaylist?.tracks ?? _currentPlaylist!.tracks;
        } else {
          originalTracks = _currentPlaylist!.tracks;
        }

        // Находим треки, которые были в черном списке, но теперь удалены из него
        final existingTrackIds = _currentShuffledTracks
            .map((t) => t.id)
            .toSet();
        final tracksToAdd = <Track>[];

        for (final track in originalTracks) {
          // Если трек был заблокирован, но теперь разблокирован, добавляем его в конец
          if (existingTrackIds.contains(track.id)) {
            // Трек уже есть в списке, пропускаем
            continue;
          }

          // Проверяем, не заблокирован ли трек сейчас
          if (_blacklistService != null &&
              _blacklistService!.isTrackBlacklisted(track.id)) {
            // Трек все еще заблокирован, пропускаем
            continue;
          }

          // Трек разблокирован и не был в списке - добавляем в конец
          tracksToAdd.add(track);
          debugPrint(
            '[AudioService] Track ${track.title} (ID: ${track.id}) unblacklisted, will add to end',
          );
        }

        if (tracksToAdd.isNotEmpty) {
          // Добавляем новые треки в конец (аналогично refreshDownloadedTracks)
          _currentShuffledTracks.addAll(tracksToAdd);
          debugPrint(
            '[AudioService] Added ${tracksToAdd.length} unblacklisted tracks to end of playlist (total: ${_currentShuffledTracks.length})',
          );
        }

        // Удаляем треки, которые теперь заблокированы (но сохраняем текущий трек если он играет)
        final tracksToRemove = <Track>[];
        for (final track in _currentShuffledTracks) {
          if (_blacklistService != null &&
              _blacklistService!.isTrackBlacklisted(track.id)) {
            // Если это не текущий играющий трек, помечаем для удаления
            if (currentPlayingTrack?.id != track.id || !wasPlaying) {
              tracksToRemove.add(track);
            }
          }
        }

        if (tracksToRemove.isNotEmpty) {
          _currentShuffledTracks.removeWhere((t) => tracksToRemove.contains(t));
          debugPrint(
            '[AudioService] Removed ${tracksToRemove.length} newly blacklisted tracks from playlist (total: ${_currentShuffledTracks.length})',
          );
        }

        // Синхронизируем индекс с текущим воспроизведением
        await syncCurrentTrackWithPlayer();

        // Проверяем, что текущий трек не заблокирован
        if (currentPlayingTrack != null &&
            _blacklistService != null &&
            _blacklistService!.isTrackBlacklisted(currentPlayingTrack.id) &&
            wasPlaying) {
          debugPrint(
            '[AudioService] Current playing track is now blacklisted, moving to next (wasPlaying: $wasPlaying)',
          );
          // ВАЖНО: Сохраняем состояние воспроизведения перед вызовом next()
          // чтобы следующий трек автоматически запустился
          _wasPlaying = wasPlaying;
          await next(true); // Используем quick mode для быстрого переключения
        }
      } else {
        // Для обычных плейлистов используем старую логику (полное перемешивание)
        debugPrint(
          '[AudioService] Regular playlist detected, using full reshuffle',
        );
        _shuffleTracks();

        // Если текущий трек заблокирован, переходим к следующему
        if (_currentShuffledTracks.isNotEmpty &&
            _currentTrackIndex < _currentShuffledTracks.length) {
          final currentTrack = _currentShuffledTracks[_currentTrackIndex];
          if (_blacklistService != null &&
              _blacklistService!.isTrackBlacklisted(currentTrack.id)) {
            debugPrint(
              '[AudioService] Current track is now blacklisted, moving to next (wasPlaying: $wasPlaying)',
            );
            // ВАЖНО: Сохраняем состояние воспроизведения перед вызовом next()
            // чтобы следующий трек автоматически запустился
            _wasPlaying = wasPlaying;
            await next(true); // Используем quick mode для быстрого переключения
          }
        }
      }
    } catch (e, stackTrace) {
      debugPrint('[AudioService] Error in refilterCurrentPlaylist: $e');
      debugPrint('[AudioService] Stack trace: $stackTrace');
    } finally {
      _isRefiltering = false;
      debugPrint('[AudioService] Refiltering completed');
    }
  }

  // Воспроизведение (универсальный метод)
  Future<void> play([bool useQuickMode = false]) async {
    try {
      // ВАЖНО: Проверяем, есть ли текущий трек для воспроизведения
      if (_currentShuffledTracks.isEmpty ||
          _currentTrackIndex >= _currentShuffledTracks.length) {
        debugPrint('[AudioService] No current track available for playback');
        return;
      }

      // ВАЖНО: Отменяем все fade-эффекты перед запуском воспроизведения
      // чтобы избежать смешивания треков при старте
      _cancelFadeOut();
      _cancelFadeIn();

      // Убеждаемся, что громкость установлена правильно
      await _audioPlayer.setVolume(_normalVolume);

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
  Future<void> pause() async {
    try {
      _cancelFadeOut();
      _cancelFadeIn();

      // Восстанавливаем нормальную громкость
      await _audioPlayer.setVolume(_normalVolume);

      await _audioPlayer.pause();
      _wasPlaying = false;
      _isPausedByUser =
          true; // Помечаем, что пользователь явно поставил на паузу
      debugPrint(
        '[AudioService] Playback paused by user (all fade effects cancelled)',
      );
    } catch (e) {
      debugPrint('[AudioService] Error pausing playback: $e');
    }
  }

  // Остановка
  Future<void> stop() async {
    try {
      debugPrint('[AudioService] ===== STOPPING PLAYBACK =====');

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

      debugPrint(
        '[AudioService] Player state after stop: ${_audioPlayer.playerState}',
      );
      debugPrint(
        '[AudioService] Player playing after stop: ${_audioPlayer.playing}',
      );
      debugPrint('[AudioService] ===== PLAYBACK STOPPED SUCCESSFULLY =====');
    } catch (e) {
      debugPrint('[AudioService] Error stopping playback: $e');
    }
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
      _currentTrackIndex =
          (_currentTrackIndex + 1) % _currentShuffledTracks.length;
      debugPrint(
        '[AudioService] Moving from track $previousTrackIndex to track $_currentTrackIndex (${_currentTrackIndex + 1}/${_currentShuffledTracks.length})',
      );

      if (useQuickMode) {
        // Для быстрого режима отменяем любые fade
        _cancelFadeOut();
        _cancelFadeIn();
        _audioPlayer.cancelCrossfade();
        await _audioPlayer.setVolume(_normalVolume);
      }

      // ВАЖНО: Проверяем, что следующий трек существует и доступен
      if (_currentTrackIndex >= _currentShuffledTracks.length) {
        debugPrint(
          '[AudioService] ERROR: Track index $_currentTrackIndex is out of bounds (max: ${_currentShuffledTracks.length - 1})',
        );
        _currentTrackIndex = 0;
        debugPrint('[AudioService] Reset track index to 0');
      }

      // ВАЖНО: Проверяем, что трек есть в кеше перед переключением
      final nextTrack = _currentShuffledTracks[_currentTrackIndex];
      final nextTrackPath = _getLocalPathForTrack(nextTrack);
      bool trackAvailable = false;

      if (nextTrackPath != null) {
        final file = File(nextTrackPath);
        if (await file.exists() && await file.length() > 0) {
          trackAvailable = true;
          debugPrint('[AudioService] Next track file found: $nextTrackPath');
        }
      }

      if (!trackAvailable && _cacheService != null) {
        try {
          final localPath = await _cacheService!.getTrackLocalPath(
            nextTrack.id,
          );
          if (localPath != null) {
            final file = File(localPath);
            if (await file.exists() && await file.length() > 0) {
              _localPathsCache[nextTrack.id] = localPath;
              trackAvailable = true;
              debugPrint(
                '[AudioService] Found next track file via cache service: $localPath',
              );
            }
          }
        } catch (e) {
          debugPrint('[AudioService] Error checking track in cache: $e');
        }
      }

      if (!trackAvailable) {
        debugPrint(
          '[AudioService] WARNING: Next track ${nextTrack.title} (index $_currentTrackIndex) not available, searching...',
        );

        final found = await _findNextAvailableTrack();
        if (!found) {
          debugPrint(
            '[AudioService] ERROR: No available tracks found in playlist',
          );
          await _audioPlayer.stop();
          _wasPlaying = false;
          _isNavigating = false;
          return;
        } else {
          debugPrint(
            '[AudioService] Found available track at index $_currentTrackIndex: ${_currentShuffledTracks[_currentTrackIndex].title}',
          );
        }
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

            // Выполняем crossfade (параллельный fade-out/fade-in, 4 секунды)
            await _audioPlayer.executeCrossfade(
              duration: const Duration(seconds: 4),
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
    }
  }

  // Сброс флага навигации (алиас для обратной совместимости)
  void _finishPreviousNavigation() {
    _isNavigating = false;
  }

  // Перезапуск текущего трека с начала
  Future<void> _restartCurrentTrack(bool wasPlaying) async {
    _cancelFadeOut();
    _cancelFadeIn();
    await _audioPlayer.seek(Duration.zero);

    if (wasPlaying) {
      _isPausedByUser = false;
      if (!_audioPlayer.playing) {
        await _audioPlayer.play();
        await Future.delayed(const Duration(milliseconds: 300));
        if (!_audioPlayer.playing) {
          try {
            await _audioPlayer.play();
          } catch (e) {
            debugPrint('[AudioService] ERROR: Failed to restart playback: $e');
          }
        }
      }
      _wasPlaying = _audioPlayer.playing;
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

    _isNavigating = true;
    try {
      final wasPlaying = _audioPlayer.playing;
      final currentPosition = _audioPlayer.position;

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

      // Определяем позицию в истории для поиска предыдущего трека
      debugPrint(
        '[AudioService] 🔍 Determining history position: _historyPosition=$_historyPosition, history length=${_playedTracksHistory.length}',
      );
      int currentHistoryPosition;
      if (_historyPosition != null) {
        // Уже в истории - идем дальше назад
        currentHistoryPosition = _historyPosition! > 0
            ? _historyPosition! - 1
            : 0;
        debugPrint(
          '[AudioService] 🔍 Already in history: moving from position $_historyPosition to $currentHistoryPosition',
        );
      } else {
        // На "конце" истории (играет трек, который еще не добавлен в историю)
        // Последний трек в истории - это предыдущий от текущего
        if (_playedTracksHistory.isEmpty) {
          // История пуста - перезапускаем текущий трек
          debugPrint(
            '[AudioService] ⚠️ History is empty, restarting current track',
          );
          await _restartCurrentTrack(wasPlaying);
          _finishPreviousNavigation();
          return;
        }
        // Берем последний трек из истории (это и есть предыдущий от текущего)
        currentHistoryPosition = _playedTracksHistory.length - 1;
        debugPrint(
          '[AudioService] 🔍 At end of history: taking last track from position $currentHistoryPosition (length=${_playedTracksHistory.length}, last track ID=${_playedTracksHistory[currentHistoryPosition]})',
        );
      }

      // УПРОЩЕННАЯ ЛОГИКА: История - это просто список ID проигранных треков
      // Все треки из истории были проиграны, значит они в кеше
      // Просто берем ID из истории и загружаем из кеша
      int? previousTrackIndex;
      Track? previousTrack;

      while (currentHistoryPosition >= 0 && previousTrack == null) {
        final candidateTrackId = _playedTracksHistory[currentHistoryPosition];

        // Загружаем трек из кеша/снапшота (он там точно есть, т.к. был проигран)
        final resolvedTrack = await _resolveHistoryTrack(candidateTrackId);
        if (resolvedTrack != null) {
          final resolvedPath = await _ensureTrackLocalFile(resolvedTrack);
          if (resolvedPath != null) {
            // Трек найден в кеше - используем его
            previousTrack = resolvedTrack.copyWith(localPath: resolvedPath);
            _historyPosition = currentHistoryPosition;
            _storeHistorySnapshot(previousTrack);
            _localPathsCache[candidateTrackId] = resolvedPath;
            debugPrint(
              '[AudioService] ✅ Found previous track in cache: ID=$candidateTrackId, position=$currentHistoryPosition',
            );
            break;
          } else {
            debugPrint(
              '[AudioService] ⚠️ Track ID=$candidateTrackId found in snapshot but file missing, trying next...',
            );
          }
        } else {
          debugPrint(
            '[AudioService] ⚠️ Track ID=$candidateTrackId not found in cache/snapshot, trying next...',
          );
        }

        // Если трек не найден в кеше - пробуем следующую позицию в истории
        if (currentHistoryPosition > 0) {
          currentHistoryPosition--;
        } else {
          break;
        }
      }

      // Если нашли трек - добавляем его в плейлист (если его там нет) и воспроизводим
      if (previousTrack != null) {
        // Ищем трек в текущем плейлисте
        int insertionIndex = _currentShuffledTracks.indexWhere(
          (t) => t.id == previousTrack!.id,
        );

        // Если трека нет в плейлисте - добавляем временно
        if (insertionIndex == -1) {
          insertionIndex = _currentShuffledTracks.length;
          _currentShuffledTracks.add(previousTrack);
        } else {
          // Обновляем трек в плейлисте (на случай если localPath изменился)
          _currentShuffledTracks[insertionIndex] = previousTrack;
        }

        previousTrackIndex = insertionIndex;
      }

      // Если нашли доступный трек - переключаемся на него
      if (previousTrackIndex != null && previousTrack != null) {
        try {
          await _setHistoryTrack(previousTrackIndex, previousTrack);
          _finishPreviousNavigation();

          // ВАЖНО: Уведомляем UI только один раз после успешного переключения
          onTrackSwitched?.call();
          onTrackChanged?.call();

          if (wasPlaying) {
            _isPausedByUser = false;
            await play();
            await _ensurePlaybackStarted();
            _fadeIn(const Duration(milliseconds: 3000)).catchError(
              (e) => debugPrint('[AudioService] Error during fade-in: $e'),
            );
          } else {
            _wasPlaying = false;
          }

          return;
        } catch (e) {
          final errorMessage = e.toString();
          debugPrint(
            '[AudioService] Error setting previous track: $errorMessage',
          );

          if (errorMessage.contains('Loading interrupted')) {
            try {
              await _setHistoryTrack(previousTrackIndex, previousTrack);
              _finishPreviousNavigation();

              // ВАЖНО: Уведомляем UI только один раз
              onTrackSwitched?.call();
              onTrackChanged?.call();

              if (wasPlaying) {
                _isPausedByUser = false;
                await play(true);
                await _ensurePlaybackStarted();
              } else {
                _wasPlaying = false;
              }
              return;
            } catch (_) {
              _finishPreviousNavigation();
              // Продолжаем с fallback ниже
            }
          }

          if (_historyPosition != null &&
              _historyPosition! < _playedTracksHistory.length - 1) {
            _historyPosition = _historyPosition! + 1;
          } else {
            _historyPosition = null;
          }
        }
      }

      debugPrint(
        '[AudioService] ⚠️ No previous track found in cache for history positions 0-$currentHistoryPosition, restarting current track',
      );
      await _restartCurrentTrack(wasPlaying);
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

  // Добавление текущего трека в черный список (оптимизированная версия)
  Future<void> addCurrentTrackToBlacklist() async {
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

    // Проверяем минимальное количество треков в мега-плейлисте (в кеше) перед добавлением в черный список
    // Для мега-плейлиста проверяем количество треков через callback onGetOriginalPlaylist
    // Нужно больше 15 треков в мега-плейлисте, чтобы после удаления осталось минимум 15
    const minTracksRequired = 15;
    int megaPlaylistTracksCount = _currentShuffledTracks.length;

    // Если это мега-плейлист, получаем реальное количество треков из оригинального плейлиста
    if (_currentPlaylist?.id == -1 && onGetOriginalPlaylist != null) {
      final originalPlaylist = onGetOriginalPlaylist!(-1);
      if (originalPlaylist != null) {
        megaPlaylistTracksCount = originalPlaylist.tracks.length;
        debugPrint(
          '[AudioService] Mega playlist detected, checking original tracks count: $megaPlaylistTracksCount',
        );
      }
    }

    // Проверяем, что в мега-плейлисте больше 10 треков
    if (megaPlaylistTracksCount <= minTracksRequired) {
      debugPrint(
        '[AudioService] Not enough tracks in mega playlist: $megaPlaylistTracksCount (minimum: >$minTracksRequired)',
      );
      throw BlacklistNotEnoughTracksException(
        'Недостаточно треков в кеше: для добавления в черный список необходимо больше $minTracksRequired скачанных треков. Сейчас доступно $megaPlaylistTracksCount.',
      );
    }

    // Сохраняем текущий трек ДО установки флага, чтобы избежать race condition
    final track = currentTrack;
    if (track == null) {
      debugPrint(
        '[AudioService] Current track is null, skipping blacklist operation',
      );
      return;
    }

    if (_blacklistService == null) {
      debugPrint(
        '[AudioService] Blacklist service is null, skipping blacklist operation',
      );
      return;
    }

    // ВАЖНО: Проверяем лимит ПЕРЕД началом операции, чтобы не ставить трек на паузу
    if (_blacklistService!.isBlockedByLimit()) {
      debugPrint(
        '[AudioService] Blacklist limit exceeded, cannot add track to blacklist',
      );
      final errorMessage = _blacklistService!.getLimitErrorMessage();
      throw BlacklistLimitExceededException(
        errorMessage ?? 'Достигнут лимит добавлений в черный список',
        _blacklistService!.getUnblockTime(),
      );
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
          await _apiService!.banSong(track.id, _authCode!);
          serverBanSuccess = true;
        } catch (e) {
          throw Exception('Не удалось добавить трек в черный список на сервере: $e');
        }
      } else {
        throw Exception('Не настроен ApiService или authCode для отправки запроса на сервер');
      }

      // Только после успешного ответа от сервера (201) добавляем трек в локальный черный список
      if (serverBanSuccess) {
      _blacklistService!.addToBlacklistFast(track.id);
      _blacklistService!.addToBlacklist(track.id).catchError((e) {
        _blacklistService!.removeFromBlacklist(track.id);
      });
      }

      final currentTrackNow = currentTrack;
      if (currentTrackNow?.id != track.id) {
        return;
      }

      if (wasPlaying) {
        try {
          final currentDuration = _audioPlayer.duration ?? Duration.zero;
          final currentPosition = _audioPlayer.position ?? Duration.zero;
          final remainingDuration = currentDuration - currentPosition;
          final fadeOutDuration = remainingDuration.inMilliseconds < 2000
              ? remainingDuration
              : const Duration(milliseconds: 2000);

          if (fadeOutDuration.inMilliseconds > 0) {
            _fadeOut(fadeOutDuration).catchError((_) {});
            await Future.delayed(const Duration(milliseconds: 300));
          }
        } catch (_) {}
      }

      _currentShuffledTracks.removeWhere((t) => t.id == track.id);

      if (onRemoveTrackFromMegaPlaylist != null) {
        onRemoveTrackFromMegaPlaylist!(track.id);
      }

      if (_currentShuffledTracks.isEmpty) {
        await _audioPlayer.stop();
        onAllTracksBlacklisted?.call(_currentPlaylist);
        return;
      }

      if (_currentTrackIndex >= _currentShuffledTracks.length) {
        _currentTrackIndex = 0;
      }

      await _setCurrentTrackQuick(_currentTrackIndex);

      if (wasPlaying) {
        await playWithFadeIn(const Duration(milliseconds: 4500));
        _wasPlaying = true;
      }
    } catch (e) {
      debugPrint('[AudioService] Error adding to blacklist: $e');
      try {
        await _audioPlayer.stop();
      } catch (_) {}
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

  /// Проигрывание рекламных роликов
  Future<void> playCommercials(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) async {
    if (_isPlayingCommercial) {
      debugPrint('[AudioService] Already playing commercial, skipping');
      return;
    }

    if (commercialTracks.isEmpty) {
      debugPrint('[AudioService] No commercial tracks to play');
      return;
    }

    // ВАЖНО: Не запускаем рекламу во время переключения треков
    if (_isNavigating) {
      debugPrint('[AudioService] Player is navigating, skipping commercial');
      return;
    }

    // ВАЖНО: Проверяем, играет ли плеер
    if (!_audioPlayer.playing) {
      debugPrint('[AudioService] Player is not playing, skipping commercial');
      return;
    }

    _isPlayingCommercial = true;
    debugPrint('[AudioService] Starting commercial block: $commercialName');

    // Сохраняем текущую позицию и состояние
    final currentPosition = _audioPlayer.position;
    final currentTrack = _currentShuffledTracks[_currentTrackIndex];
    debugPrint(
      '[AudioService] Saved current position: $currentPosition for track: ${currentTrack.title}',
    );

    // Сохраняем текущую громкость музыки перед рекламой
    _savedMusicVolume = _audioPlayer.volume;
    debugPrint('[AudioService] Saved music volume: $_savedMusicVolume');

    // Плавно уменьшаем громкость перед рекламой, но НЕ до нуля, чтобы не было резкого обрыва
    final preRollVolume = ((_savedMusicVolume ?? _normalVolume) * 0.6).clamp(
      0.2,
      1.0,
    );
    await _fadeToVolume(preRollVolume, const Duration(milliseconds: 3000));

    // ВАЖНО: Проверяем, что громкость не осталась на 0
    debugPrint('[AudioService] Volume after fade out: ${_audioPlayer.volume}');

    // Вычисляем громкость рекламы: на 2.0 громче музыки (но не больше 2.0)
    final commercialVolume = (_savedMusicVolume ?? _normalVolume) + 0.2;
    final targetCommercialVolume = commercialVolume > 2.0
        ? 2.0
        : commercialVolume;
    debugPrint(
      '[AudioService] Commercial volume will be: $targetCommercialVolume (music was: ${_savedMusicVolume ?? _normalVolume})',
    );

    // Плавно увеличиваем громкость до уровня рекламы
    await _fadeToVolume(
      targetCommercialVolume,
      const Duration(milliseconds: 3000),
    );
    debugPrint(
      '[AudioService] Volume set to commercial level: ${_audioPlayer.volume}',
    );

    try {
      for (int i = 0; i < commercialTracks.length; i++) {
        final commercial = commercialTracks[i];
        debugPrint(
          '[AudioService] Playing commercial ${i + 1}/${commercialTracks.length}: ${commercial.url}',
        );

        // Проигрываем рекламный ролик
        try {
          // Используем setAudioSource для рекламы
          String audioSource;
          if (commercial.localPath != null) {
            audioSource = commercial.localPath!;
            debugPrint(
              '[AudioService] Using local commercial file: $audioSource',
            );

            // Проверяем, существует ли файл
            final file = File(audioSource);
            final exists = await file.exists();
            if (!exists) {
              debugPrint(
                '[AudioService] Commercial file does not exist, skipping',
              );
              continue;
            }
            final fileSize = await file.length();
            if (fileSize == 0) {
              debugPrint('[AudioService] Commercial file is empty, skipping');
              continue;
            }
            debugPrint('[AudioService] Commercial file size: $fileSize bytes');
          } else {
            audioSource = commercial.url;
            debugPrint('[AudioService] Using commercial URL: $audioSource');
          }

          // Устанавливаем источник
          await _audioPlayer.setSource(audioSource);

          debugPrint('[AudioService] Commercial source set successfully');

          // ВАЖНО: Устанавливаем громкость ПОСЛЕ setAudioSource, чтобы она не сбросилась
          // Используем сохраненную громкость рекламы (на 0.2 громче музыки)
          final commercialVolume = (_savedMusicVolume ?? _normalVolume) + 0.2;
          final targetCommercialVolume = commercialVolume > 2.0
              ? .0
              : commercialVolume;
          await _audioPlayer.setVolume(targetCommercialVolume);
          debugPrint(
            '[AudioService] Commercial volume set to $targetCommercialVolume after setAudioSource: ${_audioPlayer.volume}',
          );

          // Запускаем воспроизведение
          await _audioPlayer.play();
          debugPrint('[AudioService] Commercial playback started');

          // ВАЖНО: Ждем немного, чтобы плеер успел установить источник и начать воспроизведение
          await Future.delayed(const Duration(milliseconds: 100));

          // ВАЖНО: Уведомляем UI о начале рекламы для каждого ролика после успешного запуска
          onTrackChanged?.call();
          debugPrint(
            '[AudioService] Notified UI about commercial ${i + 1}/${commercialTracks.length}',
          );

          // Отправка рекламы на сервер временно отключена
          // if (_apiService != null && _authCode != null) {
          //   debugPrint(
          //     '[AudioService] Sending current commercial to server: ${commercial.id}',
          //   );
          //   _apiService!
          //       .sendCurrentCommercial(commercial.id, _authCode!)
          //       .catchError((e) {
          //         debugPrint(
          //           '[AudioService] Error sending current commercial to server: $e',
          //         );
          //       });
          // }

          // Проверяем состояние плеера после запуска
          await Future.delayed(const Duration(milliseconds: 100));
          debugPrint(
            '[AudioService] Player state after play: ${_audioPlayer.playerState}',
          );
          debugPrint('[AudioService] Player playing: ${_audioPlayer.playing}');
          debugPrint('[AudioService] Player volume: ${_audioPlayer.volume}');

          // Ждем пока плеер загрузит файл и получит продолжительность
          int attempts = 0;
          while (_audioPlayer.duration == null && attempts < 50) {
            await Future.delayed(const Duration(milliseconds: 100));
            attempts++;
          }

          // Проверяем продолжительность рекламного файла
          final duration = _audioPlayer.duration;
          debugPrint('[AudioService] Commercial duration: $duration');

          // Вычисляем таймаут: длительность ролика + 10 секунд запаса
          final timeoutDuration = duration != null
              ? duration + const Duration(seconds: 10)
              : const Duration(
                  minutes: 5,
                ); // Максимум 5 минут если не удалось определить длительность

          debugPrint(
            '[AudioService] Commercial ${i + 1} timeout set to: ${timeoutDuration.inSeconds} seconds',
          );

          // ВАЖНО: Ждем завершения рекламного ролика с динамическим таймаутом
          try {
            await _audioPlayer.playerStateStream
                .firstWhere(
                  (state) => state.processingState == ProcessingState.completed,
                )
                .timeout(timeoutDuration);

            debugPrint(
              '[AudioService] Commercial ${i + 1} completed naturally',
            );
          } catch (e) {
            debugPrint(
              '[AudioService] Commercial ${i + 1} timeout or error: $e',
            );
            // Принудительно останавливаем текущий ролик и продолжаем
            try {
              await _audioPlayer.stop();
              debugPrint('[AudioService] Stopped stuck commercial ${i + 1}');
            } catch (stopError) {
              debugPrint(
                '[AudioService] Error stopping commercial: $stopError',
              );
            }
          }

          // Убираем паузу между роликами, чтобы не было слышимого возврата к музыке

          debugPrint('[AudioService] Commercial ${i + 1} completed');
        } catch (e) {
          debugPrint('[AudioService] Error playing commercial ${i + 1}: $e');
          // Продолжаем с следующим роликом
        }
      }

      debugPrint(
        '[AudioService] All commercials completed, returning to music',
      );
    } catch (e) {
      debugPrint('[AudioService] Error playing commercials: $e');
    } finally {
      // ВАЖНО: НЕ сбрасываем флаг _isPlayingCommercial сразу - он будет сброшен
      // только после начала восстановления, чтобы предотвратить срабатывание
      // проверки завершения трека во время перехода от рекламы к музыке

      // ВАЖНО: Убеждаемся, что плеер готов к воспроизведению
      try {
        debugPrint(
          '[AudioService] Final player state: ${_audioPlayer.playerState}',
        );
        debugPrint(
          '[AudioService] Player processing state: ${_audioPlayer.playerState.processingState}',
        );
        debugPrint('[AudioService] Player playing: ${_audioPlayer.playing}');
      } catch (e) {
        debugPrint('[AudioService] Error checking player state: $e');
      }

      // Возвращаемся к музыке с сохраненной позицией
      // ВАЖНО: Уведомление UI о возврате к музыке происходит после успешного восстановления трека
      if (_currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        final trackToResume = _currentShuffledTracks[_currentTrackIndex];
        debugPrint(
          '[AudioService] Resuming track: ${trackToResume.title} from position: $currentPosition',
        );

        // ВАЖНО: Устанавливаем флаг восстановления ДО всех операций
        // чтобы игнорировать все события переключения треков
        _isResumingAfterCommercial = true;
        _resumeStartTime =
            DateTime.now(); // Запоминаем время начала восстановления

        // ВАЖНО: Сбрасываем флаг рекламы только после установки флага восстановления
        // чтобы предотвратить срабатывание проверки завершения трека
        _isPlayingCommercial = false;

        try {
          // Устанавливаем правильный аудио источник
          String audioSource;
          if (trackToResume.localPath != null) {
            audioSource = trackToResume.localPath!;
            debugPrint('[AudioService] Resuming with local file: $audioSource');
          } else {
            audioSource = trackToResume.url;
            debugPrint('[AudioService] Resuming with URL: $audioSource');
          }

          // ВАЖНО: Отключаем уведомление о начале трека, чтобы избежать переключения на следующий трек
          // Это восстановление трека после рекламы, а не новый трек
          // Делаем это ДО setAudioSource, чтобы избежать срабатывания событий
          _shouldNotifyTrackStarted = false;
          _pendingTrackId = null;

          // ВАЖНО: Дополнительная защита - сбрасываем флаги еще раз после небольшой задержки
          // чтобы гарантировать, что они не будут установлены между установкой и setAudioSource
          await Future.delayed(const Duration(milliseconds: 10));

          // Устанавливаем источник и ждем готовности
          await _audioPlayer.setSource(audioSource);
          debugPrint('[AudioService] Track source set successfully');

          // ВАЖНО: Еще раз сбрасываем флаги после setAudioSource на случай,
          // если какое-то событие успело их установить
          _shouldNotifyTrackStarted = false;
          _pendingTrackId = null;

          // ВАЖНО: Ждем полной загрузки трека перед seek, чтобы позиция установилась правильно
          int loadAttempts = 0;
          while ((_audioPlayer.duration == null ||
                  _audioPlayer.duration == Duration.zero) &&
              loadAttempts < 50) {
            await Future.delayed(const Duration(milliseconds: 100));
            loadAttempts++;
          }

          debugPrint(
            '[AudioService] Track loaded, processing state: ${_audioPlayer.playerState.processingState}, duration: ${_audioPlayer.duration}',
          );

          // ВАЖНО: Устанавливаем позицию, с которой остановились
          // Треки в мега-плейлисте и кеше уже валидны, поэтому всегда восстанавливаем сохраненную позицию
          await _audioPlayer.seek(currentPosition ?? Duration.zero);
          debugPrint(
            '[AudioService] Seeked to position: $currentPosition (duration: ${_audioPlayer.duration})',
          );

          // ВАЖНО: Проверяем, что позиция действительно установлена
          // Ждем немного и проверяем позицию несколько раз
          int positionCheckAttempts = 0;
          while (positionCheckAttempts < 10) {
            await Future.delayed(const Duration(milliseconds: 50));
            final actualPosition = _audioPlayer.position ?? Duration.zero;
            final positionDiff =
                (actualPosition.inMilliseconds - (currentPosition?.inMilliseconds ?? 0))
                    .abs();
            debugPrint(
              '[AudioService] Position check $positionCheckAttempts: actual=$actualPosition, expected=$currentPosition, diff=${positionDiff}ms',
            );

            // Если позиция установлена правильно (разница меньше 500ms), выходим
            if (positionDiff < 500) {
              debugPrint(
                '[AudioService] Position correctly set to $actualPosition (expected $currentPosition)',
              );
              break;
            }
            positionCheckAttempts++;

            // Если позиция все еще не установлена, пробуем seek еще раз
            if (positionCheckAttempts >= 5 && positionDiff > 1000) {
              debugPrint(
                '[AudioService] Position not set correctly, retrying seek...',
              );
              await _audioPlayer.seek(currentPosition ?? Duration.zero);
            }
          }

          // Возобновляем воспроизведение с fade in
          await _audioPlayer.play();
          debugPrint('[AudioService] Track playback resumed');

          // Проверяем, что плеер действительно запустился
          await Future.delayed(const Duration(milliseconds: 200));
          final finalPosition = _audioPlayer.position;
          debugPrint(
            '[AudioService] Player playing after resume: ${_audioPlayer.playing}, position: $finalPosition',
          );
          debugPrint(
            '[AudioService] Player processing state after resume: ${_audioPlayer.playerState.processingState}',
          );

          if (!_audioPlayer.playing) {
            debugPrint(
              '[AudioService] Player not playing, attempting restart...',
            );
            await _audioPlayer.play();
            await Future.delayed(const Duration(milliseconds: 200));
            debugPrint(
              '[AudioService] Player restarted: ${_audioPlayer.playing}, position: ${_audioPlayer.position}',
            );
          }

          // ВАЖНО: Если позиция все еще не установлена правильно, устанавливаем еще раз
          final positionAfterPlay = _audioPlayer.position ?? Duration.zero;
          final positionDiffAfterPlay =
              (positionAfterPlay.inMilliseconds -
                      (currentPosition?.inMilliseconds ?? 0))
                  .abs();
          if (positionDiffAfterPlay > 1000) {
            debugPrint(
              '[AudioService] ⚠️ Position still incorrect after play ($positionAfterPlay vs $currentPosition), seeking again...',
            );
            await _audioPlayer.seek(currentPosition ?? Duration.zero);
            await Future.delayed(const Duration(milliseconds: 100));
            debugPrint(
              '[AudioService] Position after second seek: ${_audioPlayer.position}',
            );
          }

          // Плавно возвращаем громкость к уровню музыки после рекламы
          if (_savedMusicVolume != null) {
            await _fadeToVolume(
              _savedMusicVolume!,
              const Duration(milliseconds: 3000),
            );
            debugPrint(
              '[AudioService] Volume restored to music level: ${_audioPlayer.volume}',
            );
          } else {
            // Если сохраненная громкость не найдена, используем стандартный fade in
            await _fadeIn(const Duration(milliseconds: 3000));
          }

          debugPrint(
            '[AudioService] Successfully resumed track from saved position with volume fade',
          );

          // ВАЖНО: Сбрасываем флаг восстановления только после успешного восстановления
          // и небольшой задержки, чтобы все события успели обработаться
          await Future.delayed(const Duration(milliseconds: 500));
          _isResumingAfterCommercial = false;
          _resumeStartTime = null;
          // Очищаем сохраненную громкость после восстановления
          _savedMusicVolume = null;
          debugPrint(
            '[AudioService] Resuming flag cleared after successful restoration',
          );

          // ВАЖНО: Уведомляем UI о возврате к музыке только один раз после успешного восстановления
          onTrackChanged?.call();
        } catch (e) {
          debugPrint('[AudioService] Error resuming track: $e');
          // Если не удалось возобновить, просто играем трек с начала
          try {
            await _audioPlayer.play();
            // Плавно возвращаем громкость к уровню музыки
            if (_savedMusicVolume != null) {
              await _fadeToVolume(
                _savedMusicVolume!,
                const Duration(milliseconds: 3000),
              );
            } else {
              await _fadeIn(const Duration(milliseconds: 3000));
            }
            debugPrint(
              '[AudioService] Resumed track from beginning due to error with volume fade',
            );

            // ВАЖНО: Сбрасываем флаг восстановления
            await Future.delayed(const Duration(milliseconds: 500));
            _isResumingAfterCommercial = false;
            _resumeStartTime = null;
            // Очищаем сохраненную громкость после восстановления
            _savedMusicVolume = null;
            debugPrint(
              '[AudioService] Resuming flag cleared after error restoration',
            );

            // ВАЖНО: Уведомляем UI о возврате к музыке
            onTrackChanged?.call();
          } catch (e2) {
            debugPrint('[AudioService] Failed to resume track completely: $e2');
            // ВАЖНО: Сбрасываем флаг даже при ошибке
            _isResumingAfterCommercial = false;
            _resumeStartTime = null;
          }
        }
      } else {
        // ВАЖНО: Сбрасываем флаг, если не удалось восстановить трек
        _isResumingAfterCommercial = false;
        _resumeStartTime = null;
      }
    }
  }

  /// Плавное уменьшение громкости (fade out)
  Future<void> _fadeOut(Duration duration) async {
    // Отменяем предыдущий fade-out, если он еще идет
    _fadeOutTimer?.cancel();
    _isFadingOut = true;

    debugPrint('[AudioService] Fading out over ${duration.inSeconds} seconds');

    final steps =
        60; // 60 шагов для более плавного перехода (шаг каждые ~50ms при 3 секундах)
    final stepDuration = duration.inMilliseconds ~/ steps;

    try {
      for (int i = steps; i >= 0; i--) {
        // Проверяем, не был ли fade-out отменен
        if (!_isFadingOut) {
          debugPrint('[AudioService] Fade-out cancelled');
          return;
        }

        final volume = _normalVolume * (i / steps);

        // ВАЖНО: Не блокируем воспроизведение - вызываем setVolume без await в фоне
        // чтобы избежать пауз во время fade эффектов
        _audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade-out: $e');
        });

        // Используем Timer вместо Future.delayed для возможности отмены
        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        _fadeOutTimer = timer;
        await completer.future;
      }

      debugPrint(
        '[AudioService] Fade out complete, final volume: ${_audioPlayer.volume}',
      );
    } finally {
      _isFadingOut = false;
      _fadeOutTimer = null;
    }
  }

  /// Отмена fade-out (если он активен)
  void _cancelFadeOut() {
    if (_isFadingOut) {
      debugPrint('[AudioService] Cancelling fade-out');
      _isFadingOut = false;
      _fadeOutTimer?.cancel();
      _fadeOutTimer = null;
    }
  }

  /// Плавное увеличение громкости (fade in)
  Future<void> _fadeIn(Duration duration) async {
    // Отменяем предыдущий fade-in, если он еще идет
    _fadeInTimer?.cancel();
    _isFadingIn = true;

    debugPrint('[AudioService] Fading in over ${duration.inSeconds} seconds');

    final steps =
        60; // 60 шагов для более плавного перехода (шаг каждые ~50ms при 3 секундах)
    final stepDuration = duration.inMilliseconds ~/ steps;

    try {
      for (int i = 0; i <= steps; i++) {
        // Проверяем, не был ли fade-in отменен
        if (!_isFadingIn) {
          debugPrint('[AudioService] Fade-in cancelled');
          return;
        }

        final volume = _normalVolume * (i / steps);

        // ВАЖНО: Проверяем состояние плеера перед изменением громкости
        // чтобы избежать вызовов setVolume во время переходов состояний
        if (_audioPlayer.playerState.processingState ==
                ProcessingState.loading ||
            _audioPlayer.playerState.processingState ==
                ProcessingState.buffering) {
          debugPrint(
            '[AudioService] Skipping fade-in volume change: player is loading/buffering',
          );
          // Пропускаем этот шаг, но продолжаем fade
          await Future.delayed(Duration(milliseconds: stepDuration));
          continue;
        }

        // ВАЖНО: Не блокируем воспроизведение - вызываем setVolume без await в фоне
        // чтобы избежать пауз во время fade эффектов
        _audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade-in: $e');
        });

        // Используем Timer вместо Future.delayed для возможности отмены
        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        _fadeInTimer = timer;
        await completer.future;
      }

      await _audioPlayer.setVolume(_normalVolume);
      debugPrint(
        '[AudioService] Fade in complete, final volume: ${_audioPlayer.volume}',
      );
    } finally {
      _isFadingIn = false;
      _fadeInTimer = null;
    }
  }

  /// Отмена fade-in (если он активен)
  void _cancelFadeIn() {
    if (_isFadingIn) {
      debugPrint('[AudioService] Cancelling fade-in');
      _isFadingIn = false;
      _fadeInTimer?.cancel();
      _fadeInTimer = null;
    }
  }

  /// Плавный переход к определенной громкости
  Future<void> _fadeToVolume(double targetVolume, Duration duration) async {
    // Отменяем предыдущие fade-эффекты
    _fadeOutTimer?.cancel();
    _fadeInTimer?.cancel();

    final currentVolume = _audioPlayer.volume;
    final isIncreasing = targetVolume > currentVolume;

    // Устанавливаем правильные флаги в зависимости от направления изменения громкости
    _isFadingOut = !isIncreasing;
    _isFadingIn = isIncreasing;

    debugPrint(
      '[AudioService] Fading from $currentVolume to $targetVolume over ${duration.inSeconds} seconds',
    );

    final steps =
        60; // 60 шагов для более плавного перехода (шаг каждые ~50ms при 3 секундах)
    final stepDuration = duration.inMilliseconds ~/ steps;
    final volumeDifference = targetVolume - currentVolume;

    try {
      for (int i = 0; i <= steps; i++) {
        // Проверяем, не был ли fade отменен
        if ((isIncreasing && !_isFadingIn) ||
            (!isIncreasing && !_isFadingOut)) {
          debugPrint('[AudioService] Fade cancelled');
          return;
        }

        final volume = currentVolume + (volumeDifference * (i / steps));

        // ВАЖНО: Проверяем состояние плеера перед изменением громкости
        if (_audioPlayer.playerState.processingState ==
                ProcessingState.loading ||
            _audioPlayer.playerState.processingState ==
                ProcessingState.buffering) {
          debugPrint(
            '[AudioService] Skipping volume change: player is loading/buffering',
          );
          await Future.delayed(Duration(milliseconds: stepDuration));
          continue;
        }

        _audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade: $e');
        });

        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        if (isIncreasing) {
          _fadeInTimer = timer;
        } else {
          _fadeOutTimer = timer;
        }
        await completer.future;
      }

      await _audioPlayer.setVolume(targetVolume);
      debugPrint(
        '[AudioService] Fade complete, final volume: ${_audioPlayer.volume}',
      );
    } finally {
      _isFadingOut = false;
      _isFadingIn = false;
      _fadeOutTimer = null;
      _fadeInTimer = null;
    }
  }

  /// Проверка, проигрывается ли сейчас реклама
  bool get isPlayingCommercial => _isPlayingCommercial;

  // Геттер для проверки, восстанавливается ли трек после рекламы
  bool get isResumingAfterCommercial => _isResumingAfterCommercial;

  // Проверка, должен ли плеер автоматически воспроизводиться при переключении
  bool get shouldAutoPlay =>
      _wasPlaying && !_isPlayingCommercial && !_isPausedByUser;

  // Геттер для проверки, поставлен ли плеер на паузу пользователем
  bool get isPausedByUser => _isPausedByUser;

  // Геттер для проверки состояния предварительной подготовки
  bool get isPreparingNextPlaylist => _isPreparingNextPlaylist;

  /// Плавное уменьшение громкости (публичный метод)
  Future<void> fadeOut(Duration duration) async {
    await _fadeOut(duration);
  }

  /// Плавное увеличение громкости (публичный метод)
  Future<void> fadeIn(Duration duration) async {
    await _fadeIn(duration);
  }

  // Освобождение ресурсов
  void dispose() {
    _stopRefreshTracksTimer();
    _wasPlaying = false; // Сбрасываем флаг при освобождении ресурсов
    _isPausedByUser = false; // Сбрасываем флаг паузы при освобождении ресурсов
    _playingStateSubscription?.cancel();
    _playingStateSubscription = null;
    _audioPlayer.dispose();
  }

  // --- ЭТОТ МЕТОД синхронизирует _currentTrackIndex с реально играющим аудиофайлом ---
  Future<void> syncCurrentTrackWithPlayer() async {
    try {
      if (_currentShuffledTracks.isEmpty) return;

      // Получаем путь текущего source (через абстракцию)
      final sourceUri = _audioPlayer.currentSourceUri;
      Uri? playingUri;
      if (sourceUri != null) {
        playingUri = Uri.parse(sourceUri);
      }
      if (playingUri == null) {
        debugPrint('[AudioService] SYNC: No playing URI available');
        return;
      }

      final playingPath = playingUri.toString();
      debugPrint('[AudioService] SYNC: Playing URI = $playingPath');

      // Находим соответствующий трек в _currentShuffledTracks
      int found = _currentTrackIndex; // дефолтно не меняем индекс
      bool matched = false;

      for (int i = 0; i < _currentShuffledTracks.length; i++) {
        final t = _currentShuffledTracks[i];
        final path = _getLocalPathForTrack(t);
        if (path != null) {
          final trackUri = Uri.file(path).toString();
          // Сравниваем нормализованные пути (учитываем разные форматы)
          if (trackUri == playingPath ||
              path == playingPath ||
              trackUri.replaceAll('file:///', 'file://') ==
                  playingPath.replaceAll('file:///', 'file://')) {
            found = i;
            matched = true;
            debugPrint(
              '[AudioService] SYNC MATCH: index=$i, track=${t.title} (ID: ${t.id}), path=$path',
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

  Future<void> _setHistoryTrack(int index, Track track) async {
    final trackPath = _getLocalPathForTrack(track);
    if (trackPath == null) {
      throw Exception('History track ${track.id} has no local path');
    }

    await _audioPlayer.stop();
    await _audioPlayer.setSource(trackPath);
    await _audioPlayer.setVolume(_normalVolume);
    _currentTrackIndex = index;

    // ВАЖНО: Обновляем текущий трек в плейлисте, чтобы UI показывал правильную информацию
    if (index < _currentShuffledTracks.length) {
      _currentShuffledTracks[index] = track;
    }

    // ВАЖНО: Устанавливаем флаг для уведомления о начале трека, чтобы избежать двойного добавления в историю
    _shouldNotifyTrackStarted = true;
    _pendingTrackId = track.id;
    _isHistoryNavigation = true; // Помечаем, что это навигация по истории
    debugPrint(
      '[AudioService] History track set, will notify when ready: ${track.id}',
    );
  }
}
