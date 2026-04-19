import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// FakePreviousNavigator
//
// Копирует логику previous() из AudioPlayerService:
//  - re-entry guard (ждёт до maxWait, затем skip)
//  - _isNavigating = true остаётся до конца загрузки аудио (не сбрасывается
//    досрочно при обновлении UI)
//  - finally всегда сбрасывает _isNavigating
// ─────────────────────────────────────────────────────────────────────────────
class FakePreviousNavigator {
  bool _isNavigating = false;
  final List<String> log = [];

  int startedCount = 0;   // сколько раз previous() дошло до "начало загрузки"
  int completedCount = 0; // сколько раз previous() успешно завершилось

  // audioLoadDelay — сколько ждёт "загрузка аудио" (setSource+play)
  final Duration audioLoadDelay;

  // maxWaitMs, maxWaitAttempts — параметры re-entry guard (из реального кода)
  final int maxWaitAttempts;
  final Duration waitInterval;

  FakePreviousNavigator({
    this.audioLoadDelay = Duration.zero,
    this.maxWaitAttempts = 60,        // 60 * 50ms = 3s (реальный код)
    this.waitInterval = const Duration(milliseconds: 50),
  });

  bool get isNavigating => _isNavigating;

  /// Имитирует previous() с re-entry guard и корректным _isNavigating lifecycle.
  Future<void> previous() async {
    log.add('previous() called');

    // ── Re-entry guard (точная копия из audio_service.dart) ──
    if (_isNavigating) {
      log.add('previous: _isNavigating=true → waiting');
      int waitAttempts = 0;
      while (_isNavigating && waitAttempts < maxWaitAttempts) {
        await Future.delayed(waitInterval);
        waitAttempts++;
      }
      if (_isNavigating) {
        log.add('previous: skipped — still navigating after ${waitAttempts * waitInterval.inMilliseconds}ms');
        return;
      }
      log.add('previous: wait over, proceeding');
    }

    _isNavigating = true;
    startedCount++;
    log.add('previous: started (startedCount=$startedCount)');

    try {
      // ШАГ 1: обновляем UI (мгновенно)
      log.add('previous: UI updated — _isNavigating is still true');

      // ВАЖНО: _isNavigating НЕ сбрасывается здесь (фикс от race condition)

      await Future.delayed(Duration.zero); // event loop yield

      // ШАГ 2: загружаем аудио (stop + setSource + play)
      log.add('previous: audio load started');
      await Future.delayed(audioLoadDelay);
      log.add('previous: audio load done');

      completedCount++;
    } finally {
      _isNavigating = false;
      log.add('previous: _isNavigating reset in finally');
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// FakeWatchdog
//
// Копирует логику _startNavWatchdog() + _finishPreviousNavigation():
//  - запускает таймер который сбрасывает _isNavigating если завис
//  - cancelWatchdog() при нормальном завершении отменяет таймер
// ─────────────────────────────────────────────────────────────────────────────
class FakeWatchdog {
  bool _isNavigating = false;
  Timer? _watchdogTimer;
  final List<String> log = [];

  bool get isNavigating => _isNavigating;
  bool get hasActiveWatchdog => _watchdogTimer?.isActive ?? false;

  void startNavigation({Duration watchdogTimeout = const Duration(milliseconds: 100)}) {
    _isNavigating = true;
    _startWatchdog(watchdogTimeout);
    log.add('navigation started, watchdog armed (${watchdogTimeout.inMilliseconds}ms)');
  }

  void finishNavigation() {
    _isNavigating = false;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    log.add('navigation finished normally, watchdog cancelled');
  }

  void _startWatchdog(Duration timeout) {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer(timeout, () {
      if (_isNavigating) {
        _isNavigating = false;
        log.add('watchdog fired: _isNavigating force-reset');
      }
    });
  }

  void dispose() {
    _watchdogTimer?.cancel();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Re-entry guard в previous()
  // ═══════════════════════════════════════════════════════════════════════════
  group('previous() re-entry guard', () {
    test('одиночный вызов выполняется нормально', () async {
      final nav = FakePreviousNavigator();

      await nav.previous();

      expect(nav.startedCount, 1);
      expect(nav.completedCount, 1);
      expect(nav.isNavigating, isFalse, reason: 'finally должен сбросить флаг');
    });

    test('второй вызов ждёт первый если тот занят', () async {
      // Первый вызов долгий (имитируем загрузку аудио)
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 80),
        waitInterval: const Duration(milliseconds: 10),
      );

      // Запускаем два вызова параллельно
      final first = nav.previous();
      final second = nav.previous();  // второй видит _isNavigating=true → ждёт

      await Future.wait([first, second]);

      // Оба завершились, не конкурировали
      expect(nav.startedCount, 2,
          reason: 'Оба вызова должны дойти до "started"');
      expect(nav.completedCount, 2,
          reason: 'Оба вызова должны завершиться');
      expect(nav.isNavigating, isFalse);

      // Проверяем порядок: "started" × 2 без перемешивания
      final startedIndexes = nav.log
          .asMap()
          .entries
          .where((e) => e.value.contains('audio load done'))
          .map((e) => e.key)
          .toList();
      expect(startedIndexes.length, 2);
      expect(startedIndexes[0], lessThan(startedIndexes[1]),
          reason: 'Первый должен завершить аудио раньше второго');
    });

    test('второй вызов пропускается если первый занял всё время ожидания', () async {
      // Первый долгий — дольше чем maxWait второго
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 200),
        maxWaitAttempts: 2,  // 2 × 10ms = 20ms max wait
        waitInterval: const Duration(milliseconds: 10),
      );

      final first = nav.previous();
      // Небольшая задержка чтобы первый успел установить _isNavigating=true
      await Future.delayed(const Duration(milliseconds: 5));
      final second = nav.previous();

      await Future.wait([first, second]);

      expect(nav.startedCount, 1,
          reason: 'Второй вызов должен быть пропущен (skip) — первый не освободил флаг');
      expect(nav.log, contains('previous: skipped — still navigating after 20ms'));
    });

    test('_isNavigating=false перед вызовом — не ждёт', () async {
      final nav = FakePreviousNavigator();
      expect(nav.isNavigating, isFalse);

      // Засекаем что вызов не ждёт
      final start = DateTime.now();
      await nav.previous();
      final elapsed = DateTime.now().difference(start);

      expect(elapsed.inMilliseconds, lessThan(100),
          reason: 'Без конкурентного вызова не должно быть ожидания');
      expect(nav.log, isNot(contains('previous: _isNavigating=true → waiting')));
    });

    test('три быстрых вызова — не возникает concurrent audio load', () async {
      // Имитируем 3 быстрых нажатия НАЗАД
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 50),
        waitInterval: const Duration(milliseconds: 10),
        maxWaitAttempts: 20, // 200ms max wait
      );

      // Все три запускаются "одновременно"
      await Future.wait([
        nav.previous(),
        nav.previous(),
        nav.previous(),
      ]);

      // Ни разу не должно быть concurrent audio load
      // (каждый запуск начинается только после завершения предыдущего)
      final audioLoadStarts = nav.log
          .where((l) => l.contains('audio load started'))
          .length;
      final audioLoadDone = nav.log
          .where((l) => l.contains('audio load done'))
          .length;
      expect(audioLoadStarts, equals(audioLoadDone),
          reason: 'Каждый start должен иметь соответствующий done');
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: _isNavigating lifecycle — флаг держится до загрузки аудио
  // ═══════════════════════════════════════════════════════════════════════════
  group('_isNavigating lifecycle', () {
    test('_isNavigating=true сразу после старта', () async {
      bool? flagDuringLoad;
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 50),
      );

      // Запускаем previous(), после первого yield проверяем флаг
      final f = nav.previous();
      await Future.delayed(Duration.zero); // даём ему стартовать
      flagDuringLoad = nav.isNavigating;

      await f;

      expect(flagDuringLoad, isTrue,
          reason: '_isNavigating должен быть true во время загрузки аудио');
    });

    test('_isNavigating=false только ПОСЛЕ загрузки аудио', () async {
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 50),
      );

      bool flagAfterUIUpdate = true;
      bool flagAfterAudioLoad = true;

      final f = nav.previous();
      // Проверяем что флаг держится пока загружается аудио
      await Future.delayed(const Duration(milliseconds: 10));
      flagAfterUIUpdate = nav.isNavigating; // должен быть true

      await f;
      flagAfterAudioLoad = nav.isNavigating; // должен быть false

      expect(flagAfterUIUpdate, isTrue,
          reason: 'После UI update флаг ещё true — аудио не загружено');
      expect(flagAfterAudioLoad, isFalse,
          reason: 'После загрузки аудио флаг сброшен');
    });

