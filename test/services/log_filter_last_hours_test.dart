// Regression test for AppLogger.filterLinesSince() — the pure filtering
// logic behind the "Скачать логи за" (download last 24h logs) button in
// Settings. Log lines only carry a time-of-day timestamp (no date, see
// AppLogger.log()), so the calendar date has to be reconstructed from the
// log file's own name and combined with each line's time before comparing
// against the cutoff — easy to get subtly wrong (off-by-one on the cutoff,
// dropping context lines), hence a dedicated test.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/log_service.dart';

void main() {
  group('AppLogger.filterLinesSince', () {
    test('keeps lines at/after cutoff, drops lines before it', () {
      final fileDate = DateTime(2026, 8, 11);
      final cutoff = DateTime(2026, 8, 11, 10, 0, 0, 0);
      const content = '[09:59:59.999] before cutoff, should be dropped\n'
          '[10:00:00.000] exactly at cutoff, should be kept\n'
          '[10:00:00.001] after cutoff, should be kept\n';

      final result = AppLogger.filterLinesSince(content, fileDate, cutoff);

      expect(result, isNot(contains('before cutoff')));
      expect(result, contains('exactly at cutoff'));
      expect(result, contains('after cutoff'));
    });

    test('keeps non-timestamped lines (session separators/markers) unconditionally', () {
      final fileDate = DateTime(2026, 8, 11);
      final cutoff = DateTime(2026, 8, 11, 23, 0); // cutoff after all timestamped lines
      const content = '============================================================\n'
          'Session started: 2026-08-11 00:00:00.000000\n'
          '============================================================\n'
          '[00:00:01.000] this is before cutoff and should be dropped\n'
          '[LOG SIZE LIMIT REACHED: 5120 KB — logging stopped until next day]\n';

      final result = AppLogger.filterLinesSince(content, fileDate, cutoff);

      expect(result, contains('Session started'));
      expect(result, contains('============================================================'));
      expect(result, contains('LOG SIZE LIMIT REACHED'));
      expect(result, isNot(contains('this is before cutoff')));
    });

    test('applies the file date to bare time-of-day timestamps', () {
      // A line timestamped 23:00 in yesterday's file must be treated as
      // yesterday 23:00, not silently reinterpreted as today.
      final yesterday = DateTime(2026, 8, 10);
      // Cutoff = 24h before "now" (2026-08-11 12:00) = 2026-08-10 12:00.
      final cutoff = DateTime(2026, 8, 10, 12, 0);
      const content = '[11:59:00.000] yesterday 11:59 — before cutoff, dropped\n'
          '[13:00:00.000] yesterday 13:00 — after cutoff, kept\n';

      final result = AppLogger.filterLinesSince(content, yesterday, cutoff);

      expect(result, isNot(contains('11:59')));
      expect(result, contains('13:00:00.000'));
    });

    test('empty content returns empty string', () {
      final fileDate = DateTime(2026, 8, 11);
      final cutoff = DateTime(2026, 8, 10);

      expect(AppLogger.filterLinesSince('', fileDate, cutoff), isEmpty);
    });
  });
}
