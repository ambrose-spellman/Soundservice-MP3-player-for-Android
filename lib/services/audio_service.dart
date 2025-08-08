import 'dart:math';
import 'package:just_audio/just_audio.dart';
import '../models/playlist.dart';
import 'package:flutter/foundation.dart';

class AudioPlayerService {
  final AudioPlayer _audioPlayer = AudioPlayer();
  List<Track> _currentShuffledTracks = [];
  int _currentTrackIndex = 0;
  Playlist? _currentPlaylist;
  double _volumeBeforeMute = 1.0;
  bool _isShuffled = false;

  AudioPlayer get player => _audioPlayer;

  // Геттеры для состояния
  Track? get currentTrack =>
      _currentShuffledTracks.isNotEmpty &&
          _currentTrackIndex < _currentShuffledTracks.length
      ? _currentShuffledTracks[_currentTrackIndex]
      : null;
  Playlist? get currentPlaylist => _currentPlaylist;
  bool get isShuffled => _isShuffled;
  Stream<PlayerState> get playerStateStream => _audioPlayer.playerStateStream;
  Stream<Duration?> get positionStream => _audioPlayer.positionStream;
  Stream<Duration?> get bufferedPositionStream =>
      _audioPlayer.bufferedPositionStream;
  Stream<Duration?> get durationStream => _audioPlayer.durationStream;

  PlayerState get playerState => _audioPlayer.playerState;
  Duration? get position => _audioPlayer.position;
  Duration? get duration => _audioPlayer.duration;
  bool get isPlaying => _audioPlayer.playing;

  Stream<double> get volumeStream => _audioPlayer.volumeStream;
  double get volume => _audioPlayer.volume;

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
    _shuffleTracks();
    await _loadCurrentTrack();
  }

  // Рандомизация треков
  void _shuffleTracks() {
    if (_currentPlaylist == null || _currentPlaylist!.tracks.isEmpty) return;

    _currentShuffledTracks = List.from(_currentPlaylist!.tracks);
    _currentShuffledTracks.shuffle(Random());
    _currentTrackIndex = 0;
    _isShuffled = true;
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

  Future<void> setVolume(double volume) async {
    debugPrint("AudioService: setVolume($volume) called");
    await _audioPlayer.setVolume(volume);
  }

  Future<void> toggleMute() async {
    if (_audioPlayer.volume > 0) {
      // Mute
      _volumeBeforeMute = _audioPlayer.volume;
      await _audioPlayer.setVolume(0.0);
      debugPrint("AudioService: muted. Volume was $_volumeBeforeMute");
    } else {
      // Unmute
      await _audioPlayer.setVolume(
        _volumeBeforeMute > 0 ? _volumeBeforeMute : 1.0,
      );
      debugPrint("AudioService: unmuted. Volume set to $_volumeBeforeMute");
    }
  }

  void _setupAudioHandler() {
    _audioPlayer.playerStateStream.listen((state) {
      debugPrint(
        "AudioService: Player state changed: ${state.processingState}",
      );
      if (state.processingState == ProcessingState.completed) {
        debugPrint("AudioService: Track completed, switching to next");
        next(); // Автоматически переключаем на следующий трек
      }
    });
  }

  // Настройка фонового воспроизведения
  void _setupBackgroundPlayback() {
    // Базовые настройки для фонового воспроизведения
    debugPrint("AudioService: Setting up background playback");
  }

  // Инициализация
  AudioPlayerService() {
    _setupAudioHandler();
    _setupBackgroundPlayback();
  }

  // Очистка ресурсов
  Future<void> dispose() async {
    await _audioPlayer.dispose();
  }
}
