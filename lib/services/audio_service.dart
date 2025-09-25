import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'package:just_audio/just_audio.dart';
import 'package:flutter/foundation.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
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

  BlacklistService? _blacklistService;
  CacheService? _cacheService;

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
    debugPrint('[AudioService] Setting playlist: ${playlist.name}');

    // Останавливаем текущее воспроизведение
    await _audioPlayer.stop();

    // Очищаем текущее состояние
    _currentPlaylist = null;
    _currentShuffledTracks = [];
    _currentTrackIndex = 0;

    // Устанавливаем новый плейлист
    _currentPlaylist = playlist;

    // Обновляем локальные пути для треков
    await _updateLocalPaths();

    // Сразу перемешиваем треки
    _shuffleTracks();

    // Устанавливаем первый трек (уже перемешанный)
    if (_currentShuffledTracks.isNotEmpty) {
      await _setCurrentTrack(0);
    } else {
      debugPrint('[AudioService] No tracks available for playback');
    }

    debugPrint(
      '[AudioService] Playlist set successfully with ${_currentShuffledTracks.length} tracks',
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
    if (index < 0 || index >= _currentShuffledTracks.length) return;

    _currentTrackIndex = index;
    final track = _currentShuffledTracks[index];

    debugPrint(
      '[AudioService] Setting current track: ${track.title} (ID: ${track.id})',
    );

    // Определяем источник трека (локальный или URL)
    String? audioSource;

    // Сначала проверяем локальный файл
    final localPath = _getLocalPathForTrack(track);
    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists()) {
        audioSource = localPath;
        debugPrint('[AudioService] Using local file: $audioSource');
      } else {
        debugPrint('[AudioService] Local file not found: $localPath');
        // Удаляем из кеша, если файл не существует
        _localPathsCache.remove(track.id);
      }
    }

    // Если локальный файл не найден, проверяем интернет
    if (audioSource == null) {
      // Проверяем интернет
      final connectivity = await Connectivity().checkConnectivity();
      if (connectivity.contains(ConnectivityResult.none)) {
        debugPrint(
          '[AudioService] No internet and no local file for track: ${track.title}',
        );
        // Переходим к следующему треку
        if (_currentShuffledTracks.length > 1) {
          await next();
        } else {
          debugPrint('[AudioService] No more tracks available');
        }
        return;
      } else {
        audioSource = track.url;
        debugPrint('[AudioService] Using URL: $audioSource');
      }
    }

    if (audioSource == null) {
      debugPrint(
        '[AudioService] No audio source available for track: ${track.title}',
      );
      if (_currentShuffledTracks.length > 1) {
        await next();
      }
      return;
    }

    try {
      // Устанавливаем источник аудио
      await _audioPlayer.setAudioSource(
        AudioSource.uri(Uri.parse(audioSource)),
      );

      // Уведомляем о начале воспроизведения трека
      onTrackStarted?.call(track.id);

      // Обновляем localCoverPath для трека, если есть кешированная обложка
      await _updateTrackCoverPath(track);

      debugPrint('[AudioService] Track set successfully');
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
  Track? get currentTrack =>
      _currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length
      ? _currentShuffledTracks[_currentTrackIndex]
      : null;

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

  // Освобождение ресурсов
  void dispose() {
    _audioPlayer.dispose();
  }
}
