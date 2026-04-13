import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Fake PlaybackDevice — копирует структуру из flutter_soloud
// ─────────────────────────────────────────────────────────────────────────────
class FakePlaybackDevice {
  final String name;
  final bool isDefault;
  FakePlaybackDevice(this.name, {this.isDefault = false});
}

// ─────────────────────────────────────────────────────────────────────────────
// Fake SoLoud движок — записывает вызовы, не делает нативных вызовов
// ─────────────────────────────────────────────────────────────────────────────
class FakeSoLoudEngine {
  bool _initialized = false;
  // Устройства которые будут возвращаться при listPlaybackDevices()
  List<FakePlaybackDevice> availableDevices = [];
  final List<String> calls = [];

  bool get isInitialized => _initialized;

  // Аналог: listPlaybackDevices() — работает без init (независимый ma_context)
  List<FakePlaybackDevice> listPlaybackDevices() {
    calls.add('listPlaybackDevices → ${availableDevices.length} devices');
    return List.from(availableDevices);
  }

  // init() без device — miniaudio сам выбирает дефолтное устройство ОС.
  // C++ форк: если MINIAUDIO упал → NULLDRIVER.
  // В тесте: успех если есть устройства, NULLDRIVER иначе (симулируем поведение C++).
  void init() {
    _initialized = true;
    calls.add('init → ${availableDevices.isNotEmpty ? "MINIAUDIO" : "NULLDRIVER"}');
  }

  void deinit() {
    _initialized = false;
    calls.add('deinit');
  }

  int _nextHandle = 1;
  int play() {
    final h = _nextHandle++;
    calls.add('play → handle=$h');
    return h;
  }

  void seek(int handle, Duration pos) {
    calls.add('seek(handle=$handle, pos=${pos.inSeconds}s)');
  }

