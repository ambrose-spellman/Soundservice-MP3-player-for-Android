import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'package:just_audio/just_audio.dart';
import 'package:flutter/foundation.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import 'blacklist_service.dart';
import 'cache_service.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart';

class AudioPlayerService {
  final AudioPlayer _audioPlayer = AudioPlayer();
  Playlist? _currentPlaylist;
  List<Track> _currentShuffledTracks = [];
  int _currentTrackIndex = 0;

  // Кеш локальных путей для треков
  final Map<int, String> _localPathsCache = {};

  // Callback для уведомления о начале воспроизведения трека
  Function(int)? onTrackStarted;

  // Callback для уведомления о том, что все треки заблокированы
  Function(Playlist?)? onAllTracksBlacklisted;

  // Callback для уведомления об изменении текущего трека (включая рекламу)
  Function()? onTrackChanged;

  BlacklistService? _blacklistService;
  CacheService? _cacheService;

  // Реклама
  bool _isPlayingCommercial = false;
  Duration? _pausedPosition; // Позиция паузы перед рекламой
  double _normalVolume = 1.0; // Нормальная громкость музыки
  double _commercialVolume = 2.5; // Громкость рекламы (выше обычной)
  String? _currentCommercialName; // Название текущей рекламы
  Track? _savedTrack; // Сохраненный трек перед рекламой

