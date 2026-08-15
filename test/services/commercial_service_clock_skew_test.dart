// Regression test for CommercialService.shouldFetchCommercials() — the
// dedup guard in _checkAndPlayCommercials() that decides whether the
// GET /schedule/commercials refresh should be skipped because it was
// fetched "recently" (<3min ago).
//
// Bug report: a real device log showed
// "[CommercialService] commercials fetch skipped — last fetched -Xm ago
// (3m guard)" after the user's system clock jumped backward. Root cause:
// DateTime.now().difference(lastFetchedAt).inMinutes goes NEGATIVE when the
// clock jumps backward after lastFetchedAt was recorded, and the old guard
// (`now.difference(last).inMinutes >= guardMinutes`) treats any negative
// number as "not yet due" — so it skipped every refresh tick until real
// wall-clock time closed the gap, silently freezing commercial schedule
// updates for as long as the clock was skewed. Fixed by also requiring
// elapsed.isNegative to force a refetch. Same bug class as
// ScheduleService.shouldSkipPlaylistRefresh() / isSongRandomStale(), see
// schedule_service_clock_skew_test.dart.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/commercial_service.dart';

void main() {
  group('CommercialService.shouldFetchCommercials', () {
    test('null lastFetchedAt — always fetch (nothing fetched yet)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        CommercialService.shouldFetchCommercials(null, now, 3),
        isTrue,
      );
    });

    test('fetched 1 minute ago — do not fetch (within the 3min guard)', () {
      final now = DateTime(2026, 8, 11, 12, 1, 0);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        CommercialService.shouldFetchCommercials(lastFetch, now, 3),
        isFalse,
      );
    });

    test('fetched exactly 3 minutes ago — fetch (boundary is inclusive)', () {
      final now = DateTime(2026, 8, 11, 12, 3, 0);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        CommercialService.shouldFetchCommercials(lastFetch, now, 3),
        isTrue,
      );
    });

    test('fetched 5 minutes ago — fetch (well outside the guard)', () {
      final now = DateTime(2026, 8, 11, 12, 5, 0);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        CommercialService.shouldFetchCommercials(lastFetch, now, 3),
        isTrue,
      );
    });

    test(
      'clock jumped backward (negative gap) — fetch, matches the real '
      'device log pattern ("-Xm ago")',
      () {
        // lastFetchedAt was recorded when the (wrong) clock read 14:00; the
        // user then corrected the clock back 2h to 12:00 — "now" is earlier
        // than lastFetchedAt.
        final lastFetch = DateTime(2026, 8, 11, 14, 0, 0);
        final now = DateTime(2026, 8, 11, 12, 0, 0);
        expect(now.difference(lastFetch).isNegative, isTrue);

        expect(
          CommercialService.shouldFetchCommercials(lastFetch, now, 3),
          isTrue,
        );
      },
    );

    test('clock jumped backward by exactly 1 second — still fetches', () {
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 1);
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        CommercialService.shouldFetchCommercials(lastFetch, now, 3),
        isTrue,
      );
    });
  });
}