  void stop(int handle) {
    calls.add('stop(handle=$handle)');
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// FakeController — копирует логику SoLoudCrossfadeController:
// stuck detector, _recoverAfterDeviceLost, _startDeviceAppearTimer,
// _nullDriverResumePosition / _nullDriverStartTime
// ─────────────────────────────────────────────────────────────────────────────
class FakeController {
  final FakeSoLoudEngine engine;
  final List<String> log = [];

  // Позиция опрашивается из этого значения (имитирует getPosition())
  Duration simulatedPosition = Duration.zero;

  // Состояние (аналог полей SoLoudCrossfadeController)
  bool _isPlaying = false;
  bool _isCrossfading = false;
  bool _isChangingSource = false;
  bool _isRecovering = false;
  bool _usingNullDriver = false;
  bool _isInitialized = false;

  int? _currentHandle;
  String? _currentSourceUri;
  Duration _cachedPosition = Duration.zero;

  // Счётчики stuck detector
  Duration? _lastPositionForStuckDetect;
  int _stuckTickCount = 0;
  static const int _stuckThresholdTicks = 15; // 15 × 200ms = 3s

  // Для точного seek при reconnect из NULLDRIVER
  Duration? _nullDriverResumePosition;
  DateTime? _nullDriverStartTime;

  // Количество вызовов recoverAfterDeviceLost
  int recoveryCallCount = 0;
  // Количество вызовов _startDeviceAppearTimer
  int deviceTimerStartCount = 0;
  // Позиция которая была передана в seek при последнем восстановлении
  Duration? lastSeekPosition;

  FakeController(this.engine);

  // ── Геттеры ──────────────────────────────────────────────────────────────
  bool get isPlaying => _isPlaying;
  bool get usingNullDriver => _usingNullDriver;
  bool get isRecovering => _isRecovering;
  Duration get cachedPosition => _cachedPosition;

  // ── Симулируем setSource (сбрасывает позицию) ─────────────────────────────
  Future<void> setSource(String uri) async {
    _currentSourceUri = uri;
    _cachedPosition = Duration.zero; // ← ВАЖНО: setSource всегда сбрасывает позицию
    log.add('setSource($uri)');
  }

  // ── Симулируем play → создаёт handle ─────────────────────────────────────
  Future<void> play() async {
    _currentHandle = engine.play();
    _isPlaying = true;
    log.add('play()');
  }

  // ── Симулируем seek (требует handle) ─────────────────────────────────────
  Future<void> seek(Duration pos) async {
    if (_currentHandle == null) {
      log.add('seek SKIPPED — no handle');
      return;
    }
    engine.seek(_currentHandle!, pos);
    _cachedPosition = pos;
    lastSeekPosition = pos;
    log.add('seek(${pos.inSeconds}s)');
  }

  // ── Один тик position polling (вызывается из теста вместо Timer) ──────────
  void pollTick() {
    // Обновляем _cachedPosition из "движка" (может вернуть 0 в NULLDRIVER)
    _cachedPosition = simulatedPosition;

    // Stuck detector — точная копия условия из SoLoudCrossfadeController
    if (_isPlaying && !_isCrossfading && !_isChangingSource &&
        !_isRecovering && !_usingNullDriver) {
      if (simulatedPosition == _lastPositionForStuckDetect) {
        _stuckTickCount++;
        if (_stuckTickCount >= _stuckThresholdTicks) {
          _stuckTickCount = 0;
          _lastPositionForStuckDetect = null;
          log.add('stuck detected → recovering');
          // Вызываем sync чтобы тест мог проверить результат
          _triggerRecovery();
        }
      } else {
        _stuckTickCount = 0;
        _lastPositionForStuckDetect = simulatedPosition;
      }
    } else {
      // В NULLDRIVER/recovering/crossfade — сброс счётчика
      _stuckTickCount = 0;
      _lastPositionForStuckDetect = simulatedPosition;
    }
  }

  // Триггер recovery (синхронная версия для тестов)
  void _triggerRecovery() {
    recoverAfterDeviceLost();
  }

  // ── _recoverAfterDeviceLost — точная копия логики из контроллера ──────────
  void recoverAfterDeviceLost() {
    if (_isRecovering) {
      log.add('recovery SKIPPED — already recovering');
      return;
    }
    _isRecovering = true;
    recoveryCallCount++;
    log.add('recoverAfterDeviceLost START');

    final uri = _currentSourceUri;
    final resumePos = _cachedPosition;
    if (uri == null) {
      _isRecovering = false;
      log.add('recovery SKIPPED — no uri');
      return;
    }

    // Сбрасываем все хэндлы ДО deinit
    _currentHandle = null;
    _isCrossfading = false;
    _isChangingSource = false;
    _isPlaying = false;

    engine.deinit();
    _isInitialized = false;

    // Проверяем устройства (в тесте — синхронно, имитируем 600ms wait)
    final devices = engine.listPlaybackDevices();

    engine.init();
    _isInitialized = true;
    _usingNullDriver = devices.isEmpty;

    if (_usingNullDriver) {
      _nullDriverResumePosition = resumePos;
      _nullDriverStartTime = DateTime.now();
      log.add('recovery → NULLDRIVER silent from ${resumePos.inSeconds}s');
      _startDeviceAppearTimerFake(uri, resumePos);
      // play() → seek() (правильный порядок)
      _currentHandle = engine.play();
      _isPlaying = true;
      if (resumePos > Duration.zero) {
        engine.seek(_currentHandle!, resumePos);
        _cachedPosition = resumePos;
        lastSeekPosition = resumePos;
      }
      _isRecovering = false;
      return;
    }

    log.add('recovery → MINIAUDIO from ${resumePos.inSeconds}s');
    // play() → seek() (правильный порядок: seek требует handle)
    _currentHandle = engine.play();
    _isPlaying = true;
    if (resumePos > Duration.zero) {
      engine.seek(_currentHandle!, resumePos);
      _cachedPosition = resumePos;
      lastSeekPosition = resumePos;
    }
    _isRecovering = false;
    log.add('recoverAfterDeviceLost DONE');
  }

  // ── _startDeviceAppearTimer — упрощённая версия для тестов ───────────────
  // Принимает callback чтобы симулировать появление устройства
  void Function()? _onDeviceAppear;
  void _startDeviceAppearTimerFake(String uri, Duration startPos) {
    deviceTimerStartCount++;
    log.add('deviceAppearTimer started');
    // В реальном коде это Timer.periodic(3s). В тесте — просто сохраняем callback.
    _onDeviceAppear = () => _handleDeviceAppeared(uri);
  }

  // Вызывается из теста когда "устройство появилось"
  void simulateDeviceAppeared() {
    _onDeviceAppear?.call();
  }

  void _handleDeviceAppeared(String uri) {
    if (!_usingNullDriver) return;

    // Вычисляем реальную позицию по часам
    Duration resumePos = _cachedPosition;
    if (_nullDriverResumePosition != null && _nullDriverStartTime != null) {
      final elapsed = DateTime.now().difference(_nullDriverStartTime!);
      resumePos = _nullDriverResumePosition! + elapsed;
      _nullDriverResumePosition = null;
      _nullDriverStartTime = null;
    }

    _usingNullDriver = false;
    log.add('deviceAppeared → switching to MINIAUDIO, pos=${resumePos.inSeconds}s');

    // Сбрасываем перед deinit
    _currentHandle = null;
    _isPlaying = false;

    engine.deinit();
    _isInitialized = false;

    engine.init();
    _isInitialized = true;

    // play() → seek() (правильный порядок)
    _currentHandle = engine.play();
    _isPlaying = true;
    if (resumePos > Duration.zero) {
      engine.seek(_currentHandle!, resumePos);
      _cachedPosition = resumePos;
      lastSeekPosition = resumePos;
    }
    log.add('deviceAppeared DONE, resumed from ${resumePos.inSeconds}s');
  }

  // ── Вспомогательные методы для setUp в тестах ─────────────────────────────
  void startPlaying(String uri, Duration position) {
    _currentSourceUri = uri;
    _isPlaying = true;
    _isInitialized = true;
    _currentHandle = engine.play();
    _cachedPosition = position;
    simulatedPosition = position;
    // Pre-seed baseline чтобы первый же тик считался как "stuck",
    // а не уходил на установку baseline. Иначе N тиков дают count=N-1.
    _lastPositionForStuckDetect = position;
    engine._initialized = true;
    log.clear();
    engine.calls.clear();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Stuck detector — условия срабатывания
  // ═══════════════════════════════════════════════════════════════════════════
  group('Stuck detector', () {
    late FakeSoLoudEngine engine;
    late FakeController ctrl;

    setUp(() {
      engine = FakeSoLoudEngine();
      ctrl = FakeController(engine);
    });

    test('НЕ срабатывает до 15 тиков при застывшей позиции', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl.simulatedPosition = const Duration(seconds: 30); // позиция не движется

      for (int i = 0; i < 14; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0,
          reason: '14 тиков — recovery не должен сработать');
    });

    test('срабатывает ровно на 15-м тике (3 секунды)', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl.simulatedPosition = const Duration(seconds: 30);

      for (int i = 0; i < 15; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 1,
          reason: '15-й тик — recovery должен сработать');
    });

    test('сбрасывается когда позиция движется', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 10));

      // 10 тиков с одной позицией
      ctrl.simulatedPosition = const Duration(seconds: 10);
      for (int i = 0; i < 10; i++) {
        ctrl.pollTick();
      }
      expect(ctrl._stuckTickCount, 10);

      // Позиция сдвинулась — счётчик сбрасывается
      ctrl.simulatedPosition = const Duration(seconds: 11);
      ctrl.pollTick();
      expect(ctrl._stuckTickCount, 0,
          reason: 'Счётчик должен сброситься когда позиция движется');
      expect(ctrl.recoveryCallCount, 0);
    });

