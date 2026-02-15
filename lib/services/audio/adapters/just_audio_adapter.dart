import 'dart:async';
import 'package:just_audio/just_audio.dart' as ja;
import 'i_audio_player.dart';

/// Адаптер для just_audio плеера
///
/// Оборачивает just_audio.AudioPlayer и реализует интерфейс IAudioPlayer.
/// Используется как текущая реализация и fallback если audioplayers не подойдет.
class JustAudioAdapter implements IAudioPlayer {
  final ja.AudioPlayer _player;

  /// Кеш последних значений для синхронного доступа
  Duration? _cachedPosition;
  Duration? _cachedDuration;
  PlayerState _cachedState = PlayerState.idle;

  StreamSubscription? _positionSubscription;
  StreamSubscription? _durationSubscription;
  StreamSubscription? _stateSubscription;

  /// Stream controllers для преобразования just_audio streams
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationController =
      StreamController<Duration?>.broadcast();
  final StreamController<PlayerState> _stateController =
      StreamController<PlayerState>.broadcast();

  JustAudioAdapter({ja.AudioPlayer? player}) : _player = player ?? ja.AudioPlayer() {
    _initializeStreams();
  }

  /// Инициализация streams для кеширования и преобразования
  void _initializeStreams() {
    // Position stream
    _positionSubscription = _player.positionStream.listen((position) {
      _cachedPosition = position;
      if (!_positionController.isClosed) {
        _positionController.add(position);
      }
    });

    // Duration stream
    _durationSubscription = _player.durationStream.listen((duration) {
      _cachedDuration = duration;
      if (!_durationController.isClosed) {
        _durationController.add(duration);
      }
    });

    // Player state stream - преобразуем just_audio ProcessingState в наш PlayerState
    _stateSubscription = _player.playerStateStream.listen((playerState) {
      final state = _mapJustAudioState(playerState);
      _cachedState = state;
      if (!_stateController.isClosed) {
        _stateController.add(state);
      }
    });
  }

  /// Маппинг just_audio ProcessingState в наш PlayerState
  PlayerState _mapJustAudioState(ja.PlayerState justAudioState) {
    switch (justAudioState.processingState) {
      case ja.ProcessingState.idle:
        return PlayerState.idle;
      case ja.ProcessingState.loading:
        return PlayerState.loading;
      case ja.ProcessingState.buffering:
        return PlayerState.buffering;
      case ja.ProcessingState.ready:
        if (justAudioState.playing) {
          return PlayerState.playing;
        } else {
          return PlayerState.paused;
        }
      case ja.ProcessingState.completed:
        return PlayerState.completed;
      default:
        return PlayerState.idle;
    }
  }

  @override
  Future<void> setSource(String url) async {
    try {
      _currentSourceUri = url;
      if (url.startsWith('http') || url.startsWith('https')) {
        await _player.setAudioSource(ja.AudioSource.uri(Uri.parse(url)));
      } else if (url.startsWith('file://')) {
        await _player.setAudioSource(ja.AudioSource.uri(Uri.parse(url)));
      } else {
        await _player.setAudioSource(ja.AudioSource.file(url));
      }
    } catch (e) {
      print('[JustAudioAdapter] Error setting source: $e');
      rethrow;
    }
  }

  @override
  Future<void> play() async {
    try {
      await _player.play();
    } catch (e) {
      print('[JustAudioAdapter] Error playing: $e');
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    try {
      await _player.pause();
    } catch (e) {
      print('[JustAudioAdapter] Error pausing: $e');
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _player.stop();
    } catch (e) {
      print('[JustAudioAdapter] Error stopping: $e');
      rethrow;
    }
  }

  @override
  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position);
    } catch (e) {
      print('[JustAudioAdapter] Error seeking: $e');
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      await _player.setVolume(volume);
    } catch (e) {
      print('[JustAudioAdapter] Error setting volume: $e');
      rethrow;
    }
  }

  @override
  double get volume => _player.volume;

  @override
  Future<void> dispose() async {
    // Закрыть подписки
    await _positionSubscription?.cancel();
    await _durationSubscription?.cancel();
    await _stateSubscription?.cancel();

    // Закрыть stream controllers
    await _positionController.close();
    await _durationController.close();
    await _stateController.close();

    // Освободить плеер
    await _player.dispose();
  }

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration?> get durationStream => _durationController.stream;

  @override
  Stream<PlayerState> get stateStream => _stateController.stream;

  @override
  bool get isPlaying => _player.playing;

  @override
  Duration? get position => _cachedPosition ?? _player.position;

  @override
  Duration? get duration => _cachedDuration ?? _player.duration;

  /// Получить доступ к оригинальному just_audio плееру (для совместимости)
  ja.AudioPlayer get underlyingPlayer => _player;

  @override
  bool get playing => _player.playing;

  @override
  dynamic get playerState => _player.playerState;

  @override
  Stream<bool> get playingStream => _player.playingStream;

  @override
  Stream<dynamic> get playerStateStream => _player.playerStateStream;

  @override
  Stream<dynamic> get playbackEventStream => _player.playbackEventStream;

  @override
  dynamic get audioSource => _player.audioSource;

  @override
  String? get currentSourceUri {
    if (_currentSourceUri != null) return _currentSourceUri;
    try {
      final source = _player.audioSource;
      if (source is ja.ProgressiveAudioSource) {
        return source.uri.toString();
      } else if (source is ja.UriAudioSource) {
        return source.uri.toString();
      }
    } catch (_) {}
    return null;
  }

  String? _currentSourceUri;

  /// Метод setAudioSource для обратной совместимости (deprecated, use setSource)
  @override
  Future<Duration?> setAudioSource(dynamic source) async {
    return await _player.setAudioSource(source as ja.AudioSource);
  }
}
