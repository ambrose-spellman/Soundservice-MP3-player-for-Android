// Regression test for AppProvider.resolveBackgroundSeconds() — decides how
// long the app was backgrounded, used by _onSystemResumed() to choose
// between a cheap "brief focus change" path and the expensive
// recoverAfterSystemResume() (full SoLoud engine forceReinit()).
//
// Bug report: a real device log showed EVERY single
// "[AppProvider] System resumed after ...s" line reading exactly "999s" —
// never a real measured duration, on any resume, including trivial
// alt-tabs. Root cause: didChangeAppLifecycleState() only recorded
// _backgroundedAt on AppLifecycleState.paused/.detached, but on this app's
// Windows build ordinary focus loss only ever fires .inactive → .resumed
// (paused/detached never fire in practice) — so _backgroundedAt stayed
// null forever, and _onSystemResumed() always fell into the 999 sentinel
// branch (meant for "duration unknown, assume long"), making the "< 15s,
// skip expensive recovery" fast path unreachable — every resume triggered
// a full engine forceReinit(), even a 1-second window-focus blip.
//
// Fixed by also setting _backgroundedAt on .inactive (see
// didChangeAppLifecycleState — not covered here, AppProvider is too heavy
// to construct in a unit test; this covers the reachable pure decision
// logic instead) and by clamping a negative gap (clock jumped backward
// while the app was in the background — same bug class as
// ScheduleService.shouldSkipPlaylistRefresh, see
// schedule_service_clock_skew_test.dart) back to the 999 sentinel instead
// of misreading it as "brief".

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/providers/app_provider.dart';

void main() {
  group('AppProvider.resolveBackgroundSeconds', () {
    test('backgroundedAt == null — sentinel 999 (duration unknown, assume long)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(AppProvider.resolveBackgroundSeconds(null, now), 999);
    });

    test('backgrounded 5s ago — real measured duration, not the sentinel', () {
      final backgroundedAt = DateTime(2026, 8, 11, 12, 0, 0);
      final now = DateTime(2026, 8, 11, 12, 0, 5);
      expect(AppProvider.resolveBackgroundSeconds(backgroundedAt, now), 5);
    });

    test('backgrounded 3600s (1h) ago — real measured duration', () {
      final backgroundedAt = DateTime(2026, 8, 11, 12, 0, 0);
      final now = DateTime(2026, 8, 11, 13, 0, 0);
      expect(AppProvider.resolveBackgroundSeconds(backgroundedAt, now), 3600);
    });

    test(
      'clock jumped backward while backgrounded — falls back to sentinel '
      '999, not a bogus negative "brief" duration',
      () {
        final backgroundedAt = DateTime(2026, 8, 11, 15, 0, 0);
        final now = DateTime(2026, 8, 11, 12, 0, 0); // clock moved back 3h
        expect(now.difference(backgroundedAt).inSeconds, lessThan(0));

        expect(AppProvider.resolveBackgroundSeconds(backgroundedAt, now), 999);
      },
    );

    test('backgrounded 0s ago — treated as brief, not the sentinel', () {
      final backgroundedAt = DateTime(2026, 8, 11, 12, 0, 0);
      expect(AppProvider.resolveBackgroundSeconds(backgroundedAt, backgroundedAt), 0);
    });
  });
}
