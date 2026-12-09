import 'dart:async';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:just_audio/just_audio.dart' as ja;
import '../adapters/i_audio_player.dart';
import '../../../utils/serial_task_queue.dart';
import '../../../utils/windows_sleep.dart';

/// Контроллер воспроизведения на базе SoLoud с поддержкой истинного crossfade.
///
/// SoLoud — C++ аудио движок, который микширует все звуки в одном аудиопотоке.
/// Это гарантирует одновременное воспроизведение двух треков при crossfade,
/// в отличие от двух отдельных MediaPlayer (audioplayers), где Android
/// не может выводить звук от обоих одновременно.
///
/// Реализует IAudioPlayer для прозрачной замены в AudioPlayerService.
class SoLoudCrossfadeController implements IAudioPlayer {
  SoLoud get _soloud => SoLoud.instance;

  // Текущий трек
  AudioSource? _currentSource;
  SoundHandle? _currentHandle;
  String? _currentSourceUri;
  double? _lastLoggedVolume;

  // Следующий трек (для crossfade)
  AudioSource? _nextSource;
  SoundHandle? _nextHandle;
  String? _nextSourceUri;

  // Состояние
  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;
  bool _isCrossfading = false;
  bool _isPlaying = false;
  bool _isPaused = false;
  double _normalVolume = 1.0;
  double _volume = 1.0;
  Duration _cachedPosition = Duration.zero;
  Duration? _cachedDuration;
  PlayerState _cachedState = PlayerState.idle;
  ja.ProcessingState _currentProcessingState = ja.ProcessingState.idle;

  // Флаг для подавления ложных completion при смене source
  bool _isChangingSource = false;

  // true — SoLoud запущен с NULLDRIVER (нет реального устройства)
  // Polling timer следит за появлением устройства и переключает на MINIAUDIO
  bool _usingNullDriver = false;
  Timer? _deviceAppearTimer;

  // Polling timer для позиции
  Timer? _positionTimer;
  Duration? _lastPositionForStuckDetect;
  int _stuckTickCount = 0;
  static const int _stuckThresholdTicks = 15; // 15 × 200ms = 3 секунды
  bool _isRecovering = false;

  // Позиция и время старта NULLDRIVER — для точного seek при reconnect
  Duration? _nullDriverResumePosition;
  DateTime? _nullDriverStartTime;


  // Stream controllers
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationController =
      StreamController<Duration?>.broadcast();
  final StreamController<PlayerState> _stateController =
      StreamController<PlayerState>.broadcast();
  final StreamController<ja.PlayerState> _playerStateController =
      StreamController<ja.PlayerState>.broadcast();
  final StreamController<bool> _playingController =
      StreamController<bool>.broadcast();

  SoLoudCrossfadeController();

  /// setSource() и play() выполняются строго по одной.
  ///
  /// ВАЖНО: в _playInternal() между проверкой "_currentHandle ещё нет" и
  /// присвоением нового handle есть await (audio session, сам play). Два
  /// почти одновременных play() (автостарт очереди, автостарт после
  /// настройки, восстановление после сна…) оба проходили проверку и оба
  /// запускали ТОТ ЖЕ трек — первый handle перезаписывался и терялся, но
  /// продолжал звучать: "микс играет дважды, после Стоп в фоне играет ещё
  /// один" (1.4.32). На 20-минутных миксах окно — секунды (долгий
  /// loadFile), поэтому проявлялось именно на них.
  final SerialTaskQueue _voiceOps = SerialTaskQueue();

  /// Увеличивается в stop()/setSource(): play(), начатый до них, после
  /// своего await видит смену поколения и не оставляет за собой handle
  /// (иначе Стоп во время старта трека не останавливал бы его).
  int _voiceGeneration = 0;

  /// Сбросить флаг инициализации.
  /// Вызывается после пробуждения ПК из сна — SoLoud C++ движок
  /// уничтожается ОС, но Dart-объект остаётся с _isInitialized=true.
  /// После сброса следующий вызов _ensureInitialized() пересоздаст движок.
  /// Возвращает true если движок реально погиб и требуется восстановление.
  bool resetInitializationFlag() {
    if (_isInitialized && !_soloud.isInitialized) {
      debugPrint('[SoLoud] Engine gone after system sleep — resetting init flag');
      _isInitialized = false;
      return true;
    }
    return false;
  }

