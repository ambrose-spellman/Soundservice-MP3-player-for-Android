import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Минимальный стаб AudioService для тестирования логики play/pause
// Повторяет только те поля и методы, которые используются в условиях
// ─────────────────────────────────────────────────────────────────────────────
class FakeAudioService {
  bool _isPausedByUser = false;
  bool _wasPlaying = false;
  bool _isPlayingCommercial = false;
  bool _playing = false;
  bool _engineDied = false;

  final List<String> calls = [];

  // ── Геттеры (аналогичны AudioPlayerService) ───────────────────────────────
  bool get isPausedByUser => _isPausedByUser;
  bool get playing => _playing;

  /// Аналог shouldAutoPlay из AudioPlayerService:
  ///   _wasPlaying && !_isPlayingCommercial && !_isPausedByUser
  bool get shouldAutoPlay =>
      _wasPlaying && !_isPlayingCommercial && !_isPausedByUser;

  // ── Мутаторы состояния ────────────────────────────────────────────────────
  void setWasPlaying(bool v) => _wasPlaying = v;
  void setPlayingCommercial(bool v) => _isPlayingCommercial = v;
  void setEngineDied(bool v) => _engineDied = v;

  // ── play() ────────────────────────────────────────────────────────────────
  Future<void> play() async {
    calls.add('play');
    _isPausedByUser = false; // play() сбрасывает флаг
    _wasPlaying = true;
    _playing = true;
  }

  // ── pause() ───────────────────────────────────────────────────────────────
  Future<void> pause() async {
    calls.add('pause');
    _isPausedByUser = true; // pause() устанавливает флаг
    _wasPlaying = false;
    _playing = false;
  }

  // ── clearPausedByUser() ───────────────────────────────────────────────────
  void clearPausedByUser() {
    calls.add('clearPausedByUser');
    _isPausedByUser = false;
  }

  // ── resetInitializationFlag() (аналог SoLoudCrossfadeController) ──────────
  /// Возвращает true только если движок реально погиб.
  bool resetInitializationFlag() {
    calls.add('resetInitializationFlag');
    return _engineDied;
  }

  // ── recoverAfterSystemResume() (копия логики из AudioPlayerService) ────────
  Future<void> recoverAfterSystemResume() async {
    calls.add('recoverAfterSystemResume:called');
    final engineDied = resetInitializationFlag();
    if (!engineDied) {
      calls.add('recoverAfterSystemResume:skipped');
      return;
    }
    calls.add('recoverAfterSystemResume:reloading');
    if (!_isPausedByUser) {
      await play();
      calls.add('recoverAfterSystemResume:resumed');
    } else {
      // play → seek → pause (создаём handle для seek)
      await play();
      await pause();
      calls.add('recoverAfterSystemResume:stayed_paused');
    }
  }

  // ── _ensurePlaybackStarted() (копия логики из AudioPlayerService) ──────────
  Future<void> ensurePlaybackStarted() async {
    if (_isPausedByUser) {
      calls.add('ensurePlayback:skipped_paused');
      return;
    }
    if (!_playing) {
      await play();
      calls.add('ensurePlayback:started');
    }
  }

  // ── Аналог логики авто-старта из ScheduleService (строка 2274) ────────────
  Future<void> scheduleAutoStartAfterPlaylistChange({
    required int trackCount,
  }) async {
    if (!_playing && !_isPausedByUser && trackCount >= 2) {
      await play();
      calls.add('schedule:autoStarted');
    } else if (_isPausedByUser) {
      calls.add('schedule:skipped_paused');
    } else if (_playing) {
      calls.add('schedule:skipped_already_playing');
    }
  }