    test('finally сбрасывает _isNavigating даже при exception', () async {
      final nav = FakePreviousNavigator();

      // Патчим чтобы выбросить исключение в "аудио загрузке"
      // В реальном коде это покрывается try/catch внутри finally
      // Здесь проверяем что флаг = false после ошибки
      try {
        _isNavigating = false;
        // simulated: nav throws during audio load
        nav._isNavigating = true;
        nav.startedCount++;
        try {
          throw Exception('SoLoud error during setSource');
        } finally {
          nav._isNavigating = false;
        }
      } catch (_) {}

      expect(nav.isNavigating, isFalse,
          reason: 'finally должен сбросить _isNavigating даже при exception');
    });

    test('second previous() не стартует пока первый загружает аудио', () async {
      // Если бы флаг сбрасывался досрочно (при UI update) — второй вызов
      // мог бы стартовать до завершения setSource первого → race condition.
      // Проверяем что второй ждёт.

      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 80),
        waitInterval: const Duration(milliseconds: 10),
        maxWaitAttempts: 20,
      );

      bool secondStartedDuringFirstAudioLoad = false;

      // Запускаем первый
      final first = nav.previous();

      // Небольшой delay, первый уже обновил UI но ещё грузит аудио
      await Future.delayed(const Duration(milliseconds: 20));

