import 'dart:async';
import 'package:flutter/foundation.dart';
import '../adapters/i_audio_player.dart';
import '../adapters/audioplayers_adapter.dart';

/// Контроллер для истинного crossfade между двумя аудио плеерами.
///
/// Управляет двумя AudioPlayersAdapter инстансами и переключает между ними
/// для плавного crossfade перехода. Реализует IAudioPlayer для прозрачной
/// замены одиночного плеера в AudioPlayerService.
class CrossfadeController implements IAudioPlayer {
  final AudioPlayersAdapter _playerA;
  final AudioPlayersAdapter _playerB;
  late AudioPlayersAdapter _activePlayer;
  late AudioPlayersAdapter _standbyPlayer;

  bool _isCrossfading = false;
  double _normalVolume = 1.0;

  // Stream controllers (объединяют потоки от активного плеера)
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationController =
      StreamController<Duration?>.broadcast();
  final StreamController<PlayerState> _stateController =
      StreamController<PlayerState>.broadcast();
  final StreamController<dynamic> _playerStateController =
      StreamController<dynamic>.broadcast();
  final StreamController<bool> _playingController =
      StreamController<bool>.broadcast();

  // Подписки на потоки активного плеера
  StreamSubscription? _positionSub;
  StreamSubscription? _durationSub;
  StreamSubscription? _stateSub;
  StreamSubscription? _playerStateSub;
  StreamSubscription? _playingSub;

  CrossfadeController()
      : _playerA = AudioPlayersAdapter(),
        _playerB = AudioPlayersAdapter() {
    _activePlayer = _playerA;
    _standbyPlayer = _playerB;
    _subscribeToPlayer(_activePlayer);
  }

  /// Подписаться на потоки плеера и перенаправить через свои контроллеры.
  /// Вызывается при создании и при переключении активного плеера (crossfade).
  void _subscribeToPlayer(AudioPlayersAdapter player) {
    _positionSub?.cancel();
    _durationSub?.cancel();
    _stateSub?.cancel();
    _playerStateSub?.cancel();
    _playingSub?.cancel();

    _positionSub = player.positionStream.listen((p) {
      if (!_positionController.isClosed) _positionController.add(p);
    });
    _durationSub = player.durationStream.listen((d) {
      if (!_durationController.isClosed) _durationController.add(d);
    });
    _stateSub = player.stateStream.listen((s) {
      if (!_stateController.isClosed) _stateController.add(s);
    });
    _playerStateSub = player.playerStateStream.listen((s) {
      if (!_playerStateController.isClosed) _playerStateController.add(s);
    });
    _playingSub = player.playingStream.listen((p) {
      if (!_playingController.isClosed) _playingController.add(p);
    });
  }

  // ===== IAudioPlayer implementation (делегирует активному плееру) =====

  @override
  Future<void> setSource(String url) => _activePlayer.setSource(url);

  @override
  Future<void> play() => _activePlayer.play();

  @override
  Future<void> pause() => _activePlayer.pause();

  @override
  Future<void> stop() async {
    await _activePlayer.stop();
    // Также останавливаем standby если шел crossfade
    if (_isCrossfading) {
      cancelCrossfade();
      try {
        await _standbyPlayer.stop();
      } catch (_) {}
    }
  }

  @override
  Future<void> seek(Duration position) => _activePlayer.seek(position);

  @override
  Future<void> setVolume(double volume) async {
    // Не обновляем _normalVolume во время crossfade (громкость управляется fade логикой)
    if (!_isCrossfading) {
      _normalVolume = volume;
    }
    await _activePlayer.setVolume(volume);
  }

  @override
  double get volume => _activePlayer.volume;

  @override
  Future<void> dispose() async {
    cancelCrossfade();

    await _positionSub?.cancel();
    await _durationSub?.cancel();
    await _stateSub?.cancel();
    await _playerStateSub?.cancel();
    await _playingSub?.cancel();

    await _positionController.close();
    await _durationController.close();
    await _stateController.close();
    await _playerStateController.close();
    await _playingController.close();

    await _playerA.dispose();
    await _playerB.dispose();
  }

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration?> get durationStream => _durationController.stream;

  @override
  Stream<PlayerState> get stateStream => _stateController.stream;

  @override
  bool get isPlaying => _activePlayer.isPlaying;

  @override
  Duration? get position => _activePlayer.position;

  @override
  Duration? get duration => _activePlayer.duration;