  // ── Аналог логики переключения плейлиста (shouldAutoPlay) ─────────────────
  Future<void> onPlaylistSwitch() async {
    if (shouldAutoPlay) {
      await play();
      calls.add('playlistSwitch:autoPlayed');
    } else {
      calls.add('playlistSwitch:notPlayed');
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Флаги isPausedByUser после play() и pause()
  // ═══════════════════════════════════════════════════════════════════════════
  group('isPausedByUser — переходы состояния', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('play() сбрасывает isPausedByUser в false', () async {
      await svc.pause(); // сначала ставим паузу
      expect(svc.isPausedByUser, isTrue);
      await svc.play();
      expect(svc.isPausedByUser, isFalse);
    });

    test('pause() устанавливает isPausedByUser в true', () async {
      await svc.play();
      expect(svc.isPausedByUser, isFalse);
      await svc.pause();
      expect(svc.isPausedByUser, isTrue);
    });

    test('clearPausedByUser() сбрасывает флаг без запуска play()', () async {
      await svc.pause();
      expect(svc.isPausedByUser, isTrue);
      svc.clearPausedByUser();
      expect(svc.isPausedByUser, isFalse);
      expect(svc.playing, isFalse); // play НЕ вызывался
      expect(svc.calls, isNot(contains('play')));
    });

    test('повторный play() не ломает флаг', () async {
      await svc.play();
      await svc.play();
      expect(svc.isPausedByUser, isFalse);
      expect(svc.playing, isTrue);
    });

    test('повторная pause() не ломает флаг', () async {
      await svc.pause();
      await svc.pause();
      expect(svc.isPausedByUser, isTrue);
      expect(svc.playing, isFalse);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: shouldAutoPlay
  // Условие: wasPlaying && !isPlayingCommercial && !isPausedByUser
  // ═══════════════════════════════════════════════════════════════════════════
  group('shouldAutoPlay', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('true если wasPlaying=true и нет коммерческого и нет паузы', () {
      svc.setWasPlaying(true);
      expect(svc.shouldAutoPlay, isTrue);
    });

    test('false если пользователь поставил паузу', () async {
      svc.setWasPlaying(true);
      await svc.pause(); // устанавливает isPausedByUser=true
      expect(svc.shouldAutoPlay, isFalse);
    });

    test('false если играет рекламный блок', () {
      svc.setWasPlaying(true);
      svc.setPlayingCommercial(true);
      expect(svc.shouldAutoPlay, isFalse);
    });

    test('false если wasPlaying=false (плеер ещё не запускался)', () {
      // Все остальные флаги в дефолтном состоянии (false)
      expect(svc.shouldAutoPlay, isFalse);
    });

    test('false после pause() + clearPausedByUser() — pause() сбросил wasPlaying', () async {
      // pause() устанавливает _wasPlaying=false и _isPausedByUser=true
      // clearPausedByUser() сбрасывает только _isPausedByUser, но wasPlaying остаётся false
      // → shouldAutoPlay всё равно false, пока play() не вызван явно
      svc.setWasPlaying(true);
      await svc.pause();
      expect(svc.shouldAutoPlay, isFalse);
      svc.clearPausedByUser();
      expect(svc.shouldAutoPlay, isFalse); // wasPlaying=false не восстанавливается
    });

    test('true после clearPausedByUser() + play() — play() восстанавливает wasPlaying', () async {
      svc.setWasPlaying(true);
      await svc.pause();
      svc.clearPausedByUser();
      await svc.play(); // play() устанавливает wasPlaying=true, isPausedByUser=false
      expect(svc.shouldAutoPlay, isTrue);
    });

    test('false если и коммерческое и пауза', () async {
      svc.setWasPlaying(true);
      svc.setPlayingCommercial(true);
      await svc.pause();
      expect(svc.shouldAutoPlay, isFalse);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: _ensurePlaybackStarted — guard isPausedByUser
  // ═══════════════════════════════════════════════════════════════════════════
  group('_ensurePlaybackStarted', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('НЕ запускает play если пользователь поставил паузу', () async {
      await svc.pause();
      final callsBefore = List<String>.from(svc.calls);
      await svc.ensurePlaybackStarted();
      expect(svc.calls.last, 'ensurePlayback:skipped_paused');
      expect(svc.playing, isFalse);
    });

    test('запускает play если не паузирован и не играет', () async {
      // Плеер не играет и isPausedByUser=false
      await svc.ensurePlaybackStarted();
      expect(svc.playing, isTrue);
      expect(svc.calls, contains('ensurePlayback:started'));
    });

    test('НЕ вызывает play если уже играет', () async {
      await svc.play();
      svc.calls.clear();
      await svc.ensurePlaybackStarted();
      expect(svc.calls, isNot(contains('play')));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: ScheduleService — авто-старт после смены плейлиста
  // ═══════════════════════════════════════════════════════════════════════════
  group('ScheduleService авто-старт после смены плейлиста', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('запускает play если не играет, не на паузе и треков >= 2', () async {
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 5);
      expect(svc.playing, isTrue);
      expect(svc.calls, contains('schedule:autoStarted'));
    });

    test('НЕ запускает play если пользователь поставил паузу (явно)', () async {
      await svc.pause();
      svc.calls.clear();
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 5);
      expect(svc.playing, isFalse);
      expect(svc.calls, contains('schedule:skipped_paused'));
    });

    test('НЕ запускает play если треков меньше 2', () async {
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 1);
      expect(svc.playing, isFalse);
    });

    test('НЕ запускает play если уже играет', () async {
      await svc.play();
      svc.calls.clear();
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 5);
      expect(svc.calls, contains('schedule:skipped_already_playing'));
    });

    test('после clearPausedByUser() + смена плейлиста → автостарт разрешён',
        () async {
      await svc.pause();
      svc.clearPausedByUser();
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 5);
      expect(svc.playing, isTrue);
      expect(svc.calls, contains('schedule:autoStarted'));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 5: Переключение плейлиста (shouldAutoPlay)
  // ═══════════════════════════════════════════════════════════════════════════
  group('onPlaylistSwitch — авто-старт по shouldAutoPlay', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('авто-старт если wasPlaying=true и нет паузы и нет рекламы', () async {
      svc.setWasPlaying(true);
      await svc.onPlaylistSwitch();
      expect(svc.playing, isTrue);
      expect(svc.calls, contains('playlistSwitch:autoPlayed'));
    });

    test('НЕ запускает если пользователь поставил паузу', () async {
      svc.setWasPlaying(true);
      await svc.pause();
      await svc.onPlaylistSwitch();
      expect(svc.playing, isFalse);
      expect(svc.calls, contains('playlistSwitch:notPlayed'));
    });

    test('НЕ запускает если идёт реклама', () async {
      svc.setWasPlaying(true);
      svc.setPlayingCommercial(true);
      await svc.onPlaylistSwitch();
      expect(svc.playing, isFalse);
      expect(svc.calls, contains('playlistSwitch:notPlayed'));
    });

    test('НЕ запускает если wasPlaying=false (первый запуск)', () async {
      await svc.onPlaylistSwitch();
      expect(svc.playing, isFalse);
      expect(svc.calls, contains('playlistSwitch:notPlayed'));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 6: recoverAfterSystemResume — пробуждение из сна
  // ═══════════════════════════════════════════════════════════════════════════
  group('recoverAfterSystemResume', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('пропускает recovery если движок живой (обычный фокус окна)', () async {
      svc.setEngineDied(false);
      await svc.recoverAfterSystemResume();
      expect(svc.calls, contains('recoverAfterSystemResume:skipped'));
      expect(svc.calls, isNot(contains('recoverAfterSystemResume:reloading')));
      expect(svc.playing, isFalse);
    });

    test('выполняет recovery и возобновляет play если движок погиб', () async {
      svc.setEngineDied(true);
      await svc.recoverAfterSystemResume();
      expect(svc.calls, contains('recoverAfterSystemResume:reloading'));
      expect(svc.calls, contains('recoverAfterSystemResume:resumed'));
      expect(svc.playing, isTrue);
      expect(svc.isPausedByUser, isFalse);
    });

    test('выполняет recovery но остаётся на паузе если пользователь паузировал',
        () async {
      svc.setEngineDied(true);
      // Симулируем: пользователь поставил паузу до сна
      svc._isPausedByUser = true;
      await svc.recoverAfterSystemResume();
      expect(svc.calls, contains('recoverAfterSystemResume:reloading'));
      expect(svc.calls, contains('recoverAfterSystemResume:stayed_paused'));
      expect(svc.playing, isFalse);
      expect(svc.isPausedByUser, isTrue);
    });

    test('НЕ делает recovery при переключении окна (engineDied=false)', () async {
      svc.setEngineDied(false);
      await svc.play(); // играет трек
      svc.calls.clear();
      await svc.recoverAfterSystemResume(); // пользователь переключил окно
      expect(svc.playing, isTrue); // воспроизведение НЕ прервалось
      expect(svc.calls, isNot(contains('recoverAfterSystemResume:reloading')));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 7: Полные сценарии (интеграционные)
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии использования', () {
    late FakeAudioService svc;
    setUp(() => svc = FakeAudioService());

    test('Сценарий: пользователь паузирует → обновление расписания → нет авто-старта',
        () async {
      await svc.play();
      await svc.pause();
      expect(svc.isPausedByUser, isTrue);

      // Расписание обновляется с сервера
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 10);
      expect(svc.playing, isFalse); // пауза сохранена!
    });

    test(
        'Сценарий: нет расписания → пауза → расписание появилось → clearPausedByUser → авто-старт',
        () async {
      await svc.play();
      await svc.pause();

      // Расписание было неактивно, теперь стало активным (системный переход)
      svc.clearPausedByUser(); // только при переходе нет→есть расписание
      await svc.scheduleAutoStartAfterPlaylistChange(trackCount: 5);
      expect(svc.playing, isTrue);
    });

    test('Сценарий: ПК заснул (движок умер) → проснулся → плеер восстановился',
        () async {
      await svc.play();
      svc.setEngineDied(true); // ОС уничтожила движок

      await svc.recoverAfterSystemResume();
      expect(svc.playing, isTrue);
    });

    test(
        'Сценарий: пользователь паузировал → ПК заснул → проснулся → остаётся на паузе',
        () async {
      await svc.play();
      await svc.pause();
      svc.setEngineDied(true);

      await svc.recoverAfterSystemResume();
      expect(svc.playing, isFalse);
      expect(svc.isPausedByUser, isTrue);
    });

    test('Сценарий: переключение окна (не сон) → воспроизведение НЕ прерывается',
        () async {
      await svc.play();
      svc.setEngineDied(false); // движок жив

      await svc.recoverAfterSystemResume();
      expect(svc.playing, isTrue); // продолжает играть
    });

    test('Сценарий: переход плейлиста когда играет реклама → нет авто-старта',
        () async {
      svc.setWasPlaying(true);
      svc.setPlayingCommercial(true);
      await svc.onPlaylistSwitch();
      expect(svc.playing, isFalse);
    });
  });
}