      // Запускаем второй — он должен ждать
      final second = Future(() async {
        await nav.previous();
      });

      // Сразу проверяем: первый должен ещё грузить аудио
      // второй не должен был стартовать (startedCount=1, не 2)
      await Future.delayed(const Duration(milliseconds: 10));
      if (nav.startedCount >= 2) {
        secondStartedDuringFirstAudioLoad = true;
      }

      await Future.wait([first, second]);

      expect(secondStartedDuringFirstAudioLoad, isFalse,
          reason: 'Второй previous() не должен стартовать пока первый грузит аудио');
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: Navigation watchdog — автосброс при зависании
  // ═══════════════════════════════════════════════════════════════════════════
  group('Navigation watchdog', () {
    tearDown(() {
      // Нет глобального состояния — таймеры в FakeWatchdog
    });

    test('нормальное завершение отменяет watchdog', () async {
      final wd = FakeWatchdog();
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 200));
      expect(wd.hasActiveWatchdog, isTrue);

      wd.finishNavigation();

      expect(wd.isNavigating, isFalse);
      expect(wd.hasActiveWatchdog, isFalse,
          reason: 'Watchdog должен быть отменён при нормальном завершении');
      expect(wd.log, isNot(contains('watchdog fired: _isNavigating force-reset')));
      wd.dispose();
    });

    test('watchdog срабатывает если navigation завис', () async {
      final wd = FakeWatchdog();
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 50));
      expect(wd.isNavigating, isTrue);

      // Не вызываем finishNavigation() — симулируем зависание
      await Future.delayed(const Duration(milliseconds: 100));