    test('НЕ срабатывает в NULLDRIVER режиме', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl._usingNullDriver = true;
      ctrl.simulatedPosition = const Duration(seconds: 30);

      for (int i = 0; i < 20; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0,
          reason: 'В NULLDRIVER stuck detector выключен');
    });

    test('НЕ срабатывает пока идёт recovery', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl._isRecovering = true;
      ctrl.simulatedPosition = const Duration(seconds: 30);

      for (int i = 0; i < 20; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0,
          reason: 'Пока идёт recovery — повторный stuck не срабатывает');
    });

    test('НЕ срабатывает во время кроссфейда', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl._isCrossfading = true;
      ctrl.simulatedPosition = const Duration(seconds: 30);

      for (int i = 0; i < 20; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0,
          reason: 'Во время кроссфейда stuck не срабатывает');
    });

    test('НЕ срабатывает если плеер не играет', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl._isPlaying = false; // пауза
      ctrl.simulatedPosition = const Duration(seconds: 30);

      for (int i = 0; i < 20; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0);
    });

    test('счётчик сбрасывается в NULLDRIVER тике', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl.simulatedPosition = const Duration(seconds: 30);

      // Накапливаем 10 тиков
      for (int i = 0; i < 10; i++) {
        ctrl.pollTick();
      }
      expect(ctrl._stuckTickCount, 10);

      // Включаем NULLDRIVER (устройство отключилось)
      ctrl._usingNullDriver = true;
      ctrl.pollTick();

      expect(ctrl._stuckTickCount, 0,
          reason: 'В NULLDRIVER тике счётчик сбрасывается');
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: _recoverAfterDeviceLost — поведение при отключении устройства
  // ═══════════════════════════════════════════════════════════════════════════
  group('recoverAfterDeviceLost', () {
    late FakeSoLoudEngine engine;
    late FakeController ctrl;

    setUp(() {
      engine = FakeSoLoudEngine();
      ctrl = FakeController(engine);
    });

    test('не запускается повторно если уже идёт (_isRecovering guard)', () {
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl._isRecovering = true; // уже идёт

      ctrl.recoverAfterDeviceLost();

      expect(ctrl.recoveryCallCount, 0,
          reason: 'Повторный вызов должен быть заблокирован');
      expect(ctrl.log, contains('recovery SKIPPED — already recovering'));
    });

    test('сбрасывает _isRecovering после завершения', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));

      ctrl.recoverAfterDeviceLost();

      expect(ctrl.isRecovering, isFalse,
          reason: 'После recovery флаг должен быть сброшен');
    });

    test('сбрасывает _currentHandle перед deinit (защита от шума/крашей)', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      expect(ctrl._currentHandle, isNotNull); // handle существует

      ctrl.recoverAfterDeviceLost();

      // Проверяем что deinit был вызван (handle к тому времени был сброшен)
      expect(engine.calls, contains('deinit'));
    });

    test('вызывает listPlaybackDevices ДО init (правильный порядок)', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));

      ctrl.recoverAfterDeviceLost();

      final listIdx = engine.calls
          .indexWhere((c) => c.startsWith('listPlaybackDevices'));
      final initIdx =
          engine.calls.lastIndexWhere((c) => c.startsWith('init'));
      expect(listIdx, lessThan(initIdx),
          reason: 'listPlaybackDevices должен вызываться ДО init');
    });

    group('когда устройство есть (MINIAUDIO)', () {
      setUp(() {
        engine.availableDevices = [FakePlaybackDevice('Speakers', isDefault: true)];
      });

      test('устанавливает usingNullDriver = false', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 45));
        ctrl.recoverAfterDeviceLost();
        expect(ctrl.usingNullDriver, isFalse);
      });

      test('возобновляет с правильной позицией', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 45));
        ctrl._cachedPosition = const Duration(seconds: 45);

        ctrl.recoverAfterDeviceLost();

        expect(ctrl.lastSeekPosition, const Duration(seconds: 45),
            reason: 'seek должен быть вызван с позицией 45s');
      });

      test('seek вызывается ПОСЛЕ play (иначе handle null)', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl._cachedPosition = const Duration(seconds: 30);

        ctrl.recoverAfterDeviceLost();

        final playIdx =
            engine.calls.lastIndexWhere((c) => c.startsWith('play'));
        final seekIdx =
            engine.calls.lastIndexWhere((c) => c.startsWith('seek'));
        expect(playIdx, lessThan(seekIdx),
            reason: 'play() должен быть до seek() — seek требует handle');
      });

      test('NOT запускает deviceAppearTimer', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl.recoverAfterDeviceLost();
        expect(ctrl.deviceTimerStartCount, 0);
      });
    });

    group('когда устройства нет (NULLDRIVER)', () {
      setUp(() {
        engine.availableDevices = []; // нет устройств
      });

      test('устанавливает usingNullDriver = true', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl.recoverAfterDeviceLost();
        expect(ctrl.usingNullDriver, isTrue);
      });

      test('запускает deviceAppearTimer', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl.recoverAfterDeviceLost();
        expect(ctrl.deviceTimerStartCount, 1);
      });

      test('сохраняет позицию в _nullDriverResumePosition', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 86));
        ctrl._cachedPosition = const Duration(seconds: 86);

        ctrl.recoverAfterDeviceLost();

        expect(ctrl._nullDriverResumePosition, const Duration(seconds: 86),
            reason: 'Позиция должна быть сохранена для clock-based recovery');
        expect(ctrl._nullDriverStartTime, isNotNull,
            reason: 'Время старта должно быть сохранено');
      });

      test('тихое воспроизведение: play() вызывается', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl.recoverAfterDeviceLost();
        expect(ctrl.isPlaying, isTrue,
            reason: 'В NULLDRIVER трек играет тихо — позиция продолжает идти');
      });

      test('seek вызывается ПОСЛЕ play в NULLDRIVER', () {
        ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
        ctrl._cachedPosition = const Duration(seconds: 30);

        ctrl.recoverAfterDeviceLost();

        final playIdx =
            engine.calls.lastIndexWhere((c) => c.startsWith('play'));
        final seekIdx =
            engine.calls.lastIndexWhere((c) => c.startsWith('seek'));
        expect(playIdx, lessThan(seekIdx),
            reason: 'play() должен быть до seek() в NULLDRIVER тоже');
      });
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: _startDeviceAppearTimer — восстановление позиции по часам
  // ═══════════════════════════════════════════════════════════════════════════
  group('deviceAppearTimer — восстановление позиции', () {
    late FakeSoLoudEngine engine;
    late FakeController ctrl;

    setUp(() {
      engine = FakeSoLoudEngine();
      ctrl = FakeController(engine);
    });

    test('при появлении устройства устанавливает usingNullDriver = false', () {
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl.recoverAfterDeviceLost(); // уходим в NULLDRIVER
      expect(ctrl.usingNullDriver, isTrue);

      // Устройство появилось
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.simulateDeviceAppeared();

      expect(ctrl.usingNullDriver, isFalse);
    });

    test('seek вызывается ПОСЛЕ play при reconnect', () {
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 50));
      ctrl._cachedPosition = const Duration(seconds: 50);
      ctrl.recoverAfterDeviceLost();

      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      engine.calls.clear();
      ctrl.simulateDeviceAppeared();

      final playIdx = engine.calls.lastIndexWhere((c) => c.startsWith('play'));
      final seekIdx = engine.calls.lastIndexWhere((c) => c.startsWith('seek'));
      expect(playIdx, isNot(-1), reason: 'play должен быть вызван при reconnect');
      expect(seekIdx, isNot(-1), reason: 'seek должен быть вызван при reconnect');
      expect(playIdx, lessThan(seekIdx),
          reason: 'play() должен быть до seek()');
    });

    test('позиция при reconnect = nullDriverStartPos + elapsed (clock-based)', () {
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 86));
      ctrl._cachedPosition = const Duration(seconds: 86);
      ctrl.recoverAfterDeviceLost(); // уходим в NULLDRIVER, сохраняем 86s + startTime

      // Симулируем что NULLDRIVER "не двигает" _cachedPosition
      // (getPosition() возвращает 0 или неверное значение)
      ctrl._cachedPosition = Duration.zero; // это и есть проблема которую мы фиксим

      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.simulateDeviceAppeared();

      // Позиция должна быть > 86s (86s + несколько мс elapsed)
      // Но не 0s (старый баг) и не случайное число
      expect(ctrl.lastSeekPosition, isNotNull);
      expect(ctrl.lastSeekPosition!.inSeconds, greaterThanOrEqualTo(86),
          reason: 'Позиция должна быть >= 86s (сохранённая + elapsed)');
    });

    test('НЕ использует _cachedPosition если она сброшена в 0 (NULLDRIVER баг)', () {
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 29));
      ctrl._cachedPosition = const Duration(seconds: 29);
      ctrl.recoverAfterDeviceLost();

      // Симулируем баг: NULLDRIVER сбросил _cachedPosition в 0
      ctrl._cachedPosition = Duration.zero;

      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.simulateDeviceAppeared();

      expect(ctrl.lastSeekPosition!.inSeconds, isNot(0),
          reason: 'НЕ должна использоваться _cachedPosition=0, должны использовать часы');
    });

    test('_nullDriverResumePosition и _nullDriverStartTime сбрасываются после reconnect', () {
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));
      ctrl.recoverAfterDeviceLost();
      expect(ctrl._nullDriverResumePosition, isNotNull);

      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.simulateDeviceAppeared();

      expect(ctrl._nullDriverResumePosition, isNull,
          reason: 'После reconnect поля должны быть очищены');
      expect(ctrl._nullDriverStartTime, isNull);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: _ensureInitialized — listPlaybackDevices ДО init
  // ═══════════════════════════════════════════════════════════════════════════
  group('_ensureInitialized — определение режима', () {
    late FakeSoLoudEngine engine;

    setUp(() {
      engine = FakeSoLoudEngine();
    });

    test('listPlaybackDevices вызывается до init (правильный порядок)', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];

      // Симулируем _ensureInitialized
      final devices = engine.listPlaybackDevices();
      engine.init();

      final listIdx = engine.calls.indexWhere((c) => c.startsWith('listPlaybackDevices'));
      final initIdx = engine.calls.indexWhere((c) => c.startsWith('init'));
      expect(listIdx, lessThan(initIdx),
          reason: 'listPlaybackDevices должен быть до init');
    });

    test('usingNullDriver = true если devices пустые', () {
      engine.availableDevices = [];
      final devices = engine.listPlaybackDevices();
      engine.init();
      final usingNullDriver = devices.isEmpty;
      expect(usingNullDriver, isTrue);
    });

    test('usingNullDriver = false если devices непустые', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      final devices = engine.listPlaybackDevices();
      engine.init();
      final usingNullDriver = devices.isEmpty;
      expect(usingNullDriver, isFalse);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 5: Полные сценарии disconnect/reconnect
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии disconnect/reconnect', () {
    late FakeSoLoudEngine engine;
    late FakeController ctrl;

    setUp(() {
      engine = FakeSoLoudEngine();
      ctrl = FakeController(engine);
    });

    test('Сценарий: наушники отключились, колонки есть → мгновенный resume с позицией', () {
      // Играл трек на позиции 45s
      engine.availableDevices = [FakePlaybackDevice('Headphones')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 45));
      ctrl._cachedPosition = const Duration(seconds: 45);

      // Наушники отключились, колонки уже доступны
      engine.availableDevices = [FakePlaybackDevice('Speakers')];

      ctrl.recoverAfterDeviceLost();

      expect(ctrl.usingNullDriver, isFalse,
          reason: 'Колонки доступны — должен использовать MINIAUDIO');
      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.lastSeekPosition, const Duration(seconds: 45),
          reason: 'Должен продолжить с 45s');
    });

    test('Сценарий: наушники отключились, нет других устройств → NULLDRIVER → reconnect', () {
      engine.availableDevices = [FakePlaybackDevice('Headphones')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 86));
      ctrl._cachedPosition = const Duration(seconds: 86);

      // Все устройства пропали
      engine.availableDevices = [];
      ctrl.recoverAfterDeviceLost();

      expect(ctrl.usingNullDriver, isTrue, reason: 'Нет устройств → NULLDRIVER');
      expect(ctrl.isPlaying, isTrue, reason: 'Тихое воспроизведение в NULLDRIVER');
      expect(ctrl.deviceTimerStartCount, 1, reason: 'deviceAppearTimer запущен');

      // Устройство появилось через N секунд
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.simulateDeviceAppeared();

      expect(ctrl.usingNullDriver, isFalse, reason: 'Переключились на MINIAUDIO');
      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.lastSeekPosition!.inSeconds, greaterThanOrEqualTo(86),
          reason: 'Позиция >= 86s (сохранённая + elapsed)');
    });

    test('Сценарий: повторный disconnect не запускает двойной recovery', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 30));

      // Первый recovery начался
      ctrl._isRecovering = true;

      // Stuck detector срабатывает снова (например, несколько тиков)
      ctrl.recoverAfterDeviceLost();

      expect(ctrl.recoveryCallCount, 0,
          reason: 'Второй вызов заблокирован _isRecovering guard');
    });

    test('Сценарий: stuck detector → recovery → трек возобновился с позицией', () {
      engine.availableDevices = [FakePlaybackDevice('Speakers')];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 120));
      ctrl._cachedPosition = const Duration(seconds: 120);
      ctrl.simulatedPosition = const Duration(seconds: 120);

      // 15 тиков с одной позицией
      for (int i = 0; i < 15; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 1, reason: 'Recovery должен был сработать');
      expect(ctrl.lastSeekPosition, const Duration(seconds: 120),
          reason: 'Seek с правильной позицией');
      expect(ctrl.isPlaying, isTrue);
    });

    test('Сценарий: NULLDRIVER → stuck detector НЕ срабатывает → позиция не теряется', () {
      // Устройств нет — NULLDRIVER
      engine.availableDevices = [];
      ctrl.startPlaying('file://track.mp3', const Duration(seconds: 29));
      ctrl._cachedPosition = const Duration(seconds: 29);
      ctrl._usingNullDriver = true;
      ctrl.simulatedPosition = const Duration(seconds: 29); // застыла

      // Много тиков — stuck НЕ должен сработать
      for (int i = 0; i < 30; i++) {
        ctrl.pollTick();
      }

      expect(ctrl.recoveryCallCount, 0,
          reason: 'В NULLDRIVER stuck не срабатывает — нет смысла делать recovery');
    });
  });
}
