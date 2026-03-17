import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/commercial.dart';

// ─────────────────────────────────────────────
// Helper — быстрое создание Commercial для тестов
// ─────────────────────────────────────────────
Commercial makeCommercial({
  bool live = true,
  List<int>? days,     // Mon=0 .. Sun=6
  List<String>? times, // точные времена ['09:00', '15:00']
  int period = 0,      // периодическое расписание в минутах
  String startTime = '00:00',
  String startDate = '01.01.2020',
  String endDate = '31.12.2099',
}) {
  return Commercial(
    name: 'Test Ad',
    startDate: startDate,
    endDate: endDate,
    startTime: startTime,
    times: times ?? [],
    days: days ?? [0, 1, 2, 3, 4, 5, 6],
    period: period,
    live: live,
    tracks: const [],
  );
}

/// Понедельник 2026-03-16: Dart weekday=1, API day=0
DateTime monday(int hour, int minute) => DateTime(2026, 3, 16, hour, minute);

/// Вторник 2026-03-17: Dart weekday=2, API day=1
DateTime tuesday(int hour, int minute) => DateTime(2026, 3, 17, hour, minute);

void main() {
  // ═══════════════════════════════════════════
  // GROUP 1: isActiveAt
  // ═══════════════════════════════════════════
  group('Commercial.isActiveAt', () {
    test('НЕ активна когда live=false', () {
      final c = makeCommercial(live: false);
      expect(c.isActiveAt(monday(12, 0)), isFalse);
    });

    test('НЕ активна с пустым списком дней', () {
      final c = makeCommercial(days: []);
      expect(c.isActiveAt(monday(12, 0)), isFalse);
    });

    test('активна в правильный день', () {
      final c = makeCommercial(days: [0]); // только Mon
      expect(c.isActiveAt(monday(12, 0)), isTrue);
      expect(c.isActiveAt(tuesday(12, 0)), isFalse);
    });

    test('НЕ активна до startDate', () {
      final c = makeCommercial(startDate: '18.03.2026');
      expect(c.isActiveAt(tuesday(12, 0)), isFalse); // 17.03 < 18.03
    });

    test('НЕ активна после endDate', () {
      final c = makeCommercial(endDate: '16.03.2026');
      expect(c.isActiveAt(tuesday(12, 0)), isFalse); // 17.03 > 16.03
    });

    test('активна включительно в день endDate (23:59:59)', () {
      final c = makeCommercial(endDate: '17.03.2026');
      expect(c.isActiveAt(tuesday(23, 59)), isTrue);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 2: shouldPlayAt — точные времена
  // ═══════════════════════════════════════════
  group('Commercial.shouldPlayAt — точные времена (times)', () {
    test('срабатывает ровно в указанное время', () {
      final c = makeCommercial(times: ['09:00', '15:00']);
      expect(c.shouldPlayAt(monday(9, 0)), isTrue);
      expect(c.shouldPlayAt(monday(15, 0)), isTrue);
    });

    test('НЕ срабатывает в другое время', () {
      final c = makeCommercial(times: ['09:00', '15:00']);
      expect(c.shouldPlayAt(monday(9, 1)), isFalse);
      expect(c.shouldPlayAt(monday(8, 59)), isFalse);
      expect(c.shouldPlayAt(monday(14, 59)), isFalse);
    });

    test('НЕ срабатывает когда live=false даже в правильное время', () {
      final c = makeCommercial(live: false, times: ['09:00']);
      expect(c.shouldPlayAt(monday(9, 0)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 3: shouldPlayAt — периодическое расписание
  // ═══════════════════════════════════════════
  group('Commercial.shouldPlayAt — периодическое расписание (period)', () {
    test('срабатывает в момент старта', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      expect(c.shouldPlayAt(monday(10, 0)), isTrue);
    });

    test('срабатывает через каждые period минут', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      expect(c.shouldPlayAt(monday(10, 30)), isTrue);
      expect(c.shouldPlayAt(monday(11, 0)), isTrue);
      expect(c.shouldPlayAt(monday(11, 30)), isTrue);
    });

    test('НЕ срабатывает между периодами', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      expect(c.shouldPlayAt(monday(10, 15)), isFalse);
      expect(c.shouldPlayAt(monday(10, 29)), isFalse);
    });

    test('НЕ срабатывает до startTime', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      expect(c.shouldPlayAt(monday(9, 30)), isFalse);
      expect(c.shouldPlayAt(monday(9, 59)), isFalse);
    });

    test('period=60: срабатывает каждый час', () {
      final c = makeCommercial(startTime: '08:00', period: 60);
      expect(c.shouldPlayAt(monday(8, 0)), isTrue);
      expect(c.shouldPlayAt(monday(9, 0)), isTrue);
      expect(c.shouldPlayAt(monday(10, 0)), isTrue);
      expect(c.shouldPlayAt(monday(8, 30)), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 4: getNextPlayTime
  // ═══════════════════════════════════════════
  group('Commercial.getNextPlayTime', () {
    test('возвращает null когда live=false', () {
      final c = makeCommercial(live: false, times: ['09:00']);
      expect(c.getNextPlayTime(monday(8, 0)), isNull);
    });

    test('возвращает null когда days пустой', () {
      final c = makeCommercial(days: [], times: ['09:00']);
      expect(c.getNextPlayTime(monday(8, 0)), isNull);
    });

    test('возвращает следующее точное время в тот же день', () {
      final c = makeCommercial(times: ['09:00', '15:00']);
      final next = c.getNextPlayTime(monday(10, 0)); // сейчас 10:00, следующее — 15:00
      expect(next, isNotNull);
      expect(next!.hour, 15);
      expect(next.minute, 0);
      expect(next.day, monday(0, 0).day);
    });

    test('возвращает следующий период после текущего времени', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      // Сейчас 10:15 → следующий период 10:30
      final next = c.getNextPlayTime(monday(10, 15));
      expect(next, isNotNull);
      expect(next!.hour, 10);
      expect(next.minute, 30);
    });

    test('при period=30 и текущем времени точно в периоде — возвращает текущее или следующее', () {
      final c = makeCommercial(startTime: '10:00', period: 30);
      // Сейчас 10:30 — это точно период. getNextPlayTime может вернуть 10:30 или 11:00.
      // Ключевое: не null и не раньше 10:30
      final next = c.getNextPlayTime(monday(10, 30));
      expect(next, isNotNull);
      expect(next!.hour * 60 + next.minute, greaterThanOrEqualTo(10 * 60 + 30));
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 5: Commercial.fromJson
  // ═══════════════════════════════════════════
  group('Commercial.fromJson', () {
    test('парсит корректный JSON', () {
      final json = {
        'name': 'Promo Ad',
        'start_date': '01.03.2026',
        'end_date': '31.03.2026',
        'start_time': '09:00',
        'times': ['09:00', '12:00', '18:00'],
        'days': [1, 2, 3, 4, 5],
        'period': 0,
        'live': true,
        'tracks': [
          {'id': 10, 'url': 'https://example.com/ad.mp3'},
        ],
      };
      final c = Commercial.fromJson(json);
      expect(c.name, 'Promo Ad');
      expect(c.live, isTrue);
      expect(c.times, ['09:00', '12:00', '18:00']);
      expect(c.days, [1, 2, 3, 4, 5]);
      expect(c.tracks.length, 1);
      expect(c.tracks.first.id, 10);
    });

    test('использует дефолтные значения при отсутствии полей', () {
      final json = <String, dynamic>{'name': 'Minimal'};
      final c = Commercial.fromJson(json);
      expect(c.startDate, '01.01.1970');
      expect(c.endDate, '31.12.2099');
      expect(c.startTime, '00:00');
      expect(c.live, isFalse);
      expect(c.period, 0);
      expect(c.times, isEmpty);
      expect(c.days, isEmpty);
      expect(c.tracks, isEmpty);
    });
  });

  // ═══════════════════════════════════════════
  // GROUP 6: CommercialTrack.fromJson / copyWith
  // ═══════════════════════════════════════════
  group('CommercialTrack', () {
    test('fromJson парсит все поля', () {
      final json = {'id': 77, 'url': 'https://example.com/ad.mp3', 'local_path': '/cache/ad.mp3'};
      final t = CommercialTrack.fromJson(json);
      expect(t.id, 77);
      expect(t.url, 'https://example.com/ad.mp3');
      expect(t.localPath, '/cache/ad.mp3');
    });

    test('copyWith заменяет только указанные поля', () {
      final t = CommercialTrack(id: 1, url: 'u', localPath: null);
      final copy = t.copyWith(localPath: '/local/ad.mp3');
      expect(copy.id, 1);
      expect(copy.url, 'u');
      expect(copy.localPath, '/local/ad.mp3');
    });
  });
}