  /// Принудительный deinit + сброс всех хэндлов/состояния.
  /// Вызывается из recoverAfterSystemResume() перед reinit — гарантирует
  /// чистый старт даже если движок числится живым (mInited=true) после
  /// долгого сна/hibernate, когда MINIAUDIO бэкенд уже сломан.
  void forceReinit() {
    debugPrint('[SoLoud] forceReinit: clearing all state and deiniting engine');

    // Сбрасываем хэндлы ДО deinit — стейл-указатели вызывают шум
    _currentHandle = null;
    _nextHandle = null;
    _currentSource = null;
    _nextSource = null;
    _nextSourceUri = null;
    _isCrossfading = false;
    _isChangingSource = false;
    _isPlaying = false;
    _isPaused = false;
    _stuckTickCount = 0;
    _lastPositionForStuckDetect = null;
    _nullDriverResumePosition = null;
    _nullDriverStartTime = null;

    _deviceAppearTimer?.cancel();
    _deviceAppearTimer = null;
    _usingNullDriver = false;
    _stopPositionPolling();

    try {
      _soloud.deinit();
    } catch (_) {}
    _isInitialized = false;
  }

  /// Инициализировать SoLoud движок.
  /// Вызывается автоматически при первом использовании.
  /// C++ fallback: если нет аудиоустройства — движок стартует с NULLDRIVER
  /// (тихий режим) вместо краша. Dart-уровень блокировки не нужен.
  Future<void> _ensureInitialized() async {
    if (_isInitialized) return;

    try {
      if (!_soloud.isInitialized) {
        // Проверяем устройства ДО init() — listPlaybackDevices() работает без SoLoud.
        // Это позволяет нам знать режим сразу, без лишнего deinit/reinit.
        List<PlaybackDevice> devices = [];
        try { devices = _soloud.listPlaybackDevices(); } catch (_) {}

        // Вызываем init() без device — miniaudio сам следит за дефолтным
        // устройством Windows и переключается автоматически (наушники ↔ колонки).
        // C++ форк: если MINIAUDIO упал (нет устройства) → fallback на NULLDRIVER.
        await _soloud.init();
        _isInitialized = true;

        _usingNullDriver = devices.isEmpty;
        if (_usingNullDriver) {
          debugPrint('[SoLoud] Engine initialized in NULLDRIVER (silent) mode — no audio device');
          _startDeviceAppearTimer();
        } else {
          debugPrint('[SoLoud] Engine initialized with device: ${devices.firstOrNull?.name}');
        }
      } else {
        _isInitialized = true;
      }

      // Настраиваем audio session для получения audio focus
      // (останавливает другие плееры при воспроизведении)
      try {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playback,
          avAudioSessionMode: AVAudioSessionMode.defaultMode,
          androidAudioAttributes: AndroidAudioAttributes(
            contentType: AndroidAudioContentType.music,
            usage: AndroidAudioUsage.media,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
        ));
        debugPrint('[SoLoud] Audio session configured');
      } catch (e) {
        debugPrint('[SoLoud] Error configuring audio session: $e');
      }
    } catch (e) {
      debugPrint('[SoLoud] Error initializing engine: $e');
      rethrow;
    }
  }


  /// Проверяет каждые 3 секунды появилось ли реальное аудиоустройство.
  /// Когда появляется — пересоздаёт SoLoud с MINIAUDIO и возобновляет трек.
  void _startDeviceAppearTimer() {
    _deviceAppearTimer?.cancel();
    _deviceAppearTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (!_usingNullDriver) {
        _deviceAppearTimer?.cancel();
        return;
      }
      // Проверяем через listPlaybackDevices — надёжнее waveOutGetNumDevs
      List<PlaybackDevice> devices = [];
      try { devices = _soloud.listPlaybackDevices(); } catch (_) { return; }
      if (devices.isEmpty) return; // устройств всё ещё нет

      debugPrint('[SoLoud] Real audio device appeared — switching from NULLDRIVER to MINIAUDIO');
      _deviceAppearTimer?.cancel();
      _deviceAppearTimer = null;
      _usingNullDriver = false;

      // Сохраняем URI текущего трека
      final uri = _currentSourceUri;

      // Пересоздаём движок с реальным устройством
      try {
        _soloud.deinit();
      } catch (_) {}
      _isInitialized = false;

      try {
        await _soloud.init();
        _isInitialized = true;
        debugPrint('[SoLoud] Switched to real audio device');

        // Вычисляем реальную позицию: startPos + время в NULLDRIVER.
        // NULLDRIVER не двигает getPosition() надёжно, поэтому используем часы.
        Duration resumePos = _cachedPosition;
        if (_nullDriverResumePosition != null && _nullDriverStartTime != null) {
          final elapsed = DateTime.now().difference(_nullDriverStartTime!);
          resumePos = _nullDriverResumePosition! + elapsed;
          _nullDriverResumePosition = null;
          _nullDriverStartTime = null;
        }

        // Возобновляем воспроизведение если был трек.
        // ВАЖНО: seek() требует активный handle — вызываем ПОСЛЕ play().
        if (uri != null) {
          await setSource(uri);
          await play();
          if (resumePos > Duration.zero) {
            await seek(resumePos);
          }
          debugPrint('[SoLoud] Resumed from ${resumePos.inSeconds}s');
        }
      } catch (e) {
        debugPrint('[SoLoud] Failed to switch to real device: $e');
        _usingNullDriver = true;
        _startDeviceAppearTimer();
      }
    });
  }


  /// Запустить опрос позиции (каждые 200мс).
  void _startPositionPolling() {
    _positionTimer?.cancel();
    _positionTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (_currentHandle == null) return;

      try {
        // Проверяем валидность handle (трек ещё играет?)
        final isValid = _soloud.getIsValidVoiceHandle(_currentHandle!);
        if (!isValid) {
          // Трек завершился
          if (!_isChangingSource && !_isCrossfading) {
            _handleTrackCompletion();
          }
          return;
        }

        final pos = _soloud.getPosition(_currentHandle!);
        _cachedPosition = pos;
        if (!_positionController.isClosed) {
          _positionController.add(pos);
        }

        // Детектор заморозки: если позиция не меняется 3 сек пока играем —
        // аудиоустройство было отключено, miniaudio завис. Перезапускаем движок.
        if (_isPlaying && !_isCrossfading && !_isChangingSource && !_isRecovering && !_usingNullDriver) {
          if (pos == _lastPositionForStuckDetect) {
            _stuckTickCount++;
            if (_stuckTickCount >= _stuckThresholdTicks) {
              _stuckTickCount = 0;
              _lastPositionForStuckDetect = null;
              debugPrint('[SoLoud] Playback stuck detected — audio device likely disconnected, recovering');
              _recoverAfterDeviceLost();
            }
          } else {
            _stuckTickCount = 0;
            _lastPositionForStuckDetect = pos;
          }
        } else {
          _stuckTickCount = 0;
          _lastPositionForStuckDetect = pos;
        }

        // Перепроверяем duration если ещё не получена
        // (SoLoud может не знать длительность сразу при загрузке по сети)
        if ((_cachedDuration == null || _cachedDuration == Duration.zero) &&
            _currentSource != null) {
          final dur = _soloud.getLength(_currentSource!);
          if (dur > Duration.zero) {
            _cachedDuration = dur;
            debugPrint('[SoLoud] Duration resolved during polling: $_cachedDuration');
          } else if (_fallbackDuration != null && _fallbackDuration! > Duration.zero) {
            // Если SoLoud всё ещё не знает — используем fallback
            _cachedDuration = _fallbackDuration;
            debugPrint('[SoLoud] Using fallback duration during polling: $_cachedDuration');
          }
        }

        // ВАЖНО: Всегда переотправляем duration в stream,
        // чтобы поздние подписчики (StreamBuilder после смены экрана) получили значение
        if (_cachedDuration != null && _cachedDuration! > Duration.zero) {
          if (!_durationController.isClosed) {
            _durationController.add(_cachedDuration);
          }
        }
      } catch (e) {
        // Handle может стать невалидным между проверками
      }
    });
  }

  /// Вызывается когда обнаружена заморозка воспроизведения (устройство отключено).
  /// Ждёт пока Windows переключится на следующее устройство (до ~4 секунд),
  /// затем пересоздаёт движок и возобновляет воспроизведение.
  Future<void> _recoverAfterDeviceLost() async {
    if (_isRecovering) return;
    _isRecovering = true;
    final uri = _currentSourceUri;
    final resumePosition = _cachedPosition;
    if (uri == null) { _isRecovering = false; return; }

    // Сбрасываем все хэндлы ДО deinit — после deinit они становятся
    // невалидными указателями и вызывают шум/краш при использовании
    _currentHandle = null;
    _currentSource = null;
    _nextHandle = null;
    _nextSource = null;
    _nextSourceUri = null;
    _isCrossfading = false;
    _isChangingSource = false;
    _isPlaying = false;

    try {
      _soloud.deinit();
    } catch (_) {}
    _isInitialized = false;

    // Даём Windows 600мс переключить дефолтное устройство.
    // При отключении наушников ОС убирает все устройства на ~300-500мс
    // перед тем как переключиться на встроенные колонки.
    // listPlaybackDevices() работает без SoLoud — можно вызвать до init().
    await Future.delayed(const Duration(milliseconds: 600));
    List<PlaybackDevice> devices = [];
    try { devices = _soloud.listPlaybackDevices(); } catch (_) {}

    try {
      // init() — C++ выберет MINIAUDIO если есть устройство, иначе NULLDRIVER.
      await _soloud.init();
      _isInitialized = true;
      _usingNullDriver = devices.isEmpty;

      if (_usingNullDriver) {
        // Нет реального устройства — играем тихо в NULLDRIVER.
        // NULLDRIVER не продвигает getPosition() надёжно, поэтому
        // сохраняем позицию + время старта. При reconnect вычислим:
        // actualPos = _nullDriverResumePosition + elapsed.
        _nullDriverResumePosition = resumePosition;
        _nullDriverStartTime = DateTime.now();
        debugPrint('[SoLoud] Recovery: no device — playing silently in NULLDRIVER from ${resumePosition.inSeconds}s');
        _startDeviceAppearTimer();
        // ВАЖНО: seek() требует активный handle — вызываем ПОСЛЕ play().
        await setSource(uri);
        await play();
        if (resumePosition > Duration.zero) await seek(resumePosition);
        _isRecovering = false;
        return;
      }

      debugPrint('[SoLoud] Recovery: device found (${devices.firstOrNull?.name}) — resuming from ${resumePosition.inSeconds}s');
      // ВАЖНО: seek() требует активный handle — вызываем ПОСЛЕ play().
      await setSource(uri);
      await play();
      if (resumePosition > Duration.zero) await seek(resumePosition);
    } catch (e) {
      debugPrint('[SoLoud] Recovery failed: $e');
    }
    _isRecovering = false;
  }

  /// Остановить опрос позиции.
  void _stopPositionPolling() {
    _positionTimer?.cancel();
    _positionTimer = null;
  }

  /// Обработка завершения трека.
  void _handleTrackCompletion() {
    debugPrint('[SoLoud] Track completed');
    _isPlaying = false;
    _isPaused = false;
    _cachedState = PlayerState.completed;
    _currentProcessingState = ja.ProcessingState.completed;
    _stopPositionPolling();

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
  }

  /// Обновить состояние и уведомить слушателей.
  void _updateState(PlayerState state, bool playing) {
    _cachedState = state;
    _isPlaying = playing;
    _currentProcessingState = _mapToProcessingState(state);

    if (!_stateController.isClosed) {
      _stateController.add(state);
    }
    if (!_playerStateController.isClosed) {
      _playerStateController.add(
        ja.PlayerState(playing, _currentProcessingState),
      );
    }
    if (!_playingController.isClosed) {
      _playingController.add(playing);
    }
  }

  ja.ProcessingState _mapToProcessingState(PlayerState state) {
    switch (state) {
      case PlayerState.idle:
      case PlayerState.stopped:
        return ja.ProcessingState.idle;
      case PlayerState.loading:
      case PlayerState.buffering:
        return ja.ProcessingState.loading;
      case PlayerState.ready:
      case PlayerState.playing:
      case PlayerState.paused:
        return ja.ProcessingState.ready;
      case PlayerState.completed:
        return ja.ProcessingState.completed;
      case PlayerState.error:
        return ja.ProcessingState.idle;
    }
  }

  // ===== IAudioPlayer implementation =====

  /// Fallback duration из метаданных трека (используется если SoLoud не может определить длительность)
  Duration? _fallbackDuration;

  /// Установить fallback duration из метаданных трека
  void setFallbackDuration(Duration? duration) {
    _fallbackDuration = duration;
  }

  @override
  Future<void> setSource(String url) =>
      _voiceOps.run(() => _setSourceInternal(url));

  Future<void> _setSourceInternal(String url) async {
    try {
      await _ensureInitialized();
      _voiceGeneration++;
      _isChangingSource = true;
      _currentSourceUri = url;

      // Сбрасываем кеш
      _cachedPosition = Duration.zero;
      _cachedDuration = null;
      if (!_positionController.isClosed) {
        _positionController.add(Duration.zero);
      }
      if (!_durationController.isClosed) {
        _durationController.add(null);
      }

      // Останавливаем текущий handle
      if (_currentHandle != null) {
        try {
          await _soloud.stop(_currentHandle!);
        } catch (_) {}
        _currentHandle = null;
      }

      // Освобождаем старый source
      if (_currentSource != null) {
        try {
          await _soloud.disposeSource(_currentSource!);
        } catch (_) {}
        _currentSource = null;
      }

      _updateState(PlayerState.loading, false);

      // Загружаем новый source
      if (url.startsWith('http') || url.startsWith('https')) {
        _currentSource = await _soloud.loadUrl(url);
      } else if (url.startsWith('file://')) {
        final filePath = Uri.parse(url).toFilePath();
        _currentSource = await _soloud.loadFile(filePath);
      } else {
        _currentSource = await _soloud.loadFile(url);
      }

      // Получаем длительность
      _cachedDuration = _soloud.getLength(_currentSource!);
      // Если SoLoud не смог определить длительность — используем fallback из метаданных трека
      if ((_cachedDuration == null || _cachedDuration == Duration.zero) &&
          _fallbackDuration != null &&
          _fallbackDuration! > Duration.zero) {
        _cachedDuration = _fallbackDuration;
        debugPrint('[SoLoud] Using fallback duration: $_cachedDuration');
      }
      if (!_durationController.isClosed) {
        _durationController.add(_cachedDuration);
      }

      _isChangingSource = false;
      _updateState(PlayerState.ready, false);

      debugPrint(
        '[SoLoud] Source set: $url (duration: $_cachedDuration)',
      );
    } catch (e) {
      _isChangingSource = false;
      debugPrint('[SoLoud] Error setting source: $e');
      rethrow;
    }
  }

  @override
  Future<void> play() => _voiceOps.run(_playSerialized);

  Future<void> _playSerialized() async {
    if (_currentSource == null && _currentSourceUri == null) return;
    await _ensureInitialized();

    try {
      await _playInternal();
    } on SoLoudSoundHashNotFoundCppException {
      // Source стал невалидным в C++ движке — перезагружаем.
      // Внутренние версии: мы уже внутри _voiceOps, публичный setSource()
      // встал бы в очередь за самим собой (deadlock).
      debugPrint('[SoLoud] Source hash invalid, reloading: $_currentSourceUri');
      if (_currentSourceUri != null) {
        await _setSourceInternal(_currentSourceUri!);
        await _playInternal();
      } else {
        debugPrint('[SoLoud] Cannot reload — no source URI saved');
      }
    } catch (e) {
      debugPrint('[SoLoud] Error playing: $e');
      rethrow;
    }
  }

  /// Внутренняя логика воспроизведения (без retry).
  Future<void> _playInternal() async {
    if (_currentSource == null) return;
    final generation = _voiceGeneration;

    // Запрашиваем audio focus (останавливает другие плееры)
    try {
      final session = await AudioSession.instance;
      await session.setActive(true);
    } catch (e) {
      debugPrint('[SoLoud] Error setting audio session active: $e');
    }

    // Пока ждали audio session, нажали Стоп (или сменили источник) — не
    // запускаем звук, который уже никто не ждёт.
    if (generation != _voiceGeneration || _currentSource == null) {
      debugPrint('[SoLoud] play() superseded by stop/setSource — not starting');
      return;
    }

    // Запрещаем Windows засыпать пока играет музыка
    preventWindowsSleep();

    if (_isPaused && _currentHandle != null) {
      // Снимаем с паузы
      _soloud.setPause(_currentHandle!, false);
    } else if (_currentHandle != null &&
        _soloud.getIsValidVoiceHandle(_currentHandle!)) {
      // Handle уже существует и валиден — просто снимаем паузу
      _soloud.setPause(_currentHandle!, false);
      debugPrint('[SoLoud] Resumed existing handle');
    } else {
      // Останавливаем старый handle если существует (защита от утечек)
      if (_currentHandle != null) {
        try {
          await _soloud.stop(_currentHandle!);
        } catch (_) {}
      }
      // Запускаем новое воспроизведение
      final handle = await _soloud.play(
        _currentSource!,
        volume: _volume,
      );
      if (generation != _voiceGeneration) {
        // Стоп пришёл во время самого play — этот handle никому не нужен.
        try {
          await _soloud.stop(handle);
        } catch (_) {}
        debugPrint('[SoLoud] play() superseded during start — stopped new handle');
        return;
      }
      _currentHandle = handle;
    }

    _isPlaying = true;
    _isPaused = false;
    _startPositionPolling();
    _updateState(PlayerState.playing, true);

    // Перепроверяем duration при старте воспроизведения
    if ((_cachedDuration == null || _cachedDuration == Duration.zero) &&
        _currentSource != null) {
      final dur = _soloud.getLength(_currentSource!);
      if (dur > Duration.zero) {
        _cachedDuration = dur;
        debugPrint('[SoLoud] Duration resolved at play(): $_cachedDuration');
      } else if (_fallbackDuration != null && _fallbackDuration! > Duration.zero) {
        _cachedDuration = _fallbackDuration;
        debugPrint('[SoLoud] Using fallback duration at play(): $_cachedDuration');
      }
    }
    // Всегда отправляем текущую duration в stream при play()
    if (!_durationController.isClosed) {
      _durationController.add(_cachedDuration);
    }

    debugPrint(
        '[SoLoud] Playing at volume $_volume, duration: $_cachedDuration');
  }

  @override
  Future<void> pause() async {
    if (_currentHandle == null) return;
    try {
      _soloud.setPause(_currentHandle!, true);
    } catch (e) {
      debugPrint('[SoLoud] Error pausing: $e');
    } finally {
      // ВАЖНО: обновляем состояние даже если нативный setPause() кинул
      // исключение. Раньше _isPlaying/_isPaused выставлялись ПОСЛЕ вызова
      // и внутри общего try — при исключении они не трогались и _isPlaying
      // оставался true навсегда (rethrow не восстанавливает состояние, а
      // единственные места сброса — успешные pause()/stop()). Дальше
      // AudioPlayerService.play() имеет ранний выход "if (_audioPlayer.playing)
      // return" — с залипшим true ЛЮБОЙ будущий play() (хоть кнопка, хоть
      // автостарт после расписания) молча ничего не делает навсегда —
      // баг "Play не отвечает, плеер завис".
      _isPlaying = false;
      _isPaused = true;
      _updateState(PlayerState.paused, false);
    }

    // Освобождаем audio focus и разрешаем Windows засыпать
    try {
      final session = await AudioSession.instance;
      await session.setActive(false);
    } catch (e) {
      debugPrint('[SoLoud] Error deactivating audio session: $e');
    }
    allowWindowsSleep();

    debugPrint('[SoLoud] Paused');
  }

  @override
  Future<void> stop() async {
    // Не через _voiceOps: Стоп должен срабатывать сразу, а не ждать
    // загрузки 20-минутного файла. Уже начатый play() увидит новое
    // поколение и не оставит handle.
    _voiceGeneration++;
    _stopPositionPolling();
    if (_currentHandle != null) {
      try {
        await _soloud.stop(_currentHandle!);
      } catch (_) {}
      _currentHandle = null;
    }
    _isPlaying = false;
    _isPaused = false;
    _updateState(PlayerState.stopped, false);

    // Также останавливаем crossfade если идёт
    if (_isCrossfading) {
      cancelCrossfade();
      if (_nextHandle != null) {
        try {
          await _soloud.stop(_nextHandle!);
        } catch (_) {}
        _nextHandle = null;
      }
    }

    // Освобождаем audio focus и разрешаем Windows засыпать
    try {
      final session = await AudioSession.instance;
      await session.setActive(false);
    } catch (e) {
      debugPrint('[SoLoud] Error deactivating audio session: $e');
    }
    allowWindowsSleep();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_currentHandle == null) return;
    try {
      _soloud.seek(_currentHandle!, position);
      _cachedPosition = position;
      if (!_positionController.isClosed) {
        _positionController.add(position);
      }
    } catch (e) {
      debugPrint('[SoLoud] Error seeking: $e');
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    _normalVolume = volume; // всегда обновляем — иначе кроссфейд восстанавливает старую громкость
    // Fade — это 60 вызовов setVolume за пару секунд; раньше каждый шаг
    // давал 2 строки лога (~120 строк на один fade). Логируем только
    // крайние точки и заметные скачки, промежуточные шаги fade не несут
    // диагностики.
    final last = _lastLoggedVolume;
    final logThis = last == null ||
        volume == 0.0 ||
        (volume - last).abs() >= 0.25 ||
        (last == 0.0 && volume > 0.0);
    if (logThis) {
      _lastLoggedVolume = volume;
      debugPrint(
        '[SoLoud] setVolume($volume) crossfading=$_isCrossfading currentHandle=$_currentHandle nextHandle=$_nextHandle',
      );
    }
    if (_isCrossfading) {
      // Кроссфейд уже запустил fadeVolume на оба хэндла.
      // Переопределяем фейд нового трека с Duration.zero — мгновенно выставляет громкость.
      if (_nextHandle != null) {
        try {
          _soloud.fadeVolume(_nextHandle!, volume, Duration.zero);
        } catch (_) {}
      }
      // Текущий трек фейдится к 0 — не мешаем, иначе прервём кроссфейд.
    } else {
      if (_currentHandle != null) {
        try {
          _soloud.setVolume(_currentHandle!, volume);
          // Читаем громкость обратно из движка — проверяем, что SoLoud
          // реально принял и сохранил значение, а не отбросил вызов молча
          // (Dart-обёртка setVolume ничего не возвращает и не бросает при
          // ошибке FFI, поэтому единственный способ проверить — перечитать).
          final readBack = _soloud.getVolume(_currentHandle!);
          // Считаем активные голоса — если их больше одного, значит где-то
          // завис второй (не остановленный) хэндл, который продолжает
          // звучать своей громкостью и маскирует буст текущего.
          final activeVoices = _soloud.getActiveVoiceCount();
          // Пишем только аномалию — движок не принял громкость или
          // звучит лишний голос. Норма (совпало, 1 голос) — это шум.
          if ((readBack - volume).abs() > 0.02 || activeVoices > 1) {
            debugPrint(
              '[SoLoud] setVolume readback MISMATCH: requested=$volume actual=$readBack '
              'activeVoices=$activeVoices',
            );
          }
        } catch (e) {
          debugPrint('[SoLoud] setVolume failed: $e');
        }
      }
    }
  }

  @override
  double get volume => _volume;

  @override
  Future<void> dispose() async {
    cancelCrossfade();
    _stopPositionPolling();
    _deviceAppearTimer?.cancel();

    if (_currentHandle != null) {
      try {
        await _soloud.stop(_currentHandle!);
      } catch (_) {}
    }
    if (_nextHandle != null) {
      try {
        await _soloud.stop(_nextHandle!);
      } catch (_) {}
    }
    if (_currentSource != null) {
      try {
        await _soloud.disposeSource(_currentSource!);
      } catch (_) {}
    }
    if (_nextSource != null) {
      try {
        await _soloud.disposeSource(_nextSource!);
      } catch (_) {}
    }

    await _positionController.close();
    await _durationController.close();
    await _stateController.close();
    await _playerStateController.close();
    await _playingController.close();

    // Не вызываем soloud.deinit() — движок глобальный, может быть нужен
  }

  // ===== Stream Properties =====

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration?> get durationStream => _durationController.stream;

  @override
  Stream<PlayerState> get stateStream => _stateController.stream;

  // ===== Sync Properties =====

  @override
  bool get isPlaying => _isPlaying;

  @override
  Duration? get position => _cachedPosition;

  @override
  Duration? get duration => _cachedDuration;

  @override
  bool get playing => _isPlaying;

  @override
  dynamic get playerState =>
      ja.PlayerState(_isPlaying, _currentProcessingState);

  @override
  Stream<bool> get playingStream => _playingController.stream;

  @override
  Stream<dynamic> get playerStateStream => _playerStateController.stream;

  @override
  Stream<dynamic> get playbackEventStream => _playerStateController.stream;

  @override
  dynamic get audioSource => null;

  @override
  String? get currentSourceUri => _currentSourceUri;

  @override
  Future<Duration?> setAudioSource(dynamic source) async {
    if (source is ja.UriAudioSource) {
      final uri = source.uri.toString();
      await setSource(uri);
      return _cachedDuration;
    } else if (source is ja.ProgressiveAudioSource) {
      final uri = source.uri.toString();
      await setSource(uri);
      return _cachedDuration;
    }
    debugPrint('[SoLoud] Unknown audio source type: ${source.runtimeType}');
    return null;
  }

  // ===== CROSSFADE =====

  /// Идет ли сейчас crossfade
  bool get isCrossfading => _isCrossfading;

  /// Нормальная громкость (для расчетов fade)
  double get normalVolume => _normalVolume;
  set normalVolume(double value) => _normalVolume = value;

  /// Подготовить следующий трек (загрузить без воспроизведения).
  Future<void> prepareNextTrack(String url) async {
    await _ensureInitialized();
    debugPrint('[SoLoud] Preparing next track: $url');

    // Освобождаем предыдущий подготовленный source
    if (_nextSource != null) {
      try {
        await _soloud.disposeSource(_nextSource!);
      } catch (_) {}
      _nextSource = null;
    }
    _nextSourceUri = url;

    try {
      if (url.startsWith('http') || url.startsWith('https')) {
        _nextSource = await _soloud.loadUrl(url);
      } else if (url.startsWith('file://')) {
        _nextSource = await _soloud.loadFile(Uri.parse(url).toFilePath());
      } else {
        _nextSource = await _soloud.loadFile(url);
      }

      final nextDuration = _soloud.getLength(_nextSource!);
      debugPrint(
        '[SoLoud] Next track prepared (duration: $nextDuration)',
      );
    } catch (e) {
      debugPrint('[SoLoud] Error preparing next track: $e');
      _nextSource = null;
      rethrow;
    }
  }

  /// Выполнить истинный crossfade с нативным микшированием.
  ///
  /// SoLoud микширует оба трека в одном C++ аудиопотоке.
  /// fadeVolume выполняется нативно — точно и плавно.
  Future<void> executeCrossfade({
    Duration duration = const Duration(seconds: 6),
    double? normalVolume,
    Duration? startPosition,
  }) async {
    if (_isCrossfading) {
      debugPrint('[SoLoud] Already crossfading, ignoring');
      return;
    }
    if (_nextSource == null) {
      debugPrint('[SoLoud] No next source prepared, cannot crossfade');
      return;
    }
    if (_currentHandle == null) {
      debugPrint('[SoLoud] No current handle, cannot crossfade');
      return;
    }

    final targetVolume = normalVolume ?? _normalVolume;
    _isCrossfading = true;

    debugPrint(
      '[SoLoud] ===== STARTING ${duration.inSeconds}s CROSSFADE =====',
    );
    debugPrint(
      '[SoLoud] Current: playing=$_isPlaying, vol=$_volume, pos=$_cachedPosition',
    );
    debugPrint('[SoLoud] Target volume: $targetVolume');

    try {
      // Запускаем следующий трек на volume=0
      _nextHandle = await _soloud.play(_nextSource!, volume: 0.0);

      // Если указана стартовая позиция (например, для возврата из рекламы)
      if (startPosition != null) {
        // Клампим позицию к длительности трека (минус 1 сек запаса)
        final nextDuration = _soloud.getLength(_nextSource!);
        final maxPosition = nextDuration - const Duration(seconds: 1);
        final clampedPosition = startPosition > maxPosition && maxPosition > Duration.zero
            ? maxPosition
            : startPosition;

        if (clampedPosition != startPosition) {
          debugPrint(
            '[SoLoud] startPosition $startPosition exceeds track duration $nextDuration, clamped to $clampedPosition',
          );
        }

        _soloud.seek(_nextHandle!, clampedPosition);
        debugPrint(
          '[SoLoud] Next track seeked to $clampedPosition',
        );
      }

      debugPrint(
        '[SoLoud] Next track started at volume 0.0, handle=$_nextHandle',
      );

      // НАТИВНЫЙ CROSSFADE: SoLoud делает fade в C++ движке
      // Оба трека микшируются в одном аудиопотоке — гарантированное наложение
      _soloud.fadeVolume(_currentHandle!, 0.0, duration);
      _soloud.fadeVolume(_nextHandle!, targetVolume, duration);

      // Планируем остановку старого трека после fade
      _soloud.scheduleStop(_currentHandle!, duration);

      debugPrint('[SoLoud] Native crossfade started (both tracks mixing)');

      // Ждём завершения crossfade
      await Future.delayed(duration + const Duration(milliseconds: 200));

      // Освобождаем старый source
      final oldSource = _currentSource;
      final oldHandle = _currentHandle;

      // Swap: следующий становится текущим
      _currentSource = _nextSource;
      _currentHandle = _nextHandle;
      _currentSourceUri = _nextSourceUri;
      _nextSource = null;
      _nextHandle = null;
      _nextSourceUri = null;
      // ВАЖНО: раньше здесь стояло _normalVolume — поле, которое setVolume()
      // выставляет только на «обычной» (не рекламной) громкости. Для
      // рекламного кроссфейда targetVolume (буст) отличается от
      // _normalVolume, и эта строка тут же перезаписывала buст обратно на
      // громкость музыки через ~2.2с (сразу после swap) — реклама играла
      // громче только во время самого фейда, а дальше тихо скатывалась к
      // обычной громкости. Используем targetVolume — реальную цель именно
      // ЭТОГО кроссфейда.
      _volume = targetVolume;
      _normalVolume = targetVolume;
      // Применяем актуальную громкость к новому треку (перебивает фейд SoLoud)
      if (_currentHandle != null) {
        try {
          _soloud.setVolume(_currentHandle!, targetVolume);
        } catch (_) {}
      }

      // Останавливаем и освобождаем старое
      if (oldHandle != null) {
        try {
          if (_soloud.getIsValidVoiceHandle(oldHandle)) {
            await _soloud.stop(oldHandle);
          }
        } catch (_) {}
      }
      if (oldSource != null) {
        try {
          await _soloud.disposeSource(oldSource);
        } catch (_) {}
      }

      // Обновляем длительность для нового трека
      if (_currentSource != null) {
        _cachedDuration = _soloud.getLength(_currentSource!);
        if (!_durationController.isClosed) {
          _durationController.add(_cachedDuration);
        }
      }

      // ВАЖНО: Обновляем состояние после swap
      _isPlaying = true;
      _isPaused = false;
      _updateState(PlayerState.playing, true);
      _startPositionPolling();

      debugPrint('[SoLoud] ===== CROSSFADE COMPLETED =====');
      debugPrint(
        '[SoLoud] New active: playing=${_soloud.getIsValidVoiceHandle(_currentHandle!)}, '
        'vol=${_soloud.getVolume(_currentHandle!)}, '
        'pos=${_soloud.getPosition(_currentHandle!)}',
      );
    } catch (e) {
      debugPrint('[SoLoud] Error during crossfade: $e');
      // Восстанавливаем громкость текущего (_normalVolume — актуальное значение)
      if (_currentHandle != null) {
        try {
          _soloud.setVolume(_currentHandle!, _normalVolume);
        } catch (_) {}
      }
      // Останавливаем следующий
      if (_nextHandle != null) {
        try {
          await _soloud.stop(_nextHandle!);
        } catch (_) {}
        _nextHandle = null;
      }
    } finally {
      _isCrossfading = false;
    }
  }

  /// Отменить активный crossfade.
  void cancelCrossfade() {
    if (_isCrossfading) {
      debugPrint('[SoLoud] Cancelling crossfade');
      _isCrossfading = false;

      // Восстанавливаем громкость текущего трека
      if (_currentHandle != null) {
        try {
          _soloud.setVolume(_currentHandle!, _normalVolume);
        } catch (_) {}
      }
      // Останавливаем следующий трек
      if (_nextHandle != null) {
        try {
          _soloud.stop(_nextHandle!);
        } catch (_) {}
        _nextHandle = null;
      }
      _nextSourceUri = null;
    }
  }
}
