import 'dart:async';

/// Абстракция аудио плеера для переключения между just_audio и audioplayers
///
/// Этот интерфейс позволяет легко менять реализацию аудио плеера
/// без изменения кода AudioPlayerService.
abstract class IAudioPlayer {
  /// Установить источник аудио (URL или локальный путь к файлу)
  Future<void> setSource(String url);

  /// Начать воспроизведение
  Future<void> play();

  /// Приостановить воспроизведение
  Future<void> pause();

  /// Остановить воспроизведение
  Future<void> stop();

  /// Перемотать на указанную позицию
  Future<void> seek(Duration position);

  /// Установить громкость (0.0 - 1.0)
  Future<void> setVolume(double volume);

  /// Получить текущую громкость (0.0 - 1.0)
  double get volume;

  /// Установить источник аудио (для совместимости с just_audio)
  Future<Duration?> setAudioSource(dynamic source);

  /// Освободить ресурсы плеера
  Future<void> dispose();

  /// Stream текущей позиции воспроизведения
  Stream<Duration> get positionStream;

  /// Stream длительности трека
  Stream<Duration?> get durationStream;

  /// Stream состояния плеера
  Stream<PlayerState> get stateStream;

  /// Играет ли плеер сейчас
  bool get isPlaying;

  /// Текущая позиция воспроизведения (может быть null если плеер не инициализирован)
  Duration? get position;

  /// Длительность трека (может быть null если не загружена)
  Duration? get duration;

  /// Играет ли плеер сейчас (альтернативное свойство)
  bool get playing;

  /// Текущее состояние плеера (для совместимости с just_audio)
  dynamic get playerState;

  /// Stream playing state (для совместимости с just_audio)
  Stream<bool> get playingStream;

  /// Stream состояния плеера (для совместимости с just_audio)
  Stream<dynamic> get playerStateStream;

  /// Stream событий воспроизведения (для совместимости с just_audio)
  Stream<dynamic> get playbackEventStream;

  /// Текущий источник аудио (для совместимости с just_audio)
  dynamic get audioSource;

  /// URI текущего воспроизводимого источника (универсальное свойство)
  String? get currentSourceUri;
}

/// Состояние аудио плеера
enum PlayerState {
  /// Плеер создан, но не инициализирован
  idle,

  /// Плеер загружает трек
  loading,

  /// Плеер готов к воспроизведению
  ready,

  /// Плеер воспроизводит трек
  playing,

  /// Плеер на паузе
  paused,

  /// Плеер остановлен
  stopped,

  /// Трек завершен
  completed,

  /// Плеер буферизует данные
  buffering,

  /// Ошибка воспроизведения
  error,
}
