import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/schedule_checker.dart';

Playlist pl({
  required int id,
  String start = '08:00',
  String end = '18:00',
  List<int>? days,
}) =>
    Playlist(
      id: id,
      name: 'P$id',
      startTime: start,
      endTime: end,
      days: days ?? const [0, 1, 2, 3, 4, 5, 6],
      startDate: '01.01.2020',
      endDate: '31.12.2099',
      tracks: const [],
    );

/// Monday 16.03.2026
DateTime mon(int h, int m) => DateTime(2026, 3, 16, h, m);

void main() {
  group('ScheduleChecker.nextTransition', () {
    test('null when there are no playlists', () {
      expect(ScheduleChecker.nextTransition([], mon(12, 0)), isNull);
    });

    test('returns the nearest start/end boundary strictly after now', () {
      final p = pl(id: 1, start: '08:00', end: '18:00');
      // At 10:00 the next boundary is the 18:00 end.
      expect(ScheduleChecker.nextTransition([p], mon(10, 0)), mon(18, 0));
    });

    test('upcoming start is returned before the end of a later playlist', () {
      final morning = pl(id: 1, start: '06:00', end: '12:00');
      final evening = pl(id: 2, start: '18:00', end: '22:00');
      // At 10:00: candidates are 12:00 (morning end) and 18:00/22:00 → 12:00.
      expect(
        ScheduleChecker.nextTransition([morning, evening], mon(10, 0)),
        mon(12, 0),
      );
    });

    test('picks the soonest boundary across multiple playlists', () {
      final a = pl(id: 1, start: '09:00', end: '17:00');
      final b = pl(id: 2, start: '13:00', end: '14:00');
      // At 12:30 the soonest boundary is b.start = 13:00.
      expect(
        ScheduleChecker.nextTransition([a, b], mon(12, 30)),
        mon(13, 30 - 30), // 13:00
      );
    });

    test('rolls over to the next day when all boundaries already passed today', () {
      final p = pl(id: 1, start: '08:00', end: '18:00');
      // At 20:00 today, the next boundary is tomorrow 08:00.
      final result = ScheduleChecker.nextTransition([p], mon(20, 0));
      expect(result, DateTime(2026, 3, 17, 8, 0));
    });

    test("endTime '24:00' normalizes to next midnight without crashing", () {
      final p = pl(id: 1, start: '18:00', end: '24:00');
      // At 20:00 the next boundary is 24:00 → 2026-03-17 00:00.
      final result = ScheduleChecker.nextTransition([p], mon(20, 0));
      expect(result, DateTime(2026, 3, 17, 0, 0));
    });
  });
}
