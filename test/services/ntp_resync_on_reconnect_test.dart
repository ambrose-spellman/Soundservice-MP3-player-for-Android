// Tests for NTP re-sync on internet reconnect (2026-05-19).
//
// Сценарий от клиента:
//   После включения ПК системное время отставало на 2 часа.
//   Приложение запустилось, вычислило _serverTimeDelta = +2ч (компенсация).
//   Windows NTP синхронизировал системное время через несколько секунд
//   после появления интернета: системное время прыгнуло +2ч.
//   Теперь getNowSynced() = реальное_время + 2ч = неверное время.
//   Плеер решил что активных плейлистов нет → ЗАМОРОЗКА.
//
// Два фикса:
//   Fix A — _resyncNtpAndCheckSchedule() при восстановлении интернета:
//            сразу + повторно через 15 сек (ловит "поздний" Windows NTP).
//            Если дельта изменилась > 30 сек → пересчёт расписания.
//
//   Fix B — getNowSynced() всегда использует актуальный _serverTimeDelta:
//            после пересинхронизации следующий вызов getNowSynced() уже
//            возвращает правильное время без каких-либо дополнительных действий.

import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Replica: getNowSynced() + syncNtpTime() логика
// ─────────────────────────────────────────────────────────────────────────────

class FakeTimeService {
  Duration? serverTimeDelta;
  bool isDisposed = false;

  // Счётчики вызовов для верификации
  int ntpSyncCount = 0;
  int scheduleRecheckCount = 0;
  final List<String> log = [];

  // Симулируем "правильное" NTP время (смещение от системного)
  Duration? _ntpTruth; // что реально вернул бы NTP сервер

  void setNtpTruth(Duration delta) => _ntpTruth = delta;

  // Replica syncNtpTime()
  Future<void> syncNtpTime() async {
    ntpSyncCount++;
    if (_ntpTruth != null) {
      serverTimeDelta = _ntpTruth;
      log.add('ntp_synced:${_ntpTruth!.inSeconds}s');
    } else {
      serverTimeDelta = null;
      log.add('ntp_failed');
    }
  }

  // Replica _resyncNtpAndCheckSchedule()
  Future<void> resyncNtpAndCheckSchedule() async {
    if (isDisposed) return;
    final oldDelta = serverTimeDelta;
    await syncNtpTime();
    final newDelta = serverTimeDelta;
    if (newDelta == null) return;

    final oldMs = oldDelta?.inMilliseconds ?? 0;
    final newMs = newDelta.inMilliseconds;
    final driftMs = (newMs - oldMs).abs();

    if (driftMs > 30000) {
      scheduleRecheckCount++;
      log.add('schedule_rechecked:drift=${driftMs ~/ 1000}s');
    } else {
      log.add('no_recheck:drift=${driftMs}ms');
    }
  }

