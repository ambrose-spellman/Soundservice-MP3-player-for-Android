import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// FakeMegaPlaylistUpdater
//
// Копирует логику _updateMegaPlaylist() из ScheduleService:
//  - мьютекс _isUpdatingMegaPlaylist: параллельные вызовы пропускаются
//  - finally всегда сбрасывает флаг, даже при исключении
// ─────────────────────────────────────────────────────────────────────────────
class FakeMegaPlaylistUpdater {
  bool isOnlineFlag = true;   // публичный, чтобы handler мог менять
  bool _isUpdatingMegaPlaylist = false;

  final List<String> log = [];
  int updateStartedCount = 0;   // сколько раз обновление реально началось
  int updateCompletedCount = 0; // сколько раз завершилось успешно

  // Сколько времени занимает одно обновление (имитирует API + перестройку)
  final Duration updateDuration;

  // Если true — выбрасывает исключение внутри обновления
  bool throwDuringUpdate = false;

  FakeMegaPlaylistUpdater({this.updateDuration = Duration.zero});

  bool get isUpdating => _isUpdatingMegaPlaylist;

  Future<void> updateMegaPlaylist() async {
    // Точная копия условий из schedule_service.dart
    if (!isOnlineFlag) {
      log.add('updateMegaPlaylist skipped — offline');
      return;
    }
    if (_isUpdatingMegaPlaylist) {
      log.add('updateMegaPlaylist skipped — already updating');
      return;
    }

    _isUpdatingMegaPlaylist = true;
    updateStartedCount++;
    log.add('updateMegaPlaylist START ($updateStartedCount)');

    try {
      await Future.delayed(updateDuration);
      if (throwDuringUpdate) {
        throw Exception('Simulated API error during update');
      }
      updateCompletedCount++;
      log.add('updateMegaPlaylist DONE ($updateCompletedCount)');
    } finally {
      _isUpdatingMegaPlaylist = false;
      log.add('updateMegaPlaylist mutex released');
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// FakeConnectivityHandler
//
// Копирует логику onConnectivityChanged из ScheduleService:
//  - дебаунс: при быстрых сменах состояния — обрабатывается только финальное
//  - отменяет предыдущий таймер при новом событии
// ─────────────────────────────────────────────────────────────────────────────
class FakeConnectivityHandler {
  bool _isOnline = true;
  // Публичный сеттер для инициализации состояния в тестах
  set _isOnlineState(bool v) => _isOnline = v;
  Timer? _debounceTimer;
  final Duration debounceDelay;

  final List<String> log = [];
  int handledEventCount = 0;       // сколько раз реально обработалось
  int receivedEventCount = 0;      // сколько раз пришло событие

  // Коллбек при обработке события (аналог тела onConnectivityChanged)
  void Function(bool isOnline, bool wasOnline)? onHandled;

  FakeConnectivityHandler({
    this.debounceDelay = const Duration(seconds: 2),
  });

  bool get isOnline => _isOnline;
  bool get hasPendingDebounce => _debounceTimer?.isActive ?? false;

  // Симулирует приход события connectivity (как results от Connectivity().onConnectivityChanged)
  void receiveEvent(bool nowOnline) {
    receivedEventCount++;
    log.add('connectivity event received: ${nowOnline ? "online" : "offline"} (total=$receivedEventCount)');

    // Дебаунс — точная копия из schedule_service.dart
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDelay, () {
      final wasOnline = _isOnline;
      _isOnline = nowOnline;
      handledEventCount++;
      log.add('connectivity handled: wasOnline=$wasOnline, isOnline=$_isOnline (handled=$handledEventCount)');
      onHandled?.call(_isOnline, wasOnline);
    });
  }

  void dispose() {
    _debounceTimer?.cancel();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Мьютекс _isUpdatingMegaPlaylist
  // ═══════════════════════════════════════════════════════════════════════════
  group('_updateMegaPlaylist мьютекс', () {
    test('одиночный вызов выполняется нормально', () async {
      final updater = FakeMegaPlaylistUpdater();

      await updater.updateMegaPlaylist();

      expect(updater.updateStartedCount, 1);
      expect(updater.updateCompletedCount, 1);
      expect(updater.isUpdating, isFalse, reason: 'finally должен освободить мьютекс');
    });

    test('параллельный вызов пропускается пока первый выполняется', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 80),
      );

      // Запускаем два вызова параллельно
      await Future.wait([
        updater.updateMegaPlaylist(),
        updater.updateMegaPlaylist(),
      ]);

      expect(updater.updateStartedCount, 1,
          reason: 'Второй вызов должен быть пропущен мьютексом');
      expect(updater.log, contains('updateMegaPlaylist skipped — already updating'));
    });

    test('5 параллельных вызовов — только 1 реально выполняется', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 30),
      );

      await Future.wait(List.generate(5, (_) => updater.updateMegaPlaylist()));

      expect(updater.updateStartedCount, 1,
          reason: 'Только первый вызов стартует, остальные 4 пропускаются');
      expect(updater.updateCompletedCount, 1);
    });

    test('после завершения первого — следующий вызов проходит', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 20),
      );

      // Первый вызов
      await updater.updateMegaPlaylist();
      expect(updater.updateStartedCount, 1);

      // Второй вызов — должен пройти, мьютекс уже освобождён
      await updater.updateMegaPlaylist();
      expect(updater.updateStartedCount, 2,
          reason: 'После завершения первого мьютекс свободен');
      expect(updater.updateCompletedCount, 2);
    });

    test('мьютекс освобождается даже при исключении (finally)', () async {
      final updater = FakeMegaPlaylistUpdater();
      updater.throwDuringUpdate = true;

      try {
        await updater.updateMegaPlaylist();
      } catch (_) {}

      expect(updater.isUpdating, isFalse,
          reason: 'finally должен сбросить мьютекс даже при исключении');
      expect(updater.log, contains('updateMegaPlaylist mutex released'));

      // Следующий вызов должен пройти
      updater.throwDuringUpdate = false;
      await updater.updateMegaPlaylist();
      expect(updater.updateCompletedCount, 1,
          reason: 'После исключения следующий вызов должен работать');
    });

    test('в офлайне не запускается (независимо от мьютекса)', () async {
      final updater = FakeMegaPlaylistUpdater();
      updater.isOnlineFlag = false;

      await updater.updateMegaPlaylist();

      expect(updater.updateStartedCount, 0);
      expect(updater.log, contains('updateMegaPlaylist skipped — offline'));
    });

    test('мьютекс не мешает обновлению после восстановления онлайна', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 20),
      );

      // Офлайн — пропускается
      updater.isOnlineFlag = false;
      await updater.updateMegaPlaylist();
      expect(updater.updateStartedCount, 0);

      // Онлайн — должен выполниться
      updater.isOnlineFlag = true;
      await updater.updateMegaPlaylist();
      expect(updater.updateStartedCount, 1);
      expect(updater.isUpdating, isFalse);
    });

    test('имитация флапа: 10 вызовов подряд — только первый реальный', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 50),
      );

      // Флап: 10 быстрых вызовов (как при частых online/offline событиях)
      await Future.wait(List.generate(10, (_) => updater.updateMegaPlaylist()));

      final skippedCount = updater.log
          .where((l) => l.contains('skipped — already updating'))
          .length;

      expect(updater.updateStartedCount, 1);
      expect(skippedCount, 9, reason: '9 вызовов из 10 должны быть пропущены');
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: Дебаунс connectivity
  // ═══════════════════════════════════════════════════════════════════════════
  group('Дебаунс connectivity', () {
    test('одиночное событие обрабатывается после задержки', () async {
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 50),
      );

      handler.receiveEvent(false); // offline
      expect(handler.handledEventCount, 0, reason: 'Ещё не обработано — в дебаунсе');

      await Future.delayed(const Duration(milliseconds: 100));
      expect(handler.handledEventCount, 1, reason: 'После задержки обработано');
      expect(handler.isOnline, isFalse);
      handler.dispose();
    });

    test('быстрые события — обрабатывается только последнее', () async {
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 50),
      );

      // 5 событий за 20мс (флап)
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(false); // последнее: offline

      expect(handler.receivedEventCount, 5);
      expect(handler.handledEventCount, 0, reason: 'Дебаунс ещё не истёк');

      await Future.delayed(const Duration(milliseconds: 100));

      expect(handler.handledEventCount, 1, reason: 'Только одно обработано');
      expect(handler.isOnline, isFalse,
          reason: 'Должно применяться последнее событие (offline)');
      handler.dispose();
    });

    test('флап online→offline→online — итог online, одна обработка', () async {
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 50),
      );

      handler.receiveEvent(false); // offline
      await Future.delayed(const Duration(milliseconds: 10));
      handler.receiveEvent(true);  // online (финальное)

      await Future.delayed(const Duration(milliseconds: 100));

      expect(handler.handledEventCount, 1);
      expect(handler.isOnline, isTrue,
          reason: 'Итог: online (последнее событие)');
      handler.dispose();
    });

    test('каждое новое событие сбрасывает таймер', () async {
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 100),
      );

      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 80)); // почти истёк
      handler.receiveEvent(true); // сброс таймера
      expect(handler.handledEventCount, 0,
          reason: 'Таймер сброшен — ещё не обработано');

      await Future.delayed(const Duration(milliseconds: 150)); // ждём новый таймер
      expect(handler.handledEventCount, 1);
      expect(handler.isOnline, isTrue);
      handler.dispose();
    });

    test('dispose отменяет pending таймер', () async {
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 100),
      );

      handler.receiveEvent(false);
      expect(handler.hasPendingDebounce, isTrue);

      handler.dispose();
      expect(handler.hasPendingDebounce, isFalse,
          reason: 'dispose должен отменить таймер');

      // Ждём дольше дебаунса — обработчик не должен сработать
      await Future.delayed(const Duration(milliseconds: 200));
      expect(handler.handledEventCount, 0,
          reason: 'После dispose обработчик не должен срабатывать');
    });

    test('без дебаунса 10 событий дали бы 10 обработок — с дебаунсом только 1', () async {
      int callsWithoutDebounce = 0;
      int callsWithDebounce = 0;

      // Без дебаунса
      for (int i = 0; i < 10; i++) {
        callsWithoutDebounce++;
      }

      // С дебаунсом
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 50),
      );
      handler.onHandled = (_, __) => callsWithDebounce++;

      for (int i = 0; i < 10; i++) {
        handler.receiveEvent(i % 2 == 0);
        await Future.delayed(const Duration(milliseconds: 5));
      }

      await Future.delayed(const Duration(milliseconds: 100));

      expect(callsWithoutDebounce, 10);
      expect(callsWithDebounce, 1,
          reason: 'Дебаунс сводит 10 событий к 1 обработке');
      handler.dispose();
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: Совместная работа — дебаунс + мьютекс
  // ═══════════════════════════════════════════════════════════════════════════
  group('Дебаунс + мьютекс совместно', () {
    test('флап интернета: дебаунс фильтрует события, мьютекс защищает обновление', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 30),
      );
      // Начинаем в offline-состоянии (соединение уже пропало)
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 50),
      );
      handler._isOnlineState = false;
      updater.isOnlineFlag = false;

      // При стабилизации события запускаем updateMegaPlaylist
      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) {
          updater.updateMegaPlaylist(); // unawaited, как в реальном коде
        }
      };

      // Флап: соединение пытается восстановиться (offline→online чередование),
      // финальное — online (reconnect состоялся)
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 5));
      handler.receiveEvent(true); // финальное: online

      // Ждём дебаунс (50ms) + завершения обновления (30ms) + запас
      await Future.delayed(const Duration(milliseconds: 200));

      expect(handler.handledEventCount, 1,
          reason: 'Дебаунс: 5 событий → 1 обработка');
      expect(updater.updateStartedCount, 1,
          reason: 'Мьютекс: 1 обработка → 1 обновление');
      expect(updater.isUpdating, isFalse,
          reason: 'Мьютекс освобождён после завершения');

      handler.dispose();
    });

    test('два стабильных reconnect → два последовательных обновления', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 20),
      );
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 30),
      );

      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) {
          updater.updateMegaPlaylist();
        }
      };

      // Первый reconnect (стабильный — ждём дольше дебаунса)
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 50));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 80)); // дебаунс + обновление

      expect(updater.updateStartedCount, 1);
      expect(updater.updateCompletedCount, 1);

      // Второй reconnect
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 50));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 80));

      expect(updater.updateStartedCount, 2,
          reason: 'Второй reconnect тоже запускает обновление');
      expect(updater.updateCompletedCount, 2);
      expect(updater.isUpdating, isFalse);

      handler.dispose();
    });

    test('офлайн событие после онлайн не запускает updateMegaPlaylist', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 20),
      );
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 30),
      );

      int onlineEvents = 0;
      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) {
          onlineEvents++;
          updater.updateMegaPlaylist();
        }
        // offline: updateMegaPlaylist НЕ вызывается
      };

      // Только offline событие
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 100));

      expect(onlineEvents, 0,
          reason: 'offline не должен запускать updateMegaPlaylist');
      expect(updater.updateStartedCount, 0);

      handler.dispose();
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: Сценарии реального плапа
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии нестабильного интернета', () {
    test('Сценарий: WiFi моргает 5 раз — плеер получает 1 перестройку', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 40),
      );
      // Начинаем в offline: было соединение, затем пропало
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 60),
      );
      handler._isOnlineState = false;
      updater.isOnlineFlag = false;

      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) {
          updater.updateMegaPlaylist();
        }
      };

      // 4 пары online/offline за ~32мс + финальное online
      for (int i = 0; i < 4; i++) {
        handler.receiveEvent(true);
        await Future.delayed(const Duration(milliseconds: 4));
        handler.receiveEvent(false);
        await Future.delayed(const Duration(milliseconds: 4));
      }
      handler.receiveEvent(true); // финальное: reconnect состоялся

      await Future.delayed(const Duration(milliseconds: 200));

      expect(handler.handledEventCount, 1);
      expect(updater.updateStartedCount, 1);
      expect(updater.isUpdating, isFalse);
      handler.dispose();
    });

    test('Сценарий: медленный 4G — единичные reconnect работают нормально', () async {
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 20),
      );
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 30),
      );

      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) updater.updateMegaPlaylist();
      };

      // Один нормальный reconnect (без флапа)
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 100));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 100));

      expect(updater.updateStartedCount, 1);
      expect(updater.updateCompletedCount, 1);
      handler.dispose();
    });

    test('Сценарий: updateMegaPlaylist завис при флапе → мьютекс блокирует параллельный', () async {
      // updateDuration длинный — обновление длится 300ms, чтобы второй reconnect
      // попал в окно пока первое ещё идёт
      final updater = FakeMegaPlaylistUpdater(
        updateDuration: const Duration(milliseconds: 300),
      );
      final handler = FakeConnectivityHandler(
        debounceDelay: const Duration(milliseconds: 30),
      );

      handler.onHandled = (isOnline, wasOnline) {
        updater.isOnlineFlag = isOnline;
        if (isOnline && !wasOnline) updater.updateMegaPlaylist();
      };

      // Первый reconnect — запускает долгое обновление
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 50));
      handler.receiveEvent(true); // стабилизировалось
      await Future.delayed(const Duration(milliseconds: 60)); // дебаунс 30ms истёк, обновление началось

      // Первое обновление ещё идёт (оно 300ms)
      expect(updater.updateStartedCount, 1);
      expect(updater.isUpdating, isTrue, reason: 'Первое обновление ещё идёт (300ms)');

      // Второй reconnect — приходит пока первое ещё работает
      handler.receiveEvent(false);
      await Future.delayed(const Duration(milliseconds: 50));
      handler.receiveEvent(true);
      await Future.delayed(const Duration(milliseconds: 60)); // дебаунс истёк → пытается запустить второе

      // Мьютекс заблокировал второй вызов
      expect(updater.updateStartedCount, 1,
          reason: 'Мьютекс: второй reconnect не запустил параллельное обновление');
      expect(updater.log, contains('updateMegaPlaylist skipped — already updating'));

      handler.dispose();
    });
  });
}

