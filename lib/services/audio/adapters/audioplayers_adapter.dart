import 'dart:async';
import 'package:audioplayers/audioplayers.dart' as ap;
import 'package:just_audio/just_audio.dart' as ja;
import 'package:flutter/foundation.dart';
import 'i_audio_player.dart';

/// Адаптер для audioplayers библиотеки
///
/// Оборачивает audioplayers.AudioPlayer и реализует интерфейс IAudioPlayer.
/// Поддерживает множественные инстансы для crossfade.
/// Возвращает just_audio-совместимые объекты для playerState/playerStateStream.
class AudioPlayersAdapter implements IAudioPlayer {
  final ap.AudioPlayer _player;

  /// Кеш последних значений для синхронного доступа
  Duration? _cachedPosition;
  Duration? _cachedDuration;
  PlayerState _cachedState = PlayerState.idle;
  bool _isPlaying = false;
  double _volume = 1.0;
  String? _currentSourceUri;

  /// Флаг для подавления ложных completion событий при смене source
  bool _isChangingSource = false;

  /// Текущее ja-совместимое состояние (для playerState/playerStateStream)
  ja.ProcessingState _currentProcessingState = ja.ProcessingState.idle;

  StreamSubscription? _positionSubscription;
  StreamSubscription? _durationSubscription;
  StreamSubscription? _stateSubscription;
  StreamSubscription? _completeSubscription;

  /// Stream controllers для IAudioPlayer интерфейса
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationController =
      StreamController<Duration?>.broadcast();
  final StreamController<PlayerState> _stateController =
      StreamController<PlayerState>.broadcast();

  /// Stream controllers для just_audio совместимости
  final StreamController<ja.PlayerState> _playerStateController =
      StreamController<ja.PlayerState>.broadcast();
  final StreamController<bool> _playingController =
      StreamController<bool>.broadcast();

  AudioPlayersAdapter() : _player = ap.AudioPlayer() {
    _initializeStreams();
  }

  /// Конструктор с пользовательским плеером (для тестирования и crossfade)
  AudioPlayersAdapter.withPlayer(this._player) {
    _initializeStreams();
  }

  void _initializeStreams() {
    // Position stream
    _positionSubscription = _player.onPositionChanged.listen((position) {
      _cachedPosition = position;
      if (!_positionController.isClosed) {
        _positionController.add(position);
      }
    });

    // Duration stream
    _durationSubscription = _player.onDurationChanged.listen((duration) {
      _cachedDuration = duration;
      if (!_durationController.isClosed) {
        _durationController.add(duration);
      }
    });

    // Player state stream - маппим audioplayers состояния
    _stateSubscription = _player.onPlayerStateChanged.listen((state) {
      _isPlaying = state == ap.PlayerState.playing;
      final mappedState = _mapAudioPlayersState(state);
      _cachedState = mappedState;

      // Обновляем ja-совместимое состояние
      _currentProcessingState = _mapToJaProcessingState(state);

      if (!_stateController.isClosed) {
        _stateController.add(mappedState);
      }
      if (!_playerStateController.isClosed) {
        _playerStateController.add(
          ja.PlayerState(_isPlaying, _currentProcessingState),
        );
      }
      if (!_playingController.isClosed) {
        _playingController.add(_isPlaying);
      }
    });

    // Completion stream - трек завершен
    _completeSubscription = _player.onPlayerComplete.listen((_) {
      // Подавляем ложные completion при смене source (рекламa/переключение трека)
      if (_isChangingSource) {
        debugPrint('[AudioPlayersAdapter] Suppressed completion during source change');
        return;
      }

      _cachedState = PlayerState.completed;
      _isPlaying = false;
      _currentProcessingState = ja.ProcessingState.completed;

      if (!_stateController.isClosed) {
        _stateController.add(PlayerState.completed);
      }
      if (!_playerStateController.isClosed) {
        _playerStateController.add(
          ja.PlayerState(false, ja.ProcessingState.completed),
        );
      }
      if (!_playingController.isClosed) {
        _playingController.add(false);
      }
    });
  }

  /// Маппинг audioplayers состояния в наш PlayerState enum
  PlayerState _mapAudioPlayersState(ap.PlayerState state) {
    switch (state) {
      case ap.PlayerState.stopped:
        return PlayerState.stopped;
      case ap.PlayerState.playing:
        return PlayerState.playing;
      case ap.PlayerState.paused:
        return PlayerState.paused;
      case ap.PlayerState.completed:
        return PlayerState.completed;
      case ap.PlayerState.disposed:
        return PlayerState.idle;
    }
  }