  // Replica getNowSynced()
  DateTime getNowSynced(DateTime systemNow) {
    if (serverTimeDelta == null) {
      // Fallback: используем системное время как есть
      return systemNow;
    }
    return systemNow.add(serverTimeDelta!);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Replica: расписание плейлиста и проверка активности
// ─────────────────────────────────────────────────────────────────────────────

class FakePlaylist {
  final String name;
  final int startHour;
  final int endHour; // exclusive

  const FakePlaylist(this.name, {required this.startHour, required this.endHour});

  bool isActiveAt(DateTime time) =>
      time.hour >= startHour && time.hour < endHour;
}

// ─────────────────────────────────────────────────────────────────────────────
// ТЕСТЫ
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── Fix B: getNowSynced() корректность ────────────────────────────────────

  group('getNowSynced() — корректность с разными дельтами', () {
    test('без синхронизации возвращает системное время (fallback)', () {
      final svc = FakeTimeService(); // serverTimeDelta = null
      final systemTime = DateTime(2026, 1, 1, 10, 0); // система показывает 10:00

      final result = svc.getNowSynced(systemTime);

      expect(result, equals(systemTime));
    });

    test('с дельтой +2ч компенсирует отставание системного времени', () {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2);
      final systemTime = DateTime(2026, 1, 1, 10, 0); // система показывает 10:00

      final result = svc.getNowSynced(systemTime);

      // Ожидаем: 10:00 + 2ч = 12:00 (правильное время)
      expect(result.hour, 12);
    });

    test('после прыжка системного времени дельта становится неверной', () {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2); // дельта вычислена для "системное=10, реальное=12"

      // Windows NTP исправил системное время: теперь система показывает 12:00
      final systemTimeAfterNtpJump = DateTime(2026, 1, 1, 12, 0);

      final result = svc.getNowSynced(systemTimeAfterNtpJump);

      // БАГ: 12:00 + 2ч = 14:00 — неверно, должно быть 12:00
      expect(result.hour, 14,
          reason: 'Воспроизводим баг: устаревшая дельта даёт неверное время');
    });

    test('после resync дельта обнуляется и время становится правильным', () {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2); // старая неверная дельта

      // Симулируем: NTP сервер говорит "дельта = 0" (система уже синхронизирована)
      svc.setNtpTruth(Duration.zero);

      // После resync
      svc.syncNtpTime(); // дельта обновляется до 0

      final systemTimeAfterNtpJump = DateTime(2026, 1, 1, 12, 0);
      final result = svc.getNowSynced(systemTimeAfterNtpJump);

      // ФИКС: 12:00 + 0 = 12:00 — верно
      expect(result.hour, 12,
          reason: 'После resync время правильное');
    });
  });

  // ── Fix A: _resyncNtpAndCheckSchedule() логика ────────────────────────────

  group('_resyncNtpAndCheckSchedule() — триггер пересчёта расписания', () {
    test('дрейф > 30 сек → расписание пересчитывается', () async {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2); // старая дельта
      svc.setNtpTruth(Duration.zero); // NTP говорит: дельта = 0 (дрейф = 2ч >> 30 сек)

      await svc.resyncNtpAndCheckSchedule();

      expect(svc.scheduleRecheckCount, 1);
      expect(svc.log, anyElement(contains('schedule_rechecked')));
    });

    test('дрейф < 30 сек → расписание НЕ пересчитывается (незначительное изменение)', () async {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(seconds: 5); // была дельта 5с
      svc.setNtpTruth(const Duration(seconds: 10)); // стала 10с — дрейф 5с < 30с

      await svc.resyncNtpAndCheckSchedule();

      expect(svc.scheduleRecheckCount, 0);
      expect(svc.log, anyElement(contains('no_recheck')));
    });

    test('дрейф ровно 31 сек → расписание пересчитывается (граничный случай)', () async {
      final svc = FakeTimeService()
        ..serverTimeDelta = Duration.zero;
      svc.setNtpTruth(const Duration(seconds: 31));

      await svc.resyncNtpAndCheckSchedule();

      expect(svc.scheduleRecheckCount, 1);
    });

    test('первая синхронизация (delta=null) → дрейф считается от 0', () async {
      final svc = FakeTimeService(); // serverTimeDelta = null
      svc.setNtpTruth(const Duration(hours: 2)); // NTP говорит: дельта = 2ч

      await svc.resyncNtpAndCheckSchedule();

      // дрейф = 2ч - 0 = 2ч >> 30 сек → пересчёт
      expect(svc.scheduleRecheckCount, 1);
    });

    test('NTP недоступен (сбой) → расписание не трогается', () async {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2);
      // Не устанавливаем _ntpTruth → syncNtpTime() вернёт null

      await svc.resyncNtpAndCheckSchedule();

      expect(svc.scheduleRecheckCount, 0,
          reason: 'При сбое NTP не трогаем расписание — лучше оставить старое');
    });

    test('isDisposed=true → функция завершается немедленно', () async {
      final svc = FakeTimeService()
        ..isDisposed = true;
      svc.setNtpTruth(const Duration(hours: 3));

      await svc.resyncNtpAndCheckSchedule();

      expect(svc.ntpSyncCount, 0,
          reason: 'После dispose не должны делать сетевые запросы');
    });

    test('повторный вызов через 15 сек ловит "поздний" Windows NTP', () async {
      // Первый вызов: система ещё не синхронизирована Windows NTP
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2);
      svc.setNtpTruth(const Duration(hours: 2)); // первый вызов — ничего не изменилось

      await svc.resyncNtpAndCheckSchedule();
      expect(svc.scheduleRecheckCount, 0, reason: 'Первый вызов — дрейфа нет');

      // Windows NTP сработал — меняем "правду" NTP
      svc.setNtpTruth(Duration.zero);

      // Второй вызов (через 15 сек в реальном коде)
      await svc.resyncNtpAndCheckSchedule();
      expect(svc.scheduleRecheckCount, 1,
          reason: 'Второй вызов поймал коррекцию системного времени');
    });
  });

  // ── Сценарий клиента целиком ──────────────────────────────────────────────

  group('Полный сценарий: ПК загрузился с неверным временем', () {
    test('плейлист заморожен → после resync становится активным', () async {
      // Состояние: система отстаёт на 2ч, плейлист активен 11-13
      // Реальное время 12:00 → плейлист активен (12 < 13)
      // С устаревшей дельтой: getNowSynced = 14:00 → плейлист НЕ активен (14 ≥ 13) → ЗАМОРОЗКА
      final playlist = const FakePlaylist('Electronica', startHour: 11, endHour: 13);

      // Реальное время 12:00, система показывает 10:00, дельта = +2ч
      final systemTime = DateTime(2026, 1, 1, 10, 0);
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2);

      // С правильной дельтой — плеер работает корректно
      expect(playlist.isActiveAt(svc.getNowSynced(systemTime)), isTrue,
          reason: 'С дельтой +2ч плейлист активен: 10+2=12, 11≤12<13');

      // Windows NTP исправляет: система 10→12, но дельта устарела (+2ч)
      final systemTimeAfterNtp = DateTime(2026, 1, 1, 12, 0);
      expect(playlist.isActiveAt(svc.getNowSynced(systemTimeAfterNtp)), isFalse,
          reason: 'БАГ: устаревшая дельта даёт 12+2=14:00, плейлист не активен 14≥13');

      // Resync исправляет дельту
      svc.setNtpTruth(Duration.zero); // после Windows NTP: дрейф = 0
      await svc.resyncNtpAndCheckSchedule();

      // Теперь время правильное
      expect(playlist.isActiveAt(svc.getNowSynced(systemTimeAfterNtp)), isTrue,
          reason: 'ФИКС: после resync 12+0=12, плейлист активен 11≤12<13');
      expect(svc.scheduleRecheckCount, 1,
          reason: 'Расписание пересчиталось из-за дрейфа 2ч');
    });

    test('время отставало, плейлист НЕ должен был играть — после resync тоже не играет', () async {
      // Плейлист активен только 09-11, реальное время 14:00
      final playlist = const FakePlaylist('Morning', startHour: 9, endHour: 11);

      // Система показывает 12:00, дельта = +2ч → getNowSynced = 14:00
      final systemTime = DateTime(2026, 1, 1, 12, 0);
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 2);

      // После Windows NTP: система 12→14, дрейф
      final systemAfter = DateTime(2026, 1, 1, 14, 0);
      svc.setNtpTruth(Duration.zero);
      await svc.resyncNtpAndCheckSchedule();

      // 14:00 — плейлист не активен (9-11)
      expect(playlist.isActiveAt(svc.getNowSynced(systemAfter)), isFalse,
          reason: 'После resync правильно определяем что плейлист не активен');
    });

    test('дрейф отрицательный (система опережала) — тоже ловится', () async {
      // Система показывала 14:00, реальное время 12:00, дельта = -2ч
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: -2);

      // Windows NTP исправил: дельта → 0
      svc.setNtpTruth(Duration.zero);
      await svc.resyncNtpAndCheckSchedule();

      // Дрейф = 2ч >> 30сек → пересчёт
      expect(svc.scheduleRecheckCount, 1);
      expect(svc.log, anyElement(contains('schedule_rechecked:drift=7200s')));
    });
  });

  // ── NTP sync timer: периодическая синхронизация ───────────────────────────

  group('Периодическая NTP синхронизация (каждые 30 мин)', () {
    test('syncNtpTime() обновляет serverTimeDelta', () async {
      final svc = FakeTimeService();
      svc.setNtpTruth(const Duration(minutes: 5));

      await svc.syncNtpTime();

      expect(svc.serverTimeDelta, const Duration(minutes: 5));
      expect(svc.ntpSyncCount, 1);
    });

    test('при сбое NTP serverTimeDelta сбрасывается в null', () async {
      final svc = FakeTimeService()
        ..serverTimeDelta = const Duration(hours: 1);
      // Не устанавливаем ntpTruth → синхронизация "провалится"

      await svc.syncNtpTime();

      expect(svc.serverTimeDelta, isNull,
          reason: 'При недоступном NTP лучше использовать TimezoneService как fallback');
    });

    test('последовательные синхронизации накапливают счётчик', () async {
      final svc = FakeTimeService();
      svc.setNtpTruth(Duration.zero);

      await svc.syncNtpTime();
      await svc.syncNtpTime();
      await svc.syncNtpTime();

      expect(svc.ntpSyncCount, 3);
    });
  });
}
