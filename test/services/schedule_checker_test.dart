import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/schedule_checker.dart';

// ─────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────

/// Создаёт плейлист с минимальными параметрами.
Playlist makePlaylist({
  int id = 1,
  String name = 'Test',
  String startTime = '08:00',
  String endTime = '18:00',
  List<int>? days, // Mon=0..Sun=6; по умолчанию все дни
  String startDate = '01.01.2020',
  String endDate = '31.12.2099',
}) {
  return Playlist(
    id: id,
    name: name,
    startTime: startTime,
    endTime: endTime,
    days: days ?? [0, 1, 2, 3, 4, 5, 6],
    startDate: startDate,
    endDate: endDate,
    tracks: const [],
  );
}

/// Понедельник 16.03.2026, Dart weekday=1, API day=0
DateTime monday(int hour, int min) => DateTime(2026, 3, 16, hour, min);

/// Вторник 17.03.2026, Dart weekday=2, API day=1
DateTime tuesday(int hour, int min) => DateTime(2026, 3, 17, hour, min);

/// Среда 18.03.2026, Dart weekday=3, API day=2
DateTime wednesday(int hour, int min) => DateTime(2026, 3, 18, hour, min);

void main() {
  // ═══════════════════════════════════════════
  // GROUP 1: getActivePlaylists
  // ═══════════════════════════════════════════
  group('ScheduleChecker.getActivePlaylists', () {
    test('пустой список → пустой результат', () {
      expect(ScheduleChecker.getActivePlaylists([], monday(12, 0)), isEmpty);
    });

    test('один активный плейлист', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      final result = ScheduleChecker.getActivePlaylists([p], monday(12, 0));
      expect(result, [p]);
    });

    test('неактивный плейлист не попадает в результат', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      expect(ScheduleChecker.getActivePlaylists([p], monday(20, 0)), isEmpty);
    });

    test('несколько плейлистов — возвращаются только активные', () {
      final morning = makePlaylist(id: 1, name: 'Morning', startTime: '06:00', endTime: '12:00');
      final evening = makePlaylist(id: 2, name: 'Evening', startTime: '18:00', endTime: '22:00');
      final all = makePlaylist(id: 3, name: 'All Day', startTime: '00:00', endTime: '23:59');

      final result = ScheduleChecker.getActivePlaylists(
        [morning, evening, all],
        monday(10, 0),
      );
      expect(result.map((p) => p.id), containsAll([1, 3]));
      expect(result.map((p) => p.id), isNot(contains(2)));
    });

    test('фильтрует по дню недели', () {
      final monOnly = makePlaylist(days: [0]); // только понедельник
      final tueOnly = makePlaylist(id: 2, days: [1]); // только вторник

      expect(ScheduleChecker.getActivePlaylists([monOnly, tueOnly], monday(12, 0)).length, 1);
      expect(ScheduleChecker.getActivePlaylists([monOnly, tueOnly], monday(12, 0)).first.id, 1);
      expect(ScheduleChecker.getActivePlaylists([monOnly, tueOnly], tuesday(12, 0)).first.id, 2);
    });

    test('полночь-переход: 22:00–02:00, время 01:00 вторника → активен', () {
      // Расписание стартует понедельник вечером и уходит в вторник ночью
      final p = makePlaylist(startTime: '22:00', endTime: '02:00', days: [0]); // Mon=0
      // 01:00 вторника — послеполуночная часть понедельника, weekday=Tuesday(2)-1=1
      // Но dateToCheck = вчера = понедельник (weekday=0) → должно быть активно
      expect(ScheduleChecker.getActivePlaylists([p], tuesday(1, 0)), [p]);
    });

    test('полночь-переход: 22:00–02:00, время 21:00 понедельника → неактивен', () {
      final p = makePlaylist(startTime: '22:00', endTime: '02:00', days: [0]);
      expect(ScheduleChecker.getActivePlaylists([p], monday(21, 0)), isEmpty);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 2: getActivePlaylist
  // ═══════════════════════════════════════════
  group('ScheduleChecker.getActivePlaylist', () {
    test('возвращает null если нет активных', () {
      final p = makePlaylist(startTime: '08:00', endTime: '10:00');
      expect(ScheduleChecker.getActivePlaylist([p], monday(20, 0)), isNull);
    });

    test('возвращает первый активный из списка', () {
      final p1 = makePlaylist(id: 1, startTime: '08:00', endTime: '18:00');
      final p2 = makePlaylist(id: 2, startTime: '08:00', endTime: '18:00');
      final result = ScheduleChecker.getActivePlaylist([p1, p2], monday(12, 0));
      expect(result?.id, 1); // первый в списке
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 3: hasActivePlaylists
  // ═══════════════════════════════════════════
  group('ScheduleChecker.hasActivePlaylists', () {
    test('true если есть хоть один активный', () {
      final p = makePlaylist();
      expect(ScheduleChecker.hasActivePlaylists([p], monday(12, 0)), isTrue);
    });

    test('false если нет активных', () {
      final p = makePlaylist(startTime: '08:00', endTime: '10:00');
      expect(ScheduleChecker.hasActivePlaylists([p], monday(20, 0)), isFalse);
    });

    test('false для пустого списка', () {
      expect(ScheduleChecker.hasActivePlaylists([], monday(12, 0)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 4: getNextPlaylist
  // ═══════════════════════════════════════════
  group('ScheduleChecker.getNextPlaylist', () {
    test('null для пустого списка', () {
      expect(ScheduleChecker.getNextPlaylist([], monday(12, 0)), isNull);
    });

    test('возвращает плейлист с ближайшим startTime после текущего', () {
      final morning = makePlaylist(id: 1, startTime: '08:00', endTime: '12:00');
      final evening = makePlaylist(id: 2, startTime: '18:00', endTime: '22:00');

      // Сейчас 10:00 — следующий старт 18:00
      final next = ScheduleChecker.getNextPlaylist([morning, evening], monday(10, 0));
      expect(next?.id, 2);
    });

    test('если нет плейлистов после текущего времени — возвращает первый', () {
      final morning = makePlaylist(id: 1, startTime: '06:00', endTime: '12:00');
      final lunch = makePlaylist(id: 2, startTime: '12:00', endTime: '14:00');

      // Сейчас 23:00 — ничего не начинается, возвращаем первый (06:00 — завтра)
      final next = ScheduleChecker.getNextPlaylist([morning, lunch], monday(23, 0));
      expect(next?.id, 1);
    });

    test('порядок в списке не влияет — сортирует по startTime', () {
      final late = makePlaylist(id: 1, startTime: '20:00', endTime: '22:00');
      final early = makePlaylist(id: 2, startTime: '06:00', endTime: '08:00');

      // Сейчас 10:00 → следующий 20:00 (id=1)
      final next = ScheduleChecker.getNextPlaylist([late, early], monday(10, 0));
      expect(next?.id, 1);
    });

    test('один плейлист — всегда возвращает его', () {
      final p = makePlaylist(startTime: '09:00', endTime: '17:00');
      expect(ScheduleChecker.getNextPlaylist([p], monday(20, 0)), p);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 5: граничные кейсы / регрессия
  // ═══════════════════════════════════════════
  group('ScheduleChecker — граничные кейсы', () {
    test('Чайхана-регрессия: days=[1,4] = Вт+Пт', () {
      final p = makePlaylist(
        startTime: '10:00',
        endTime: '20:00',
        days: [1, 4], // Tue=1, Fri=4
      );
      // Вторник 17.03.2026 (weekday=2, API=1) → активен
      expect(ScheduleChecker.hasActivePlaylists([p], tuesday(15, 0)), isTrue);
      // Среда → неактивен
      expect(ScheduleChecker.hasActivePlaylists([p], wednesday(15, 0)), isFalse);
    });

    test('несколько плейлистов из разных сегментов дня', () {
      final segments = [
        makePlaylist(id: 1, name: 'Night', startTime: '00:00', endTime: '06:00'),
        makePlaylist(id: 2, name: 'Morning', startTime: '06:00', endTime: '12:00'),
        makePlaylist(id: 3, name: 'Afternoon', startTime: '12:00', endTime: '18:00'),
        makePlaylist(id: 4, name: 'Evening', startTime: '18:00', endTime: '24:00'),
      ];

      expect(ScheduleChecker.getActivePlaylists(segments, monday(3, 0)).map((p) => p.id), [1]);
      expect(ScheduleChecker.getActivePlaylists(segments, monday(9, 0)).map((p) => p.id), [2]);
      expect(ScheduleChecker.getActivePlaylists(segments, monday(15, 0)).map((p) => p.id), [3]);
      expect(ScheduleChecker.getActivePlaylists(segments, monday(20, 0)).map((p) => p.id), [4]);
    });

    test('плейлист с истёкшей датой не активен', () {
      final p = makePlaylist(
        startTime: '08:00',
        endTime: '18:00',
        startDate: '01.01.2020',
        endDate: '15.03.2026', // вторник 16.03 уже после
      );
      expect(ScheduleChecker.hasActivePlaylists([p], monday(12, 0)), isFalse);
    });

    test('плейлист активен включительно в последний день (23:59)', () {
      final p = makePlaylist(
        startTime: '00:00',
        endTime: '23:59',
        startDate: '01.01.2020',
        endDate: '17.03.2026', // вторник — последний день
      );
      expect(ScheduleChecker.hasActivePlaylists([p], tuesday(23, 58)), isTrue);
    });
  });
}
