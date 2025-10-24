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
import 'api_service.dart';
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

  // Callback для получения оригинального плейлиста
  Function(int playlistId)? onGetOriginalPlaylist;

  BlacklistService? _blacklistService;
  CacheService? _cacheService;
  ApiService? _apiService;
  String? _authCode; // Код авторизации для отправки треков на сервер
  Timer? _refreshTracksTimer;

  // Реклама
  bool _isPlayingCommercial = false;
  double _normalVolume = 1.0; // Нормальная громкость музыки

  // Фоновое воспроизведение (удалено)
  // BackgroundAudioHandler? _backgroundHandler;
  bool _wasPlaying = false; // Флаг для отслеживания состояния воспроизведения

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
        await next(
          true,
        ); // Используем быстрый режим для автоматического переключения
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

  // Установка API сервиса
  void setApiService(ApiService apiService) {
    _apiService = apiService;
  }

  // Установка кода авторизации
  void setAuthCode(String authCode) {
    _authCode = authCode;
    debugPrint('[AudioService] AuthCode set: ${authCode.substring(0, 3)}***');
  }

  // Установка фонового обработчика (удалено)
  // void setBackgroundHandler(BackgroundAudioHandler handler) {
  //   _backgroundHandler = handler;
  //   _backgroundHandler!.setAudioPlayer(_audioPlayer);
  // }

  // Установка плейлиста с правильной последовательностью
  Future<void> setPlaylist(
    Playlist playlist, {
    bool isInitialization = false,
  }) async {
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

    // ФИЛЬТРУЕМ: Берем только скачанные треки для воспроизведения
    await _filterDownloadedTracks();

    // Сразу перемешиваем только скачанные треки
    _shuffleTracks();

    // Устанавливаем первый трек (уже перемешанный)
    if (_currentShuffledTracks.isNotEmpty) {
      debugPrint('[AudioService] Setting first track of new playlist');
      // При инициализации не уведомляем о начале трека, чтобы не показывать предыдущий трек
      await _setCurrentTrack(0, 0, isInitialization);
      debugPrint(
        '[AudioService] Playlist set, waiting for user to start playback',
      );
    } else {
      debugPrint('[AudioService] No tracks available for playback');
    }

    debugPrint(
      '[AudioService] Playlist "${playlist.name}" set successfully with ${_currentShuffledTracks.length} tracks',
    );

    // Запускаем периодическую проверку новых скачанных треков
    _startRefreshTracksTimer();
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

      // Перемешиваем треки заново
      _shuffleTracks();

      debugPrint(
        '[AudioService] Плейлист обновлен с ${newDownloadedTracks.length} скачанными треками',
      );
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

  // Установка текущего трека
  Future<void> _setCurrentTrack(
    int index, [
    int skipAttempts = 0,
    bool isInitialization = false,
  ]) async {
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
        await _setCurrentTrack(nextIndex, skipAttempts + 1);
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
        // Используем умную валидацию с проверкой ожидаемого размера
        isValid = await cachedTrack.isAudioValid();
        if (!isValid) {
          debugPrint(
            '[AudioService] ВНИМАНИЕ: Файл поврежден (ожидаемый размер: ${cachedTrack.expectedAudioSize} байт), удаляем',
          );
          try {
            final file = File(localPath);
            if (await file.exists()) {
              await file.delete();
            }
            _localPathsCache.remove(track.id);
            debugPrint(
              '[AudioService] Поврежденный файл удален, будет перезагружен',
            );
          } catch (e) {
            debugPrint(
              '[AudioService] Ошибка удаления поврежденного файла: $e',
            );
          }
        }
      } else {
        // Fallback для файлов без метаданных - простая проверка существования
        final file = File(localPath);
        if (await file.exists()) {
          final fileSize = await file.length();
          isValid = fileSize > 0;
          debugPrint(
            '[AudioService] Using local file (no metadata): $localPath (size: $fileSize bytes)',
          );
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
            await next();
          }
          return;
        }
      }
    }

    try {
      // Плавно уменьшаем громкость перед переключением (fade out)
      if (_wasPlaying) {
        await _fadeOut(const Duration(milliseconds: 300));
        debugPrint('[AudioService] Fade out completed before switching');
      }

      // Останавливаем текущий трек
      await _audioPlayer.stop();
      debugPrint('[AudioService] Stopped current track before switching');

      // ВСЕГДА устанавливаем источник как локальный файл из кеша
      debugPrint(
        '[AudioService] Setting audio source from cache: $audioSource',
      );
      await _audioPlayer.setAudioSource(
        AudioSource.uri(Uri.parse(audioSource)),
      );

      // Уведомляем о начале воспроизведения трека только если это не инициализация
      if (!isInitialization) {
        onTrackStarted?.call(track.id);
        debugPrint('[AudioService] Notified track started: ${track.id}');
      } else {
        debugPrint(
          '[AudioService] Skipping track started notification during initialization',
        );
      }

      // Отправка трека на сервер временно отключена
      // if (_apiService != null && _authCode != null) {
      //   debugPrint(
      //     '[AudioService] Sending current song to server: ${track.id}',
      //   );
      //   _apiService!.sendCurrentSong(track.id, _authCode!).catchError((e) {
      //     debugPrint('[AudioService] Error sending current song to server: $e');
      //   });
      // }

      // Обновляем localCoverPath для трека в фоне (не блокируем переключение)
      _updateTrackCoverPath(track).catchError((e) {
        debugPrint('[AudioService] Error updating cover path: $e');
      });

      debugPrint('[AudioService] Track set successfully from cache');
    } catch (e) {
      debugPrint('[AudioService] Error setting track: $e');
      // При ошибке переходим к следующему треку
      if (_currentShuffledTracks.length > 1) {
        await next();
      }
    }
  }

  // Быстрая установка текущего трека (без fade эффектов)
  Future<void> _setCurrentTrackQuick(
    int index, [
    int skipAttempts = 0,
    bool isInitialization = false,
  ]) async {
    if (_currentShuffledTracks.isEmpty ||
        index >= _currentShuffledTracks.length) {
      debugPrint('[AudioService] Invalid track index: $index');
      return;
    }

    final track = _currentShuffledTracks[index];
    debugPrint(
      '[AudioService] Quick setting current track: ${track.title} (ID: ${track.id})',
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
        await _setCurrentTrackQuick(nextIndex, skipAttempts + 1);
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
        // Используем умную валидацию с проверкой ожидаемого размера
        isValid = await cachedTrack.isAudioValid();
        if (!isValid) {
          debugPrint(
            '[AudioService] ВНИМАНИЕ: Файл поврежден (ожидаемый размер: ${cachedTrack.expectedAudioSize} байт), удаляем',
          );
          try {
            final file = File(localPath);
            if (await file.exists()) {
              await file.delete();
            }
            _localPathsCache.remove(track.id);
            debugPrint(
              '[AudioService] Поврежденный файл удален, будет перезагружен',
            );
          } catch (e) {
            debugPrint(
              '[AudioService] Ошибка удаления поврежденного файла: $e',
            );
          }
        }
      } else {
        // Fallback для файлов без метаданных - простая проверка существования
        final file = File(localPath);
        if (await file.exists()) {
          final fileSize = await file.length();
          isValid = fileSize > 0;
          debugPrint(
            '[AudioService] Using local file (no metadata): $localPath (size: $fileSize bytes)',
          );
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
          await nextQuick();
        } else {
          debugPrint('[AudioService] No more tracks available');
        }
        return;
      } else {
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
            } else {
              debugPrint(
                '[AudioService] Failed to download track ${track.id} to cache',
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
            await nextQuick();
          }
          return;
        }
      }
    }

    try {
      // Мгновенная установка нового источника (это автоматически остановит предыдущий)
      debugPrint(
        '[AudioService] Quick setting audio source from cache: $audioSource',
      );
      await _audioPlayer.setAudioSource(
        AudioSource.uri(Uri.parse(audioSource)),
      );

      // Уведомляем о начале воспроизведения трека только если это не инициализация
      if (!isInitialization) {
        onTrackStarted?.call(track.id);
        debugPrint('[AudioService] Notified track started: ${track.id}');
      } else {
        debugPrint(
          '[AudioService] Skipping track started notification during initialization',
        );
      }

      // Отправка трека на сервер временно отключена
      // if (_apiService != null && _authCode != null) {
      //   debugPrint(
      //     '[AudioService] Sending current song to server: ${track.id}',
      //   );
      //   _apiService!.sendCurrentSong(track.id, _authCode!).catchError((e) {
      //     debugPrint('[AudioService] Error sending current song to server: $e');
      //   });
      // }

      // Обновляем localCoverPath для трека в фоне (не блокируем переключение)
      _updateTrackCoverPath(track).catchError((e) {
        debugPrint('[AudioService] Error updating cover path: $e');
      });

      debugPrint('[AudioService] Track set quickly from cache');
    } catch (e) {
      debugPrint('[AudioService] Error setting track quickly: $e');
      // При ошибке переходим к следующему треку
      if (_currentShuffledTracks.length > 1) {
        await nextQuick();
      }
    }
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

  // Воспроизведение (универсальный метод)
  Future<void> play([bool useQuickMode = false]) async {
    try {
      // Убеждаемся, что громкость установлена правильно
      await _audioPlayer.setVolume(_normalVolume);

      await _audioPlayer.play();
      _wasPlaying = true;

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
      // Плавно уменьшаем громкость перед паузой (fade out)
      await _fadeOut(const Duration(milliseconds: 300));

      await _audioPlayer.pause();
      _wasPlaying = false;
      debugPrint('[AudioService] Playback paused with fade out');
    } catch (e) {
      debugPrint('[AudioService] Error pausing playback: $e');
    }
  }

  // Остановка
  Future<void> stop() async {
    try {
      // Плавно уменьшаем громкость перед остановкой (fade out)
      await _fadeOut(const Duration(milliseconds: 300));

      await _audioPlayer.stop();
      _wasPlaying = false;
      debugPrint('[AudioService] Playback stopped with fade out');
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

  // Следующий трек (универсальный метод)
  Future<void> next([bool useQuickMode = false]) async {
    if (_currentShuffledTracks.isEmpty) return;

    final wasPlaying = _audioPlayer.playing;
    _currentTrackIndex =
        (_currentTrackIndex + 1) % _currentShuffledTracks.length;

    // Устанавливаем новый трек (с fade эффектами или быстро)
    if (useQuickMode) {
      await _setCurrentTrackQuick(_currentTrackIndex);
      debugPrint(
        '[AudioService] Quick moved to next track: ${_currentShuffledTracks[_currentTrackIndex].title}',
      );
    } else {
      await _setCurrentTrack(_currentTrackIndex);
      debugPrint(
        '[AudioService] Moved to next track: ${_currentShuffledTracks[_currentTrackIndex].title}',
      );
    }

    // Автоматически запускаем воспроизведение если плеер был в состоянии воспроизведения
    if (wasPlaying) {
      await play(useQuickMode);
      if (useQuickMode) {
        debugPrint('[AudioService] Auto-started playing next track quickly');
      } else {
        debugPrint('[AudioService] Auto-started playing next track');
      }
    }
  }

  // Быстрое переключение на следующий трек (для обратной совместимости)
  Future<void> nextQuick() async {
    await next(true);
  }

  // Предыдущий трек
  Future<void> previous() async {
    if (_currentShuffledTracks.isEmpty) return;

    final wasPlaying = _audioPlayer.playing;
    _currentTrackIndex =
        (_currentTrackIndex - 1 + _currentShuffledTracks.length) %
        _currentShuffledTracks.length;
    await _setCurrentTrack(_currentTrackIndex);

    debugPrint(
      '[AudioService] Moved to previous track: ${_currentShuffledTracks[_currentTrackIndex].title}',
    );

    // Автоматически запускаем воспроизведение если плеер был в состоянии воспроизведения
    if (wasPlaying) {
      await play();
      debugPrint('[AudioService] Auto-started playing previous track');
    }
  }

  // Добавление текущего трека в черный список (оптимизированная версия)
  Future<void> addCurrentTrackToBlacklist() async {
    final track = currentTrack;
    if (track != null && _blacklistService != null) {
      // Сохраняем состояние воспроизведения
      final wasPlaying = _audioPlayer.playing;
      debugPrint(
        '[AudioService] Adding to blacklist: ${track.title} (wasPlaying: $wasPlaying)',
      );

      // Добавляем в черный список и сразу переключаемся на следующий трек
      await _blacklistService!.addToBlacklist(track.id);

      // Мгновенно переключаемся на следующий трек (без fade out)
      _currentTrackIndex =
          (_currentTrackIndex + 1) % _currentShuffledTracks.length;
      await _setCurrentTrackQuick(_currentTrackIndex);

      // Если играл, сразу запускаем следующий трек
      if (wasPlaying) {
        await _audioPlayer.play();
        _wasPlaying = true;
        debugPrint('[AudioService] Next track started immediately');
      }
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

  Stream<Track?> get currentTrackStream {
    return Stream.periodic(
      const Duration(milliseconds: 100),
      (_) => currentTrack,
    );
  }

  Stream<Duration> get positionStream => _audioPlayer.positionStream;
  Stream<Duration?> get durationStream => _audioPlayer.durationStream;
  Stream<PlayerState> get playerStateStream => _audioPlayer.playerStateStream;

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

          // Ждем завершения рекламного ролика с динамическим таймаутом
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

          // Ждем загрузки трека
          await Future.delayed(const Duration(milliseconds: 100));
          debugPrint(
            '[AudioService] Track loaded, processing state: ${_audioPlayer.playerState.processingState}',
          );

          // Устанавливаем позицию, с которой остановились
          await _audioPlayer.seek(currentPosition);
          debugPrint('[AudioService] Seeked to position: $currentPosition');

          // Возобновляем воспроизведение с fade in
          await _audioPlayer.play();
          debugPrint('[AudioService] Track playback resumed');

          // Проверяем, что плеер действительно запустился
          await Future.delayed(const Duration(milliseconds: 100));
          debugPrint(
            '[AudioService] Player playing after resume: ${_audioPlayer.playing}',
          );
          debugPrint(
            '[AudioService] Player processing state after resume: ${_audioPlayer.playerState.processingState}',
          );

          if (!_audioPlayer.playing) {
            debugPrint(
              '[AudioService] Player not playing, attempting restart...',
            );
            await _audioPlayer.play();
            await Future.delayed(const Duration(milliseconds: 100));
            debugPrint(
              '[AudioService] Player restarted: ${_audioPlayer.playing}',
            );
          }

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
    _stopRefreshTracksTimer();
    _audioPlayer.dispose();
  }
}
