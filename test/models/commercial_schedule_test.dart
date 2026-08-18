import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/commercial.dart';

Commercial _commercial({
  List<String> times = const [],
  int period = 0,
  String startTime = '08:00',
}) {
  return Commercial(
    name: 'test',
    startDate: '01.01.2026',
    endDate: '31.12.2026',
    startTime: startTime,
    times: times,
    days: const [0, 1, 2, 3, 4, 5, 6],
    period: period,
    live: true,
    tracks: const [],
  );
}

void main() {
  group('Commercial schedule', () {
    test('combines exact times with periodic schedule', () {
      final commercial = _commercial(times: ['12:07'], period: 5);

      expect(commercial.shouldPlayAt(DateTime(2026, 8, 18, 8, 0)), isTrue);
      expect(commercial.shouldPlayAt(DateTime(2026, 8, 18, 8, 5)), isTrue);
      expect(commercial.shouldPlayAt(DateTime(2026, 8, 18, 12, 7)), isTrue);
      expect(commercial.shouldPlayAt(DateTime(2026, 8, 18, 12, 8)), isFalse);
    });

    test('next slot is the nearest slot from both schedules', () {
      final commercial = _commercial(
        times: ['12:07', '09:02'],
        period: 5,
      );

      expect(
        commercial.getNextPlayTime(DateTime(2026, 8, 18, 8, 59)),
        DateTime(2026, 8, 18, 9, 0),
      );
      expect(
        commercial.getNextPlayTime(DateTime(2026, 8, 18, 12, 1)),
        DateTime(2026, 8, 18, 12, 5),
      );
    });
  });
}