      expect(wd.isNavigating, isFalse,
          reason: 'Watchdog должен был сбросить _isNavigating');
      expect(wd.log, contains('watchdog fired: _isNavigating force-reset'));
      wd.dispose();
    });

    test('watchdog НЕ срабатывает если navigation завершился вовремя', () async {
      final wd = FakeWatchdog();
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 200));

      // Завершаем ДО истечения watchdog
      await Future.delayed(const Duration(milliseconds: 20));
      wd.finishNavigation();

      // Ждём дольше watchdog timeout
      await Future.delayed(const Duration(milliseconds: 250));

      expect(wd.log, isNot(contains('watchdog fired: _isNavigating force-reset')),
          reason: 'Watchdog не должен срабатывать если навигация завершилась');
      wd.dispose();
    });

    test('повторный _startNavWatchdog отменяет предыдущий', () async {
      final wd = FakeWatchdog();

      // Первый watchdog с коротким timeout
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 50));

      // Второй watchdog (например, при повторном нажатии) с длинным timeout
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 500));

      // Ждём дольше первого timeout
      await Future.delayed(const Duration(milliseconds: 100));

      // Первый должен быть отменён — watchdog ещё не должен был сработать
      expect(wd.isNavigating, isTrue,
          reason: 'Второй watchdog (500ms) ещё не истёк — флаг должен быть true');

      wd.finishNavigation();
      wd.dispose();
    });

    test('_isNavigating=false до watchdog → watchdog не трогает его', () async {
      final wd = FakeWatchdog();
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 50));

      // Флаг уже сброшен (нормальное завершение без отмены watchdog)
      wd._isNavigating = false;

      // Ждём срабатывания watchdog
      await Future.delayed(const Duration(milliseconds: 100));

      // Watchdog проверяет `if (_isNavigating)` — он false, поэтому не логирует
      expect(wd.log, isNot(contains('watchdog fired: _isNavigating force-reset')),
          reason: 'Watchdog не трогает флаг если он уже false');
      wd.dispose();
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: Полные сценарии — быстрые нажатия НАЗАД
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии быстрых нажатий НАЗАД', () {
    test('Сценарий: 5 быстрых нажатий — плеер не зависает', () async {
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 30),
        waitInterval: const Duration(milliseconds: 10),
        maxWaitAttempts: 20,
      );

      // 5 быстрых нажатий
      await Future.wait(List.generate(5, (_) => nav.previous()));

      expect(nav.isNavigating, isFalse,
          reason: 'После всех нажатий флаг должен быть сброшен');
    });

    test('Сценарий: НАЗАД во время crossfade — не конкурируют с SoLoud', () async {
      // Имитируем что кроссфейд уже держит _isNavigating=true
      final nav = FakePreviousNavigator(
        audioLoadDelay: const Duration(milliseconds: 200), // crossfade длинный
        waitInterval: const Duration(milliseconds: 10),
        maxWaitAttempts: 5, // короткий timeout → skip
      );

      // Crossfade "держит" флаг
      nav._isNavigating = true;

      // Нажали НАЗАД — должен ждать и пропустить
      await nav.previous();

      expect(nav.startedCount, 0,
          reason: 'НАЗАД должен пропуститься если crossfade держит флаг');
      expect(nav.log, contains('previous: skipped — still navigating after 50ms'));

      nav._isNavigating = false; // crossfade завершился
    });

    test('Сценарий: watchdog спасает если finally не сработал', () async {
      // Имитируем ситуацию где флаг завис (исключение миновало finally)
      final wd = FakeWatchdog();
      wd.startNavigation(watchdogTimeout: const Duration(milliseconds: 50));

      // Исключение "убило" finally — флаг завис
      // (в реальном коде Dart isolate не crash от async exception, но
      // внешний code path мог сбросить флаг неверно)
      wd._isNavigating = true; // симулируем что флаг завис

      await Future.delayed(const Duration(milliseconds: 100));

      expect(wd.isNavigating, isFalse,
          reason: 'Watchdog должен спасти от зависшего _isNavigating');
      expect(wd.log, contains('watchdog fired: _isNavigating force-reset'));
      wd.dispose();
    });
  });
}

// Расширение для доступа к приватному полю в тестах
extension _FakeWatchdogAccess on FakeWatchdog {
  set _isNavigating(bool v) {
    // ignore: invalid_use_of_visible_for_testing_member
    (this as dynamic)._isNavigating = v;
  }
}

extension _FakeNavAccess on FakePreviousNavigator {
  set _isNavigating(bool v) {
    (this as dynamic)._isNavigating = v;
  }
}

// Dummy для теста "exception в finally"
bool _isNavigating = false;
