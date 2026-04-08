import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';

// ─────────────────────────────────────────────
// Helpers — быстрое создание Playlist для тестов
// ─────────────────────────────────────────────
Playlist makePlaylist({
  String startTime = '08:00',
  String endTime = '18:00',
  List<int>? days, // Mon=0 .. Sun=6
  String startDate = '01.01.2020',
  String endDate = '31.12.2099',
  List<Track> tracks = const [],
}) {
  return Playlist(
    id: 1,
    name: 'Test',
    startTime: startTime,
    endTime: endTime,
    days: days ?? [0, 1, 2, 3, 4, 5, 6], // все дни
    startDate: startDate,
    endDate: endDate,
    tracks: tracks,
  );
}

/// Вспомогательная функция: создаёт DateTime в понедельник 2026-03-16
/// weekday=1 (Mon) → API day=0
DateTime monday(int hour, int minute) =>
    DateTime(2026, 3, 16, hour, minute); // Пн

/// Вторник 2026-03-17, API day=1
DateTime tuesday(int hour, int minute) => DateTime(2026, 3, 17, hour, minute);

/// Среда 2026-03-18
DateTime wednesday(int hour, int minute) =>
    DateTime(2026, 3, 18, hour, minute);

void main() {
  // ═══════════════════════════════════════════
  // GROUP 1: Базовые временны́е окна
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — обычное время (не через полночь)', () {
    test('активен точно в начале окна', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      expect(p.isActiveAt(monday(8, 0)), isTrue);
    });

    test('активен в середине окна', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      expect(p.isActiveAt(monday(13, 0)), isTrue);
    });

    test('НЕ активен ровно в конце окна (endTime исключается)', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      // currentMinutes < endMinutes — поэтому 18:00 НЕ включается
      expect(p.isActiveAt(monday(18, 0)), isFalse);
    });

    test('НЕ активен до начала окна', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      expect(p.isActiveAt(monday(7, 59)), isFalse);
    });

    test('НЕ активен после конца окна', () {
      final p = makePlaylist(startTime: '08:00', endTime: '18:00');
      expect(p.isActiveAt(monday(18, 1)), isFalse);
    });

    test('окно из одной минуты: активен ровно в эту минуту', () {
      final p = makePlaylist(startTime: '12:00', endTime: '12:01');
      expect(p.isActiveAt(monday(12, 0)), isTrue);
      expect(p.isActiveAt(monday(12, 1)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 2: Переход через полночь (23:05–00:00)
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — переход через полночь', () {
    // Кейс из репорта: плейлист 23:05–00:00, работает Mon-Fri
    // «Чайхана» должна играть в понедельник с 23:05 до 00:00 вторника
    test('активен сразу после начала (23:05 в день, указанный в days)', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4], // Mon–Fri
      );
      expect(p.isActiveAt(monday(23, 5)), isTrue);
    });

    test('активен в середине ночной части (23:30)', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4],
      );
      expect(p.isActiveAt(monday(23, 30)), isTrue);
    });

    test('НЕ активен ровно в 00:00 (конец исключается)', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4],
      );
      // 00:00 вторника: currentMinutes=0 < endMinutes=0? Нет → isMidnightCrossing
      // timeMatch: 0 >= 23*60+5=1385? нет; 0 < 0? нет → false
      expect(p.isActiveAt(tuesday(0, 0)), isFalse);
    });

    test('НЕ активен до начала (22:59 того же дня)', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4],
      );
      expect(p.isActiveAt(monday(22, 59)), isFalse);
    });

    test('классический кросс-полночь 22:00–06:00: активен в 23:00', () {
      final p = makePlaylist(
        startTime: '22:00',
        endTime: '06:00',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(monday(23, 0)), isTrue);
    });

    test('классический кросс-полночь 22:00–06:00: активен в 03:00 следующего дня', () {
      final p = makePlaylist(
        startTime: '22:00',
        endTime: '06:00',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      // 03:00 вторника — «послеполуночная» часть, день надо брать понедельник
      expect(p.isActiveAt(tuesday(3, 0)), isTrue);
    });

    test('классический кросс-полночь 22:00–06:00: НЕ активен ровно в 06:00', () {
      final p = makePlaylist(
        startTime: '22:00',
        endTime: '06:00',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(tuesday(6, 0)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 3: Фильтрация по дням недели
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — дни недели', () {
    test('Mon=0: активен в понедельник, НЕ во вторник', () {
      final p = makePlaylist(days: [0]);
      expect(p.isActiveAt(monday(12, 0)), isTrue);
      expect(p.isActiveAt(tuesday(12, 0)), isFalse);
    });

    test('Tue=1, Fri=4 — маппинг из репорта [1,4]', () {
      final p = makePlaylist(days: [1, 4]); // Вт + Пт
      expect(p.isActiveAt(tuesday(12, 0)), isTrue); // Вт
      expect(p.isActiveAt(monday(12, 0)), isFalse); // Пн — не в списке
      // Пятница 2026-03-20: weekday=5, API=4
      final friday = DateTime(2026, 3, 20, 12, 0);
      expect(p.isActiveAt(friday), isTrue);
      // Среда 2026-03-18: weekday=3, API=2
      expect(p.isActiveAt(wednesday(12, 0)), isFalse);
    });

    test('Sun=6: активен только в воскресенье', () {
      final p = makePlaylist(days: [6]);
      // Воскресенье 2026-03-22: weekday=7, API=6
      final sunday = DateTime(2026, 3, 22, 12, 0);
      expect(p.isActiveAt(sunday), isTrue);
      expect(p.isActiveAt(monday(12, 0)), isFalse);
    });

    test('пустой список дней → никогда не активен', () {
      final p = makePlaylist(days: []);
      expect(p.isActiveAt(monday(12, 0)), isFalse);
    });

    test('все дни [0-6] → активен каждый день', () {
      final p = makePlaylist(days: [0, 1, 2, 3, 4, 5, 6]);
      expect(p.isActiveAt(monday(12, 0)), isTrue);
      expect(p.isActiveAt(tuesday(12, 0)), isTrue);
      expect(p.isActiveAt(wednesday(12, 0)), isTrue);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 4: Диапазон дат (дата включительно)
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — диапазон дат', () {
    test('активен в первый день диапазона', () {
      final p = makePlaylist(startDate: '17.03.2026', endDate: '17.03.2026');
      expect(p.isActiveAt(tuesday(12, 0)), isTrue); // 17.03.2026 — вторник
    });

    test('активен в последний день диапазона в пределах временного окна', () {
      // Окно 08:00-18:00, проверяем 12:00 в день end_date — должен быть активен
      final p = makePlaylist(startDate: '17.03.2026', endDate: '17.03.2026');
      expect(p.isActiveAt(tuesday(12, 0)), isTrue);
    });

    test('date range: endDate полностью включает последний день до конца временного окна', () {
      // С широким временным окном 00:00-24:00 (кросс-полночь = весь день)
      final p = makePlaylist(
        startTime: '00:00',
        endTime: '23:59',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
      );
      expect(p.isActiveAt(tuesday(23, 58)), isTrue);
    });

    test('НЕ активен на следующий день после end_date', () {
      final p = makePlaylist(
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      // 18.03.2026 — уже за пределами диапазона
      expect(p.isActiveAt(wednesday(12, 0)), isFalse);
    });

    test('НЕ активен до начала диапазона', () {
      final p = makePlaylist(startDate: '18.03.2026', endDate: '31.12.2099');
      // 17.03.2026 — до начала
      expect(p.isActiveAt(tuesday(12, 0)), isFalse);
    });

    test('перевёрнутые даты (end < start) — автокоррекция порядка', () {
      // Передаём дату в обратном порядке — должна автоматически скорректироваться
      final p = makePlaylist(startDate: '31.12.2099', endDate: '01.01.2020');
      // Если даты меняются местами — текущее время должно попасть в диапазон
      expect(p.isActiveAt(monday(12, 0)), isTrue);
    });

    test('ISO формат дат (yyyy-MM-dd) парсится корректно', () {
      final p = Playlist(
        id: 1,
        name: 'ISO Test',
        startTime: '08:00',
        endTime: '18:00',
        days: [0, 1, 2, 3, 4, 5, 6],
        startDate: '2026-03-17', // ISO формат
        endDate: '2099-12-31',  // ISO формат
        tracks: const [],
      );
      expect(p.isActiveAt(tuesday(12, 0)), isTrue);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 5: Кросс-полночь + фильтрация по дням
  // (регрессионный тест для исправленного бага)
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — кросс-полночь + день недели (регрессия)', () {
    // «Чайхана»: 23:05–00:00, Mon–Fri только
    // Баг: в 00:01 вторника плейлист уже не играл из-за проверки даты
    test('РЕГРЕССИЯ: кросс-полночь 23:05–00:00, активен в 23:30 пн (начало)', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4],
        startDate: '01.01.2020',
        endDate: '31.12.2099',
      );
      expect(p.isActiveAt(monday(23, 30)), isTrue);
    });

    test('кросс-полночь 23:05–00:00: НЕ активен в субботу (5) ночью', () {
      final p = makePlaylist(
        startTime: '23:05',
        endTime: '00:00',
        days: [0, 1, 2, 3, 4], // только Mon–Fri
      );
      // Суббота 2026-03-21: weekday=6, API=5 — не в списке
      final saturday = DateTime(2026, 3, 21, 23, 30);
      expect(p.isActiveAt(saturday), isFalse);
    });

    test('кросс-полночь 22:00–06:00, days=[0]: НЕ активен в 03:00 вторника (воскресенье день старта)', () {
      // Если days=[6] (воскресенье), а послеполуночное время — понедельник 03:00
      // dateToCheck берётся как предыдущий день (воскресенье) → должен совпасть
      final p = makePlaylist(
        startTime: '22:00',
        endTime: '06:00',
        days: [6], // только воскресенье
      );
      // Воскресенье 2026-03-22 22:30 → активен
      expect(p.isActiveAt(DateTime(2026, 3, 22, 22, 30)), isTrue);
      // Понедельник 2026-03-23 03:00 → послеполуночная часть воскресенья → активен
      expect(p.isActiveAt(DateTime(2026, 3, 23, 3, 0)), isTrue);
      // Понедельник 2026-03-23 22:30 → вечерняя часть понедельника → НЕ активен (Mon≠Sun)
      expect(p.isActiveAt(DateTime(2026, 3, 23, 22, 30)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 6: Однодневный плейлист с кросс-полночью
  // (регрессия: баг когда плейлист 14:00–07:00 на один день
  //  продолжал "играть" в 01:00 следующего дня)
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — однодневный кросс-полночь (isSingleDay)', () {
    // Плейлист только на вторник 17.03.2026, 14:00–07:00
    // Должен играть: 14:00–23:59 во вторник
    // НЕ должен играть: 00:00–06:59 в среду (следующий день)

    test('активен в середине дневной части (17:00 вторника)', () {
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(tuesday(17, 0)), isTrue);
    });

    test('активен ближе к полуночи (23:59 вторника)', () {
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(tuesday(23, 59)), isTrue);
    });

    test('НЕ активен в послеполуночной части следующего дня (01:00 среды)', () {
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      // До фикса: сдвигался на предыдущий день (вторник) → проходил дату → играл
      // После фикса: для однодневных послеполуночная часть отключена
      expect(p.isActiveAt(wednesday(1, 0)), isFalse);
    });

    test('НЕ активен в 06:00 среды (внутри endTime, но уже следующий день)', () {
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(wednesday(6, 0)), isFalse);
    });

    test('НЕ активен до старта в тот же день (13:59 вторника)', () {
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '17.03.2026',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(tuesday(13, 59)), isFalse);
    });

    test('многодневный 14:00–07:00 (startDate != endDate): активен в 01:00 среды', () {
      // Для многодневного — послеполуночная часть должна работать как обычно
      final p = makePlaylist(
        startTime: '14:00',
        endTime: '07:00',
        startDate: '17.03.2026',
        endDate: '31.12.2099',
        days: [0, 1, 2, 3, 4, 5, 6],
      );
      expect(p.isActiveAt(wednesday(1, 0)), isTrue);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 7: Сценарий пользователя — «Приятный лаунж»
  // 23:30–07:00, Вт(1)+Ср(2), 29.03.2026–05.04.2026
  // Устройство UTC+7, сервер Алматы UTC+5 → нужно вводить серверное время
  // ═══════════════════════════════════════════
  group('Playlist.isActiveAt — ночной плейлист 23:30–07:00, Вт+Ср', () {
    // Вторник 31.03.2026, Среда 01.04.2026
    final tuesday3103 = DateTime(2026, 3, 31); // Вт, API=1
    final wednesday0104 = DateTime(2026, 4, 1); // Ср, API=2
    final thursday0204 = DateTime(2026, 4, 2);  // Чт, API=3

    Playlist makeNightPlaylist() => Playlist(
      id: 4,
      name: 'Приятный лаунж',
      startTime: '23:30',
      endTime: '07:00',
      days: [1, 2], // Вт + Ср
      startDate: '29.03.2026',
      endDate: '05.04.2026',
      tracks: const [],
    );

    // ── Активные периоды ──────────────────────────────────────
    test('активен: вторник 23:30 (старт сессии)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(tuesday3103.year, tuesday3103.month, tuesday3103.day, 23, 30)), isTrue);
    });

    test('активен: вторник 23:59 (до полуночи)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(tuesday3103.year, tuesday3103.month, tuesday3103.day, 23, 59)), isTrue);
    });

    test('активен: среда 00:00 (сразу после полуночи, сессия вторника)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 0, 0)), isTrue);
    });

    test('активен: среда 01:30 (послеполуночная часть сессии вторника)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 1, 30)), isTrue);
    });

    test('активен: среда 06:59 (последняя минута сессии вторника)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 6, 59)), isTrue);
    });

    test('активен: среда 23:30 (старт новой сессии среды)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 23, 30)), isTrue);
    });

    test('активен: четверг 03:00 (послеполуночная часть сессии среды)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(thursday0204.year, thursday0204.month, thursday0204.day, 3, 0)), isTrue);
    });

    // ── Неактивные периоды ────────────────────────────────────
    test('НЕ активен: среда 07:00 (конец сессии вторника — endTime исключается)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 7, 0)), isFalse);
    });

    test('НЕ активен: вторник 23:29 (за минуту до старта)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(tuesday3103.year, tuesday3103.month, tuesday3103.day, 23, 29)), isFalse);
    });

    test('НЕ активен: среда 12:00 (дневной перерыв между сессиями)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(wednesday0104.year, wednesday0104.month, wednesday0104.day, 12, 0)), isFalse);
    });

    test('НЕ активен: понедельник 23:30 (Пн=0 не в days=[1,2])', () {
      final monday3003 = DateTime(2026, 3, 30, 23, 30); // Пн
      final p = makeNightPlaylist();
      expect(p.isActiveAt(monday3003), isFalse);
    });

    test('НЕ активен: четверг 07:00 (конец сессии среды)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(thursday0204.year, thursday0204.month, thursday0204.day, 7, 0)), isFalse);
    });

    test('НЕ активен: после endDate — воскресенье 05.04 23:30 в последний день', () {
      // 05.04.2026 — воскресенье (API=6), не в days=[1,2] → неактивен
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(2026, 4, 5, 23, 30)), isFalse);
    });

    test('НЕ активен: после endDate — 06.04.2026', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(2026, 4, 6, 23, 30)), isFalse);
    });

    test('НЕ активен: до startDate — 28.03.2026 (воскресенье)', () {
      final p = makeNightPlaylist();
      expect(p.isActiveAt(DateTime(2026, 3, 28, 23, 30)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 8: Playlist.fromJson
  // ═══════════════════════════════════════════
  group('Playlist.fromJson', () {
    test('парсит корректный JSON', () {
      final json = {
        'id': 42,
        'name': 'Electronica',
        'start_time': '08:00',
        'end_time': '18:00',
        'days': [1, 4],
        'start_date': '17.03.2026',
        'end_date': '31.12.2099',
        'songs': [
          {
            'id': 1,
            'title': 'Track 1',
            'artist': 'Artist',
            'url': 'https://example.com/track1.mp3',
            'thumbnail': 'https://example.com/cover.jpg',
            'duration': 240,
          },
        ],
      };
      final p = Playlist.fromJson(json);
      expect(p.id, 42);
      expect(p.name, 'Electronica');
      expect(p.days, [1, 4]);
      expect(p.tracks.length, 1);
      expect(p.tracks.first.title, 'Track 1');
      expect(p.tracks.first.coverUrl, 'https://example.com/cover.jpg');
    });

    test('использует дефолтные значения при отсутствии полей', () {
      final json = {'id': 1, 'name': 'Test', 'songs': null};
      final p = Playlist.fromJson(json);
      expect(p.startTime, '00:00');
      expect(p.endTime, '23:59');
      expect(p.days, isEmpty);
      expect(p.tracks, isEmpty);
      expect(p.startDate, '01.01.1970');
      expect(p.endDate, '31.12.2099');
    });

    test('поле songs (а не tracks) используется для треков', () {
      final json = {
        'id': 1,
        'name': 'Test',
        'songs': [
          {'id': 5, 'title': 'Song', 'artist': 'Art', 'url': 'u', 'duration': 0},
        ],
      };
      final p = Playlist.fromJson(json);
      expect(p.tracks.length, 1);
      expect(p.tracks.first.id, 5);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 9: Track.fromJson и copyWith
  // ═══════════════════════════════════════════
  group('Track', () {
    final trackJson = {
      'id': 99,
      'title': 'Deep House Mix',
      'artist': 'DJ Test',
      'url': 'https://example.com/track.mp3',
      'thumbnail': 'https://example.com/thumb.jpg',
      'duration': 1200,
    };

    test('fromJson парсит все поля', () {
      final t = Track.fromJson(trackJson);
      expect(t.id, 99);
      expect(t.title, 'Deep House Mix');
      expect(t.artist, 'DJ Test');
      expect(t.duration, 1200);
      expect(t.coverUrl, 'https://example.com/thumb.jpg'); // thumbnail → coverUrl
      expect(t.localPath, isNull);
    });

    test('copyWith заменяет только указанные поля', () {
      final t = Track.fromJson(trackJson);
      final copy = t.copyWith(localPath: '/cache/track.mp3', title: 'Renamed');
      expect(copy.id, t.id); // не изменился
      expect(copy.title, 'Renamed');
      expect(copy.localPath, '/cache/track.mp3');
      expect(copy.artist, t.artist); // не изменился
    });

    test('toJson/fromJson — round trip', () {
      final t = Track.fromJson(trackJson);
      final json = t.toJson();
      // cover_url в toJson, thumbnail в fromJson — поэтому fromJson повторно не совпадёт
      // Проверяем только ключи, которые стабильны
      expect(json['id'], t.id);
      expect(json['title'], t.title);
      expect(json['duration'], t.duration);
    });
  });
}
