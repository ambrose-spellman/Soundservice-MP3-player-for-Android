// Tests for AppLogger's noise filter and part naming.
//
// Background: the log used to STOP for the rest of the day once the file hit
// 5 MB — on a site with weak internet the cap was reached around 11:00 and a
// freeze at 13:00 left no trace. Logging now rotates into parts instead of
// stopping, and the per-minute status chatter (~70% of a real client log) is
// filtered so a day fits comfortably. These tests pin the filter rules: what
// is dropped, what is written only on change, and — most importantly — that
// event lines are never suppressed, since their repetition is itself a
// diagnostic signal.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/log_service.dart';

void main() {
  final t0 = DateTime(2026, 11, 12, 10, 0, 0);

  setUp(AppLogger.resetFilter);

  group('AppLogger.shouldWrite — dropped tick markers', () {
    test('per-minute markers never reach the file', () {
      for (final line in [
        '[ScheduleService] Updating playlists from server...',
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK COMPLETED =====',
        '[ScheduleService] song_is_random skipped — fetched 16h ago (24h guard)',
        '[ApiService] GET /schedule/playlists?code=ABC123',
        '[CommercialService] ===== PERIODIC COMMERCIAL CHECK STARTED =====',
        '[CommercialService] Check time: 2026-11-12 10:00:00.000',
      ]) {
        expect(AppLogger.shouldWrite(line, t0), isFalse, reason: line);
      }
    });

    test('a FAILED periodic check is not dropped', () {
      expect(
        AppLogger.shouldWrite(
          '[ScheduleService] ===== PERIODIC PLAYLIST CHECK FAILED =====',
          t0,
        ),
        isTrue,
      );
    });
  });

  group('AppLogger.shouldWrite — status lines written on change', () {
    const line = '[ScheduleService] Server returned 7 playlists';

    test('first occurrence is written, identical repeats are not', () {
      expect(AppLogger.shouldWrite(line, t0), isTrue);
      expect(
        AppLogger.shouldWrite(line, t0.add(const Duration(minutes: 1))),
        isFalse,
      );
      expect(
        AppLogger.shouldWrite(line, t0.add(const Duration(minutes: 29))),
        isFalse,
      );
    });

    test('a changed value is written immediately', () {
      expect(AppLogger.shouldWrite(line, t0), isTrue);
      expect(
        AppLogger.shouldWrite(
          '[ScheduleService] Server returned 8 playlists',
          t0.add(const Duration(minutes: 1)),
        ),
        isTrue,
      );
    });

    test('an unchanged line is re-emitted after 30 minutes', () {
      expect(AppLogger.shouldWrite(line, t0), isTrue);
      expect(
        AppLogger.shouldWrite(line, t0.add(const Duration(minutes: 30))),
        isTrue,
      );
    });

    test('different playlists keep separate slots', () {
      const a = '[AudioService] - Active: Afro hits';
      const b = '[AudioService] - Active: House Mix';
      expect(AppLogger.shouldWrite(a, t0), isTrue);
      expect(AppLogger.shouldWrite(b, t0), isTrue);
      expect(AppLogger.shouldWrite(a, t0), isFalse);
      expect(AppLogger.shouldWrite(b, t0), isFalse);
    });

    test('a clock jump backwards does not silence the line forever', () {
      expect(AppLogger.shouldWrite(line, t0), isTrue);
      expect(
        AppLogger.shouldWrite(line, t0.subtract(const Duration(hours: 2))),
        isTrue,
      );
    });
  });

  group('AppLogger.shouldWrite — events are never suppressed', () {
    test('repeated event lines are all written', () {
      for (final line in [
        '[AudioService] Playback started',
        '[ScheduleService] Queue can auto-start (was stopped, active playlist now available) — resuming',
        '[HB] playing=true pos=10s track=1',
        '[AudioService] Playback paused (isUserAction=false, all fade effects cancelled)',
      ]) {
        for (var i = 0; i < 5; i++) {
          expect(
            AppLogger.shouldWrite(line, t0.add(Duration(seconds: i))),
            isTrue,
            reason: line,
          );
        }
      }
    });
  });

  group('AppLogger.partFileName', () {
    test('first part keeps the plain daily name', () {
      expect(AppLogger.partFileName('2026-11-12', 1), 'log_2026-11-12.txt');
    });

    test('later parts sort after the first one, in order', () {
      final names = [
        AppLogger.partFileName('2026-11-12', 3),
        AppLogger.partFileName('2026-11-12', 1),
        AppLogger.partFileName('2026-11-12', 10),
        AppLogger.partFileName('2026-11-12', 2),
      ]..sort();
      expect(names, [
        'log_2026-11-12.txt',
        'log_2026-11-12_p02.txt',
        'log_2026-11-12_p03.txt',
        'log_2026-11-12_p10.txt',
      ]);
    });
  });
}
