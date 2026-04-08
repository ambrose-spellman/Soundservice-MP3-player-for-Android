import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Fake SoLoud handle — просто целое число
// ─────────────────────────────────────────────────────────────────────────────
typedef FakeHandle = int;

// ─────────────────────────────────────────────────────────────────────────────
// Fake SoLoud API — записывает вызовы вместо нативных вызовов
// ─────────────────────────────────────────────────────────────────────────────
class FakeSoLoud {
  // handle → текущая громкость
  final Map<FakeHandle, double> volumes = {};
  // handle → последний fadeVolume target
  final Map<FakeHandle, double> fadeTargets = {};
  final List<String> calls = [];
  int _nextHandle = 1;

  FakeHandle play(double volume) {
    final h = _nextHandle++;
    volumes[h] = volume;
    calls.add('play($h, vol=$volume)');
    return h;
  }

  void setVolume(FakeHandle h, double v) {
    volumes[h] = v;
    calls.add('setVolume($h, $v)');
  }

  void fadeVolume(FakeHandle h, double to, Duration duration) {
    if (duration == Duration.zero) {
      // мгновенное применение
      volumes[h] = to;
    }
    fadeTargets[h] = to;
    calls.add('fadeVolume($h, $to, ${duration.inMilliseconds}ms)');
  }

  void scheduleStop(FakeHandle h, Duration d) {
    calls.add('scheduleStop($h)');
  }

  bool isValidHandle(FakeHandle h) => volumes.containsKey(h);

  void stop(FakeHandle h) {
    volumes.remove(h);
    calls.add('stop($h)');
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Fake контроллер — копирует логику setVolume и executeCrossfade
// из SoLoudCrossfadeController без I/O
// ─────────────────────────────────────────────────────────────────────────────
class FakeCrossfadeController {
  final FakeSoLoud soloud;

  FakeHandle? _currentHandle;
  FakeHandle? _nextHandle;

  bool _isCrossfading = false;
  double _normalVolume = 1.0;
  double _volume = 1.0;

  FakeCrossfadeController(this.soloud);

  double get volume => _volume;
  double get normalVolume => _normalVolume;
  bool get isCrossfading => _isCrossfading;

  // Имитирует начальное состояние: трек играет
  void simulateTrackPlaying() {
    _currentHandle = soloud.play(1.0);
    _isCrossfading = false;
  }

  // ── setVolume — точная копия логики из SoLoudCrossfadeController ─────────
  Future<void> setVolume(double volume) async {
    _volume = volume;
    _normalVolume = volume; // всегда обновляем
    if (_isCrossfading) {
      if (_nextHandle != null) {
        soloud.fadeVolume(_nextHandle!, volume, Duration.zero);
      }
      // currentHandle фейдится к 0 — не мешаем
    } else {
      if (_currentHandle != null) {
        soloud.setVolume(_currentHandle!, volume);
      }
    }
  }

  // ── executeCrossfade — упрощённая копия (без реального ожидания) ──────────
  // Принимает callback чтобы симулировать действие пользователя в середине
  Future<void> executeCrossfade({
    Duration duration = const Duration(seconds: 6),
    void Function(FakeCrossfadeController)? duringCrossfade,
  }) async {
    final targetVolume = _normalVolume;
    _isCrossfading = true;

    // Запускаем следующий трек на volume=0
    _nextHandle = soloud.play(0.0);

    // SoLoud фейды (нативные — в тесте просто записываем)
    soloud.fadeVolume(_currentHandle!, 0.0, duration);
    soloud.fadeVolume(_nextHandle!, targetVolume, duration);
    soloud.scheduleStop(_currentHandle!, duration);

    // Симулируем действие пользователя ВО ВРЕМЯ кроссфейда
    duringCrossfade?.call(this);

    // --- 6 секунд прошло ---
    // Swap: следующий становится текущим
    final oldHandle = _currentHandle;
    _currentHandle = _nextHandle;
    _nextHandle = null;

    // ФИКС: используем _normalVolume вместо targetVolume
    _volume = _normalVolume;
    if (_currentHandle != null) {
      soloud.setVolume(_currentHandle!, _normalVolume);
    }

    // Останавливаем старый
    if (oldHandle != null) soloud.stop(oldHandle);

    _isCrossfading = false;
  }

  // ── executeCrossfade (СЛОМАННАЯ версия — до фикса) ───────────────────────
  Future<void> executeCrossfade_BROKEN({
    void Function(FakeCrossfadeController)? duringCrossfade,
  }) async {
    final targetVolume = _normalVolume; // захватываем ДО кроссфейда
    _isCrossfading = true;

    _nextHandle = soloud.play(0.0);
    soloud.fadeVolume(_currentHandle!, 0.0, const Duration(seconds: 6));
    soloud.fadeVolume(_nextHandle!, targetVolume, const Duration(seconds: 6));
    soloud.scheduleStop(_currentHandle!, const Duration(seconds: 6));

    // Действие пользователя
    duringCrossfade?.call(this);

    // БАГ: _normalVolume не обновлялся при _isCrossfading, поэтому
    // targetVolume остался = 1.0

    final oldHandle = _currentHandle;
    _currentHandle = _nextHandle;
    _nextHandle = null;
    _volume = targetVolume; // ← БАГ: 1.0 даже если пользователь нажал mute

    if (_currentHandle != null) {
      // БАГ: нет setVolume — фейд уже установил targetVolume=1.0
    }

    if (oldHandle != null) soloud.stop(oldHandle);
    _isCrossfading = false;
  }

  // ── setVolume СЛОМАННАЯ (до фикса) ───────────────────────────────────────
  Future<void> setVolume_BROKEN(double volume) async {
    _volume = volume;
    if (!_isCrossfading) {
      _normalVolume = volume; // ← БАГ: при кроссфейде не обновляется
    }
    if (_currentHandle != null) {
      soloud.setVolume(_currentHandle!, volume);
    }
    // БАГ: _nextHandle не обновляется вообще
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ── Обычный setVolume (не во время кроссфейда) ────────────────────────────
  group('setVolume — без кроссфейда', () {
    test('устанавливает громкость на текущий хэндл', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.setVolume(0.5);

      expect(c.volume, 0.5);
      expect(c.normalVolume, 0.5);
      expect(s.volumes[c._currentHandle], 0.5);
    });

    test('mute: устанавливает 0.0', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.setVolume(0.0);

      expect(c.volume, 0.0);
      expect(s.volumes[c._currentHandle], 0.0);
    });

    test('unmute: восстанавливает громкость', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.setVolume(0.0);
      await c.setVolume(0.8);

      expect(c.volume, 0.8);
      expect(s.volumes[c._currentHandle], 0.8);
    });
  });