  AudioPlayerService() {
    // Добавляем слушатель для автоматического переключения при завершении трека
    _audioPlayer.playerStateStream.listen((playerState) async {
      if (playerState.processingState == ProcessingState.completed) {
        // ВАЖНО: Не переключаем треки автоматически во время рекламы
        if (_isPlayingCommercial) {
          debugPrint(
            '[AudioService] Commercial completed, but not switching tracks automatically',
          );
          return;
        }

        debugPrint('[AudioService] Track completed, switching to next');
        await next();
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
          await _setCurrentTrack(_currentTrackIndex);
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

  // Установка плейлиста с правильной последовательностью
  Future<void> setPlaylist(Playlist playlist) async {
    debugPrint('[AudioService] ========================================');
    debugPrint('[AudioService] Setting NEW playlist: ${playlist.name}');
    debugPrint('[AudioService] ========================================');

    // КРИТИЧЕСКИ ВАЖНО: Очищаем ВСЁ состояние СРАЗУ и СИНХРОННО
    // чтобы UI не мог получить старые треки
    _currentShuffledTracks = []; // Очищаем сначала
    _currentTrackIndex = 0;
    _currentPlaylist = null;
    _localPathsCache.clear(); // Полностью очищаем кеш путей

    // ВАЖНО: Сбрасываем флаг рекламы при переключении плейлиста
    _isPlayingCommercial = false;

    // Уведомляем UI об изменении состояния рекламы
    onTrackChanged?.call();

    // Останавливаем текущее воспроизведение
    try {
      await _audioPlayer.stop();
    } catch (e) {
      debugPrint('[AudioService] Error stopping player: $e');
    }

    // Устанавливаем новый плейлист
    _currentPlaylist = playlist;
    debugPrint(
      '[AudioService] Current playlist set to: ${_currentPlaylist!.name}',
    );

    // Обновляем локальные пути для треков
    await _updateLocalPaths();

    // Сразу перемешиваем треки
    _shuffleTracks();

    // Устанавливаем первый трек (уже перемешанный)
    if (_currentShuffledTracks.isNotEmpty) {
      debugPrint('[AudioService] Setting first track of new playlist');
      await _setCurrentTrack(0);
    } else {
      debugPrint('[AudioService] No tracks available for playback');
    }

    debugPrint(
      '[AudioService] Playlist "${playlist.name}" set successfully with ${_currentShuffledTracks.length} tracks',
    );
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

    // Перемешиваем треки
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

  // Установка текущего трека
  Future<void> _setCurrentTrack(int index) async {
    if (_currentShuffledTracks.isEmpty ||
        index >= _currentShuffledTracks.length) {
      debugPrint('[AudioService] Invalid track index: $index');
      return;
    }

    final track = _currentShuffledTracks[index];
    debugPrint(
      '[AudioService] Setting current track: ${track.title} (ID: ${track.id})',
    );

    // Проверяем, не заблокирован ли трек
    if (_blacklistService != null &&
        _blacklistService!.isTrackBlacklisted(track.id)) {
      debugPrint(
        '[AudioService] Track ${track.title} is blacklisted, skipping',
      );
      if (_currentShuffledTracks.length > 1) {
        await next();
      }
      return;
    }

    String? audioSource;
    final localPath = _getLocalPathForTrack(track);

    // ВАЖНО: Плеер ВСЕГДА использует ТОЛЬКО локальные файлы из кеша
    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists()) {
        audioSource = localPath;
        debugPrint('[AudioService] Using local file from cache: $audioSource');
      } else {
        debugPrint('[AudioService] Local file not found in cache: $localPath');
        _localPathsCache.remove(track.id);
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
          await next();
        } else {
          debugPrint('[AudioService] No more tracks available');
        }
        return;
      } else {
        // Есть интернет - нужно скачать трек в кеш ПЕРЕД воспроизведением
        debugPrint(
          '[AudioService] Internet available, need to download track to cache first',
        );

        // Скачиваем трек в кеш через CacheService
        if (_cacheService != null) {
          try {
            debugPrint(
              '[AudioService] Downloading track ${track.id} to cache...',
            );
            final downloadedPath = await _cacheService!.downloadAndCacheAudio(
              track.url,
              track.id,
            );

            if (downloadedPath != null) {
              final file = File(downloadedPath);
              if (await file.exists()) {
                audioSource = downloadedPath;
                _localPathsCache[track.id] = downloadedPath;
                debugPrint(
                  '[AudioService] Track downloaded to cache successfully: $downloadedPath',
                );
              }
            }
          } catch (e) {
            debugPrint('[AudioService] Error downloading track to cache: $e');
          }
        }

        // Если скачивание не удалось, переходим к следующему треку
        if (audioSource == null) {
          debugPrint(
            '[AudioService] Failed to download track, skipping to next',
          );
          if (_currentShuffledTracks.length > 1) {
            await next();
          }
          return;
        }
      }
    }

    if (audioSource == null) {
      debugPrint(
        '[AudioService] No audio source available for track: ${track.title}',
      );
      return;
    }

    try {
      // ВСЕГДА устанавливаем источник как локальный файл из кеша
      debugPrint(
        '[AudioService] Setting audio source from cache: $audioSource',
      );
      await _audioPlayer.setAudioSource(
        AudioSource.uri(Uri.parse(audioSource)),
      );

      // Уведомляем о начале воспроизведения трека
      onTrackStarted?.call(track.id);
      debugPrint('[AudioService] Notified track started: ${track.id}');

      // Обновляем localCoverPath для трека, если есть кешированная обложка
      await _updateTrackCoverPath(track);

      debugPrint('[AudioService] Track set successfully from cache');
    } catch (e) {
      debugPrint('[AudioService] Error setting track: $e');
      // При ошибке переходим к следующему треку
      if (_currentShuffledTracks.length > 1) {
        await next();
      }
    }
  }

  // Обновление localCoverPath для трека
  Future<void> _updateTrackCoverPath(Track track) async {
    if (_cacheService == null || track.coverUrl == null) return;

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
      } else {
        // Если локальной обложки нет, пытаемся скачать
        final downloadedPath = await _cacheService!.downloadAndCacheCover(
          track.coverUrl!,
          track.id,
        );
        if (downloadedPath != null) {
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
              localCoverPath: downloadedPath,
              duration: track.duration,
            );
            _currentShuffledTracks[trackIndex] = updatedTrack;
            debugPrint(
              '[AudioService] Downloaded and set localCoverPath for track ${track.id}: $downloadedPath',
            );
          }
        }
      }
    } catch (e) {
      debugPrint(
        '[AudioService] Error updating cover path for track ${track.id}: $e',
      );
    }
  }

  // Перефильтрация текущего плейлиста (при изменении черного списка)
  void refilterCurrentPlaylist() {
    if (_currentPlaylist == null) return;

    debugPrint(
      '[AudioService] Refiltering current playlist due to blacklist changes',
    );

    // Перемешиваем треки заново с учетом изменений в черном списке
    _shuffleTracks();

    // Если текущий трек заблокирован, переходим к следующему
    if (_currentShuffledTracks.isNotEmpty &&
        _currentTrackIndex < _currentShuffledTracks.length) {
      final currentTrack = _currentShuffledTracks[_currentTrackIndex];
      if (_blacklistService != null &&
          _blacklistService!.isTrackBlacklisted(currentTrack.id)) {
        debugPrint(
          '[AudioService] Current track is now blacklisted, moving to next',
        );
        next();
      }
    }
  }

  // Воспроизведение
  Future<void> play() async {
    try {
      await _audioPlayer.play();
      debugPrint('[AudioService] Playback started');
    } catch (e) {
      debugPrint('[AudioService] Error starting playback: $e');
    }
  }

  // Воспроизведение с fade-in эффектом
  Future<void> playWithFadeIn() async {
    try {
      // Устанавливаем минимальную громкость для начала
      await _audioPlayer.setVolume(0.0);

      // Начинаем воспроизведение
      await _audioPlayer.play();
      debugPrint('[AudioService] Playback started with fade-in');

      // Плавно увеличиваем громкость до нормальной
      _performFadeIn();
    } catch (e) {
      debugPrint('[AudioService] Error starting playback with fade-in: $e');
    }
  }

  // Выполнение fade-in эффекта
  void _performFadeIn() {
    const duration = Duration(milliseconds: 2000); // 2 секунды fade-in
    const steps = 20; // Количество шагов
    final stepDuration = Duration(
      milliseconds: duration.inMilliseconds ~/ steps,
    );

    double currentVolume = 0.0;
    const targetVolume = 1.0;
    const volumeStep = targetVolume / steps;

    Timer.periodic(stepDuration, (timer) {
      currentVolume += volumeStep;

      if (currentVolume >= targetVolume) {
        currentVolume = targetVolume;
        timer.cancel();
      }

      _audioPlayer.setVolume(currentVolume);
      debugPrint(
        '[AudioService] Fade-in volume: ${(currentVolume * 100).toStringAsFixed(1)}%',
      );
    });
  }

  // Пауза
  Future<void> pause() async {
    try {
      await _audioPlayer.pause();
      debugPrint('[AudioService] Playback paused');
    } catch (e) {
      debugPrint('[AudioService] Error pausing playback: $e');
    }
  }

  // Остановка
  Future<void> stop() async {
    try {
      await _audioPlayer.stop();
      debugPrint('[AudioService] Playback stopped');
    } catch (e) {
      debugPrint('[AudioService] Error stopping playback: $e');
    }
  }

  // Переход к определенной позиции
  Future<void> seek(Duration position) async {
    try {
      await _audioPlayer.seek(position);
      debugPrint('[AudioService] Seeked to position: $position');
    } catch (e) {
      debugPrint('[AudioService] Error seeking: $e');
    }
  }

  // Следующий трек
  Future<void> next() async {
    if (_currentShuffledTracks.isEmpty) return;

    _currentTrackIndex =
        (_currentTrackIndex + 1) % _currentShuffledTracks.length;
    await _setCurrentTrack(_currentTrackIndex);

    debugPrint(
      '[AudioService] Moved to next track: ${_currentShuffledTracks[_currentTrackIndex].title}',
    );
  }

  // Предыдущий трек
  Future<void> previous() async {
    if (_currentShuffledTracks.isEmpty) return;

    _currentTrackIndex =
        (_currentTrackIndex - 1 + _currentShuffledTracks.length) %
        _currentShuffledTracks.length;
    await _setCurrentTrack(_currentTrackIndex);

    debugPrint(
      '[AudioService] Moved to previous track: ${_currentShuffledTracks[_currentTrackIndex].title}',
    );
  }

  // Добавление текущего трека в черный список
  Future<void> addCurrentTrackToBlacklist() async {
    final track = currentTrack;
    if (track != null && _blacklistService != null) {
      await _blacklistService!.addToBlacklist(track.id);
      debugPrint(
        '[AudioService] Added current track to blacklist: ${track.title}',
      );
    }
  }

  // Геттеры
  Playlist? get currentPlaylist => _currentPlaylist;
  List<Track> get currentShuffledTracks => _currentShuffledTracks;
  int get currentTrackIndex => _currentTrackIndex;
  Track? get currentTrack {
    // УДАЛЕНО: Логика замены трека на рекламный
    // Теперь всегда возвращаем обычный трек, даже во время рекламы

    return _currentShuffledTracks.isNotEmpty &&
            _currentTrackIndex < _currentShuffledTracks.length
        ? _currentShuffledTracks[_currentTrackIndex]
        : null;
  }

  bool get isPlaying => _audioPlayer.playing;
  bool get isPaused => !_audioPlayer.playing;
  bool get playing => _audioPlayer.playing;
  Duration get position => _audioPlayer.position;
  Duration get duration => _audioPlayer.duration ?? Duration.zero;

  PlayerState get playerState => _audioPlayer.playerState;

  Stream<Track?> get currentTrackStream async* {
    while (true) {
      yield currentTrack;
      await Future.delayed(const Duration(milliseconds: 100));
    }
  }

  Stream<Duration> get positionStream => _audioPlayer.positionStream;
  Stream<Duration?> get durationStream => _audioPlayer.durationStream;
  Stream<PlayerState> get playerStateStream => _audioPlayer.playerStateStream;

  // Добавляем слушатель для обработки ошибок воспроизведения
  void _setupErrorHandling() {
    _audioPlayer.playerStateStream.listen((playerState) {
      if (playerState.processingState == ProcessingState.completed) {
        debugPrint('[AudioService] Track completed, moving to next');
        next();
      } else if (playerState.processingState == ProcessingState.idle &&
          playerState.playing == false) {
        // Если плеер остановился неожиданно, пытаемся перейти к следующему треку
        debugPrint(
          '[AudioService] Player stopped unexpectedly, trying next track',
        );
        if (_currentShuffledTracks.length > 1) {
          next();
        }
      }
    });
  }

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

    // Плавно уменьшаем громкость перед рекламой (fade out)
    await _fadeOut(const Duration(milliseconds: 1000));

    // ВАЖНО: Проверяем, что громкость не осталась на 0
    debugPrint('[AudioService] Volume after fade out: ${_audioPlayer.volume}');

    // ВАЖНО: Убеждаемся, что громкость установлена на максимум для рекламы
    await _audioPlayer.setVolume(1.0);
    debugPrint(
      '[AudioService] Volume set to max for commercials: ${_audioPlayer.volume}',
    );

    // Уведомляем UI о начале рекламы (покажет индикатор "Реклама")
    onTrackChanged?.call();

    try {
      for (int i = 0; i < commercialTracks.length; i++) {
        final commercial = commercialTracks[i];
        debugPrint(
          '[AudioService] Playing commercial ${i + 1}/${commercialTracks.length}: ${commercial.url}',
        );

        // Проигрываем рекламный ролик
        try {
          // Устанавливаем громкость для рекламы (чуть выше обычной)
          await _audioPlayer.setVolume(1.0);
          debugPrint(
            '[AudioService] Commercial volume set to: ${_audioPlayer.volume}',
          );

          // Проверяем состояние плеера перед воспроизведением
          debugPrint(
            '[AudioService] Player state before play: ${_audioPlayer.playerState}',
          );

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
            debugPrint('[AudioService] Commercial file exists: $exists');
            if (exists) {
              final fileSize = await file.length();
              debugPrint(
                '[AudioService] Commercial file size: $fileSize bytes',
              );
            }
          } else {
            audioSource = commercial.url;
            debugPrint('[AudioService] Using commercial URL: $audioSource');
          }

          // Устанавливаем источник
          await _audioPlayer.setAudioSource(
            AudioSource.uri(Uri.parse(audioSource)),
          );

          debugPrint('[AudioService] Commercial source set successfully');

          // Запускаем воспроизведение
          await _audioPlayer.play();
          debugPrint('[AudioService] Commercial playback started');

          // Проверяем состояние плеера после запуска
          await Future.delayed(const Duration(milliseconds: 100));
          debugPrint(
            '[AudioService] Player state after play: ${_audioPlayer.playerState}',
          );
          debugPrint('[AudioService] Player playing: ${_audioPlayer.playing}');
          debugPrint('[AudioService] Player volume: ${_audioPlayer.volume}');

          // Проверяем продолжительность рекламного файла
          final duration = _audioPlayer.duration;
          debugPrint('[AudioService] Commercial duration: $duration');

          // Ждем завершения рекламного ролика с таймаутом
          try {
            await _audioPlayer.playerStateStream
                .firstWhere(
                  (state) => state.processingState == ProcessingState.completed,
                )
                .timeout(const Duration(seconds: 30));
          } catch (e) {
            debugPrint(
              '[AudioService] Commercial playback timeout or error: $e',
            );
            // Если реклама не завершилась за 30 секунд, продолжаем
          }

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
      _isPlayingCommercial = false;

      // ВАЖНО: Уведомляем UI о завершении рекламы (уберет индикатор "Реклама")
      onTrackChanged?.call();

      // Возвращаемся к музыке с сохраненной позицией
      if (_currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        final trackToResume = _currentShuffledTracks[_currentTrackIndex];
        debugPrint(
          '[AudioService] Resuming track: ${trackToResume.title} from position: $currentPosition',
        );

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

          // Устанавливаем источник и ждем готовности
          await _audioPlayer.setAudioSource(
            AudioSource.uri(Uri.parse(audioSource)),
          );
          debugPrint('[AudioService] Track source set successfully');

          // Устанавливаем позицию, с которой остановились
          await _audioPlayer.seek(currentPosition);
          debugPrint('[AudioService] Seeked to position: $currentPosition');

          // Возобновляем воспроизведение с fade in
          await _audioPlayer.play();
          debugPrint('[AudioService] Track playback resumed');

          // Плавно увеличиваем громкость после рекламы (fade in)
          await _fadeIn(const Duration(milliseconds: 1000));

          debugPrint(
            '[AudioService] Successfully resumed track from saved position with fade in',
          );
        } catch (e) {
          debugPrint('[AudioService] Error resuming track: $e');
          // Если не удалось возобновить, просто играем трек с начала
          try {
            await _audioPlayer.play();
            await _fadeIn(const Duration(milliseconds: 1000));
            debugPrint(
              '[AudioService] Resumed track from beginning due to error with fade in',
            );
          } catch (e2) {
            debugPrint('[AudioService] Failed to resume track completely: $e2');
          }
        }

        // ВАЖНО: Уведомляем UI о возврате к музыке
        onTrackChanged?.call();
      }
    }
  }

  /// Плавное уменьшение громкости (fade out)
  Future<void> _fadeOut(Duration duration) async {
    debugPrint('[AudioService] Fading out over ${duration.inSeconds} seconds');

    final steps = 50; // 50 шагов
    final stepDuration = duration.inMilliseconds ~/ steps;

    for (int i = steps; i >= 0; i--) {
      final volume = _normalVolume * (i / steps);
      await _audioPlayer.setVolume(volume);
      await Future.delayed(Duration(milliseconds: stepDuration));
    }

    debugPrint(
      '[AudioService] Fade out complete, final volume: ${_audioPlayer.volume}',
    );
  }

  /// Плавное увеличение громкости (fade in)
  Future<void> _fadeIn(Duration duration) async {
    debugPrint('[AudioService] Fading in over ${duration.inSeconds} seconds');

    final steps = 50; // 50 шагов
    final stepDuration = duration.inMilliseconds ~/ steps;

    for (int i = 0; i <= steps; i++) {
      final volume = _normalVolume * (i / steps);
      await _audioPlayer.setVolume(volume);
      await Future.delayed(Duration(milliseconds: stepDuration));
    }

    await _audioPlayer.setVolume(_normalVolume);
    debugPrint(
      '[AudioService] Fade in complete, final volume: ${_audioPlayer.volume}',
    );
  }

  /// Проверка, проигрывается ли сейчас реклама
  bool get isPlayingCommercial => _isPlayingCommercial;

  // Освобождение ресурсов
  void dispose() {
    _audioPlayer.dispose();
  }
}