  @override
  bool get playing => _activePlayer.playing;

  @override
  dynamic get playerState => _activePlayer.playerState;

  @override
  Stream<bool> get playingStream => _playingController.stream;

  @override
  Stream<dynamic> get playerStateStream => _playerStateController.stream;

  @override
  Stream<dynamic> get playbackEventStream => _playerStateController.stream;

  @override
  dynamic get audioSource => _activePlayer.audioSource;

  @override
  String? get currentSourceUri => _activePlayer.currentSourceUri;

  @override
  Future<Duration?> setAudioSource(dynamic source) =>
      _activePlayer.setAudioSource(source);

  // ===== CROSSFADE =====

  /// Идет ли сейчас crossfade
  bool get isCrossfading => _isCrossfading;

  /// Нормальная громкость (для расчетов fade)
  double get normalVolume => _normalVolume;
  set normalVolume(double value) => _normalVolume = value;

  /// Подготовить следующий трек на standby плеере (загрузить без воспроизведения).
  Future<void> prepareNextTrack(String url) async {
    debugPrint('[Crossfade] Preparing next track on standby player');
    await _standbyPlayer.setSource(url);
    await _standbyPlayer.setVolume(0.0);
    debugPrint('[Crossfade] Next track prepared');
  }

  /// Выполнить истинный crossfade: параллельный fade-out активного / fade-in standby.
  ///
  /// После завершения crossfade standby становится активным и наоборот.
  /// [duration] — длительность crossfade (по умолчанию 4 секунды)
  /// [normalVolume] — целевая громкость для fade-in (переопределяет _normalVolume)
  Future<void> executeCrossfade({
    Duration duration = const Duration(seconds: 4),
    double? normalVolume,
  }) async {
    if (_isCrossfading) {
      debugPrint('[Crossfade] Already crossfading, ignoring');
      return;
    }

    final targetVolume = normalVolume ?? _normalVolume;
    _isCrossfading = true;
    debugPrint(
      '[Crossfade] Starting ${duration.inSeconds}s crossfade (volume: $targetVolume)',
    );

    try {
      // Запускаем standby плеер с нулевой громкостью
      await _standbyPlayer.play();

      // Переключаем потоки на standby плеер (UI показывает новый трек)
      _subscribeToPlayer(_standbyPlayer);

      // Параллельный fade-out старого / fade-in нового
      await Future.wait([
        _fadePlayer(_activePlayer, targetVolume, 0.0, duration),
        _fadePlayer(_standbyPlayer, 0.0, targetVolume, duration),
      ]);

      // Останавливаем старый плеер и восстанавливаем громкость
      await _activePlayer.stop();
      await _activePlayer.setVolume(targetVolume);

      // Swap плееров
      final temp = _activePlayer;
      _activePlayer = _standbyPlayer;
      _standbyPlayer = temp;

      debugPrint('[Crossfade] Crossfade completed, players swapped');
    } catch (e) {
      debugPrint('[Crossfade] Error during crossfade: $e');
      // Восстанавливаем состояние
      await _activePlayer.setVolume(targetVolume);
      try {
        await _standbyPlayer.stop();
      } catch (_) {}
      // Переподписываемся на активный плеер
      _subscribeToPlayer(_activePlayer);
    } finally {
      _isCrossfading = false;
    }
  }

  /// Плавно изменить громкость плеера от startVol до endVol за duration.
  Future<void> _fadePlayer(
    IAudioPlayer player,
    double startVol,
    double endVol,
    Duration duration,
  ) async {
    const steps = 40; // 40 шагов (~100ms каждый при 4 секундах)
    final stepDuration = duration.inMilliseconds ~/ steps;
    final volumeDiff = endVol - startVol;

    for (int i = 0; i <= steps; i++) {
      if (!_isCrossfading) break; // Crossfade отменён

      final volume = (startVol + (volumeDiff * (i / steps))).clamp(0.0, 2.0);
      player.setVolume(volume).catchError((e) {
        debugPrint('[Crossfade] Error setting volume: $e');
      });

      await Future.delayed(Duration(milliseconds: stepDuration));
    }

    await player.setVolume(endVol.clamp(0.0, 2.0));
  }

  /// Отменить активный crossfade.
  void cancelCrossfade() {
    if (_isCrossfading) {
      debugPrint('[Crossfade] Cancelling crossfade');
      _isCrossfading = false;
    }
  }
}