  // ── Mute ВО ВРЕМЯ кроссфейда ──────────────────────────────────────────────
  group('setVolume — во время кроссфейда', () {
    test('ФИКС: mute во время кроссфейда — normalVolume обновляется', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.executeCrossfade(
        duringCrossfade: (ctrl) {
          ctrl.setVolume(0.0); // mute во время кроссфейда
        },
      );

      expect(c.normalVolume, 0.0, reason: 'normalVolume должен обновиться');
    });

    test('ФИКС: mute во время кроссфейда — после завершения звук muted', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.executeCrossfade(
        duringCrossfade: (ctrl) {
          ctrl.setVolume(0.0); // mute
        },
      );

      expect(c.volume, 0.0);
      // Новый трек должен иметь громкость 0.0
      expect(s.volumes[c._currentHandle], 0.0,
          reason: 'Новый трек должен играть с громкостью 0.0 после mute');
    });

    test('ФИКС: новый хэндл получает fadeVolume(0.0, 0ms) при mute', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      int? nextHandleCapture;

      await c.executeCrossfade(
        duringCrossfade: (ctrl) {
          nextHandleCapture = ctrl._nextHandle;
          ctrl.setVolume(0.0);
        },
      );

      expect(s.calls, contains('fadeVolume($nextHandleCapture, 0.0, 0ms)'),
          reason: 'Должен был вызваться мгновенный fadeVolume(0.0) на nextHandle');
    });

    test('ФИКС: unmute во время кроссфейда — после завершения звук unmuted', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();
      await c.setVolume(0.0); // изначально muted

      await c.executeCrossfade(
        duringCrossfade: (ctrl) {
          ctrl.setVolume(0.7); // unmute во время кроссфейда
        },
      );

      expect(c.volume, 0.7);
      expect(s.volumes[c._currentHandle], 0.7);
    });

    test('ФИКС: изменение громкости в середине кроссфейда — корректно применяется', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.executeCrossfade(
        duringCrossfade: (ctrl) {
          ctrl.setVolume(0.3);
        },
      );

      expect(c.volume, 0.3);
      expect(s.volumes[c._currentHandle], 0.3);
    });

    test('без изменения громкости — кроссфейд завершается с normalVolume', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();
      await c.setVolume(0.8); // устанавливаем до кроссфейда

      await c.executeCrossfade(); // без действий пользователя

      expect(c.volume, 0.8);
      expect(s.volumes[c._currentHandle], 0.8);
    });
  });

  // ── Демонстрация бага (СЛОМАННАЯ версия) ──────────────────────────────────
  group('СЛОМАННАЯ версия — демонстрация бага', () {
    test('БАГ: mute во время кроссфейда — normalVolume НЕ обновляется', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      // Используем сломанный setVolume
      c._isCrossfading = true; // симулируем начало кроссфейда
      await c.setVolume_BROKEN(0.0); // mute

      // normalVolume остался 1.0 — это и есть баг
      expect(c.normalVolume, 1.0,
          reason: 'ВОСПРОИЗВОДИТ БАГ: normalVolume не обновился');
      c._isCrossfading = false;
    });

    test('БАГ: после кроссфейда звук восстанавливается несмотря на mute', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      await c.executeCrossfade_BROKEN(
        duringCrossfade: (ctrl) {
          ctrl.setVolume_BROKEN(0.0); // mute (сломанный)
        },
      );

      // После кроссфейда _volume = targetVolume = 1.0 — звук вернулся!
      expect(c.volume, 1.0,
          reason: 'ВОСПРОИЗВОДИТ БАГ: после кроссфейда mute сброшен');
    });
  });

  // ── Флаги состояния ───────────────────────────────────────────────────────
  group('флаги состояния кроссфейда', () {
    test('isCrossfading = false до и после кроссфейда', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();

      expect(c.isCrossfading, isFalse);
      final future = c.executeCrossfade();
      // Нет async gap между проверкой — тест синхронный
      await future;
      expect(c.isCrossfading, isFalse);
    });

    test('после кроссфейда currentHandle — это новый трек', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();
      final originalHandle = c._currentHandle;

      await c.executeCrossfade();

      expect(c._currentHandle, isNot(originalHandle),
          reason: 'После кроссфейда currentHandle должен измениться');
    });

    test('после кроссфейда старый хэндл остановлен', () async {
      final s = FakeSoLoud();
      final c = FakeCrossfadeController(s)..simulateTrackPlaying();
      final originalHandle = c._currentHandle!;

      await c.executeCrossfade();

      expect(s.volumes.containsKey(originalHandle), isFalse,
          reason: 'Старый хэндл должен быть остановлен');
    });
  });
}
