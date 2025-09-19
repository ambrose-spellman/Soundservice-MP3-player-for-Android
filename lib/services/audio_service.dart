import 'dart:async';
import 'dart:math';
import 'package:just_audio/just_audio.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';
import 'blacklist_service.dart';

class AudioPlayerService {
  final AudioPlayer _audioPlayer = AudioPlayer();
  Playlist? _currentPlaylist;
  List<Track> _currentShuffledTracks = [];
  int _currentTrackIndex = 0;
  bool _isShuffled = false;

  // Callback для уведомления о начале воспроизведения трека
  Function(int)? onTrackStarted;

  // Сервис черного списка
  BlacklistService? _blacklistService;

  // Stream контроллеры для уведомления о смене трека
  final StreamController<Track> _currentTrackController =
      StreamController<Track>.broadcast();

  // Геттеры
  Stream<Track> get currentTrackStream => _currentTrackController.stream;
  Stream<PlayerState> get playerStateStream => _audioPlayer.playerStateStream;
  Track? get currentTrack =>
      _currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length
      ? _currentShuffledTracks[_currentTrackIndex]
      : null;
  Stream<Duration?> get positionStream => _audioPlayer.positionStream;
  Stream<Duration?> get durationStream => _audioPlayer.durationStream;
  Duration? get position => _audioPlayer.position;
  Duration? get duration => _audioPlayer.duration;
  PlayerState get playerState => _audioPlayer.playerState;
  bool get playing => _audioPlayer.playing;