  /// Маппинг audioplayers состояния в just_audio ProcessingState
  ja.ProcessingState _mapToJaProcessingState(ap.PlayerState state) {
    switch (state) {
      case ap.PlayerState.stopped:
        return ja.ProcessingState.idle;
      case ap.PlayerState.playing:
        return ja.ProcessingState.ready;
      case ap.PlayerState.paused:
        return ja.ProcessingState.ready;
      case ap.PlayerState.completed:
        return ja.ProcessingState.completed;
      case ap.PlayerState.disposed:
        return ja.ProcessingState.idle;
    }
  }

  @override
  Future<void> setSource(String url) async {
    try {
      _isChangingSource = true; // Подавляем ложные completion
      _currentSourceUri = url;

      // Эмулируем loading состояние
      _currentProcessingState = ja.ProcessingState.loading;
      _cachedState = PlayerState.loading;
      if (!_stateController.isClosed) {
        _stateController.add(PlayerState.loading);
      }
      if (!_playerStateController.isClosed) {
        _playerStateController.add(
          ja.PlayerState(_isPlaying, ja.ProcessingState.loading),
        );
      }

      if (url.startsWith('http') || url.startsWith('https')) {
        await _player.setSource(ap.UrlSource(url));
      } else if (url.startsWith('file://')) {
        final filePath = Uri.parse(url).toFilePath();
        await _player.setSource(ap.DeviceFileSource(filePath));
      } else {
        await _player.setSource(ap.DeviceFileSource(url));
      }

      _isChangingSource = false; // Source загружен, разрешаем completion

      // Эмулируем ready состояние после загрузки
      _currentProcessingState = ja.ProcessingState.ready;
      _cachedState = PlayerState.ready;
      if (!_stateController.isClosed) {
        _stateController.add(PlayerState.ready);
      }
      if (!_playerStateController.isClosed) {
        _playerStateController.add(
          ja.PlayerState(_isPlaying, ja.ProcessingState.ready),
        );
      }
    } catch (e) {
      _isChangingSource = false; // Сбрасываем даже при ошибке
      debugPrint('[AudioPlayersAdapter] Error setting source: $e');
      rethrow;
    }
  }

  @override
  Future<void> play() async {
    try {
      await _player.resume();
    } catch (e) {
      debugPrint('[AudioPlayersAdapter] Error playing: $e');
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    try {
      await _player.pause();
    } catch (e) {
      debugPrint('[AudioPlayersAdapter] Error pausing: $e');
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _player.stop();
      _currentProcessingState = ja.ProcessingState.idle;
    } catch (e) {
      debugPrint('[AudioPlayersAdapter] Error stopping: $e');
      rethrow;
    }
  }

  @override
  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position);
    } catch (e) {
      debugPrint('[AudioPlayersAdapter] Error seeking: $e');
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      _volume = volume;
      await _player.setVolume(volume);
    } catch (e) {
      debugPrint('[AudioPlayersAdapter] Error setting volume: $e');
      rethrow;
    }
  }

  @override
  double get volume => _volume;

  @override
  Future<void> dispose() async {
    await _positionSubscription?.cancel();
    await _durationSubscription?.cancel();
    await _stateSubscription?.cancel();
    await _completeSubscription?.cancel();

    await _positionController.close();
    await _durationController.close();
    await _stateController.close();
    await _playerStateController.close();
    await _playingController.close();

    await _player.dispose();
  }

  // ========== Stream Properties ==========

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration?> get durationStream => _durationController.stream;

  @override
  Stream<PlayerState> get stateStream => _stateController.stream;

  // ========== Sync Properties ==========

  @override
  bool get isPlaying => _isPlaying;

  @override
  Duration? get position => _cachedPosition;

  @override
  Duration? get duration => _cachedDuration;

  @override
  bool get playing => _isPlaying;

  // ========== just_audio Compatibility ==========

  @override
  dynamic get playerState =>
      ja.PlayerState(_isPlaying, _currentProcessingState);

  @override
  Stream<bool> get playingStream => _playingController.stream;

  @override
  Stream<dynamic> get playerStateStream => _playerStateController.stream;

  @override
  Stream<dynamic> get playbackEventStream =>
      _playerStateController.stream; // Используем тот же stream

  @override
  dynamic get audioSource => null; // Не используется напрямую

  @override
  String? get currentSourceUri => _currentSourceUri;

  @override
  Future<Duration?> setAudioSource(dynamic source) async {
    // Извлекаем URI из just_audio AudioSource (для обратной совместимости)
    if (source is ja.UriAudioSource) {
      final uri = source.uri.toString();
      await setSource(uri);
      return _cachedDuration;
    } else if (source is ja.ProgressiveAudioSource) {
      final uri = source.uri.toString();
      await setSource(uri);
      return _cachedDuration;
    }
    debugPrint('[AudioPlayersAdapter] Unknown audio source type: ${source.runtimeType}');
    return null;
  }

  /// Получить доступ к audioplayers плееру (для crossfade)
  ap.AudioPlayer get underlyingPlayer => _player;
}