  AudioPlayerService() {
    // Слушаем изменения состояния плеера
    _audioPlayer.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.ready && state.playing) {
        // Трек начал воспроизводиться
        _onTrackStarted();
      } else if (state.processingState == ProcessingState.completed) {
        // Трек завершился
        debugPrint("AudioService: Track completed, moving to next");
        next();
      }
    });
  }

  // Обработка начала воспроизведения трека
  void _onTrackStarted() {
    if (_currentPlaylist != null && onTrackStarted != null) {
      debugPrint("AudioService: Track started, notifying ScheduleService");
      onTrackStarted!(_currentPlaylist!.id);
    }
  }

  // Установка сервиса черного списка
  void setBlacklistService(BlacklistService blacklistService) {
    _blacklistService = blacklistService;
  }

  // Загрузка текущего трека с возможностью автозапуска
  Future<void> _loadCurrentTrack({bool autoPlay = false}) async {
    if (_currentShuffledTracks.isEmpty) return;

    if (_currentTrackIndex >= _currentShuffledTracks.length) {
      _shuffleTracks();
    }

    final track = _currentShuffledTracks[_currentTrackIndex];
    try {
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        debugPrint("AudioService: Loading local file: ${track.localPath!}");
        await _audioPlayer.setFilePath(track.localPath!);
      } else {
        debugPrint("AudioService: Loading URL: ${track.url}");
        await _audioPlayer.setUrl(track.url);
      }

      // Уведомляем о смене трека
      _currentTrackController.add(track);

      if (autoPlay) {
        await _audioPlayer.play();
      } else {
        await _audioPlayer.pause();
      }
    } catch (e) {
      debugPrint("AudioService: Error setting audio source: $e");
    }
  }

  // Инициализация плейлиста БЕЗ автопроигрывания
  Future<void> setPlaylist(Playlist playlist) async {
    _currentPlaylist = playlist;
    _shuffleTracks(); // Это уже фильтрует треки по черному списку
    await _loadCurrentTrack();
  }

  // Рандомизация треков с учетом черного списка
  void _shuffleTracks() {
    if (_currentPlaylist == null || _currentPlaylist!.tracks.isEmpty) return;

    List<Track> availableTracks = _currentPlaylist!.tracks;

    // Фильтруем заблокированные треки
    if (_blacklistService != null) {
      availableTracks = _blacklistService!.filterPlaylistTracks(
        availableTracks,
      );
    }

    if (availableTracks.isEmpty) {
      debugPrint("AudioService: No available tracks after blacklist filtering");
      _currentShuffledTracks = [];
      return;
    }

    _currentShuffledTracks = List.from(availableTracks);
    _currentShuffledTracks.shuffle(Random());
    _currentTrackIndex = 0;
    _isShuffled = true;

    debugPrint(
      "AudioService: Shuffled ${_currentShuffledTracks.length} tracks (filtered from ${_currentPlaylist!.tracks.length})",
    );
  }

  // Управление воспроизведением
  Future<void> play() async {
    debugPrint("AudioService: play() called");
    if (_currentShuffledTracks.isEmpty) return;
    await _audioPlayer.play();
  }

  Future<void> pause() async {
    debugPrint("AudioService: pause() called");
    await _audioPlayer.pause();
  }

  Future<void> stop() async {
    debugPrint("AudioService: stop() called");
    await _audioPlayer.stop();
  }

  Future<void> next() async {
    debugPrint("AudioService: next() called");
    if (_currentShuffledTracks.isEmpty) return;

    _currentTrackIndex++;
    if (_currentTrackIndex >= _currentShuffledTracks.length) {
      _shuffleTracks(); // Новая перестановка
    }
    try {
      await _loadCurrentTrack(autoPlay: true);
      // Если не удалось проиграть трек, пробуем следующий
      if (!_audioPlayer.playing) {
        debugPrint("AudioService: Track did not start, trying next");
        _currentTrackIndex++;
        if (_currentTrackIndex >= _currentShuffledTracks.length) {
          _shuffleTracks();
        }
        await _loadCurrentTrack(autoPlay: true);
      }
    } catch (e) {
      debugPrint("AudioService: Error in next(): $e");
    }
  }

  Future<void> previous() async {
    debugPrint("AudioService: previous() called");
    if (_currentShuffledTracks.isEmpty) return;

    _currentTrackIndex--;
    if (_currentTrackIndex < 0) {
      _currentTrackIndex = _currentShuffledTracks.length - 1;
    }
    await _loadCurrentTrack(autoPlay: true);
  }

  Future<void> seek(Duration position) async {
    debugPrint("AudioService: seek($position) called");
    await _audioPlayer.seek(position);
  }

  // Добавление текущего трека в черный список
  Future<void> addCurrentTrackToBlacklist() async {
    final currentTrack = this.currentTrack;
    if (currentTrack != null && _blacklistService != null) {
      debugPrint(
        "AudioService: Adding track ${currentTrack.title} to blacklist",
      );

      // Добавляем в черный список
      await _blacklistService!.addToBlacklist(currentTrack.id);

      // Перемешиваем треки заново, исключая заблокированный
      _shuffleTracks();

      // Если есть доступные треки, переходим к следующему
      if (_currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        debugPrint("AudioService: Moving to next track after blacklisting");
        await _loadCurrentTrack(autoPlay: true);
      } else if (_currentShuffledTracks.isNotEmpty) {
        // Если индекс вышел за границы, начинаем сначала
        _currentTrackIndex = 0;
        await _loadCurrentTrack(autoPlay: true);
      } else {
        // Если больше нет треков, останавливаем воспроизведение
        debugPrint("AudioService: No more tracks available, stopping");
        await stop();
      }
    }
  }

  // Перефильтрация текущего плейлиста (вызывается при изменении черного списка)
  void refilterCurrentPlaylist() {
    if (_currentPlaylist != null) {
      debugPrint(
        "AudioService: Refiltering current playlist due to blacklist change",
      );
      _shuffleTracks();

      // Если текущий трек заблокирован, переходим к следующему
      if (_currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length) {
        final currentTrack = _currentShuffledTracks[_currentTrackIndex];
        if (_blacklistService != null &&
            _blacklistService!.isTrackBlacklisted(currentTrack.id)) {
          debugPrint(
            "AudioService: Current track is blacklisted, skipping to next",
          );
          next();
        }
      }
    }
  }

  // Очистка ресурсов
  void dispose() {
    _audioPlayer.dispose();
    _currentTrackController.close();
  }
}
