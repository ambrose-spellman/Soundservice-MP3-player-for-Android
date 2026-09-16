// Regression test for ScheduleService.shouldSkipPlaylistRefresh() — the
// dedup guard in _checkAndUpdatePlaylists() that decides whether a periodic
// playlist-refresh tick should be skipped because playlists were "just"
// fetched (<30s ago).
//
// Bug report: a real device log showed
// "[ScheduleService] _checkAndUpdatePlaylists skipped — playlists fetched
// -10777s ago" after the user set their system clock back ~3 hours. Root
// cause: DateTime.now().difference(lastFetchedAt).inSeconds goes NEGATIVE
// when the clock jumps backward after lastFetchedAt was recorded, and the
// old guard (`if (sinceLast < 30)`) treats any negative number as "recent"
// (since it's always < 30) — so it skipped every single refresh tick until
// real wall-clock time closed the gap, silently freezing schedule updates
// for hours. Fixed by also requiring sinceLast >= 0.
//
// ScheduleService itself has no test seam for its internal ApiService (see
// check_authorization_clock_skew_test.dart's header comment for why), so
// this pure decision function was extracted specifically to make this fix
// testable without spinning up a real ScheduleService/network stack.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/schedule_service.dart';

void main() {
  group('ScheduleService.shouldSkipPlaylistRefresh', () {
    test('null lastFetchedAt — never skip (nothing fetched yet)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(ScheduleService.shouldSkipPlaylistRefresh(null, now), isFalse);
    });

    test('fetched 10s ago — skip (within the 30s dedup window)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 10);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        ScheduleService.shouldSkipPlaylistRefresh(lastFetch, now),
        isTrue,
      );
    });

    test('fetched exactly 30s ago — do not skip (boundary is exclusive)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 30);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        ScheduleService.shouldSkipPlaylistRefresh(lastFetch, now),
        isFalse,
      );
    });

    test('fetched 60s ago — do not skip (well outside the window)', () {
      final now = DateTime(2026, 8, 11, 12, 1, 0);
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        ScheduleService.shouldSkipPlaylistRefresh(lastFetch, now),
        isFalse,
      );
    });

    test(
      'clock jumped backward (negative gap) — do not skip, matches the '
      'real device log ("-10777s ago")',
      () {
        // lastFetchedAt was recorded when the (wrong) clock read 15:04;
        // the user then corrected the clock back ~3h to 12:04 — "now" is
        // earlier than lastFetchedAt.
        final lastFetch = DateTime(2026, 8, 11, 15, 4, 0);
        final now = DateTime(2026, 8, 11, 12, 4, 0);
        expect(now.difference(lastFetch).inSeconds, lessThan(0));

        expect(
          ScheduleService.shouldSkipPlaylistRefresh(lastFetch, now),
          isFalse,
        );
      },
    );

    test('clock jumped backward by exactly 1 second — still does not skip', () {
      final lastFetch = DateTime(2026, 8, 11, 12, 0, 1);
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        ScheduleService.shouldSkipPlaylistRefresh(lastFetch, now),
        isFalse,
      );
    });
  });

  group('ScheduleService.isSongRandomStale', () {
    // Same bug class as shouldSkipPlaylistRefresh above, different guard:
    // real device log showed "song_is_random skipped — fetched -2h ago
    // (24h guard)" after a backward clock jump — Duration.inHours from a
    // negative difference is itself negative, which is never >= 24, so the
    // old check treated the setting as "still fresh" and skipped
    // re-fetching it for as long as the clock gap persisted.

    test('null lastFetchedAt — always stale (never fetched)', () {
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(ScheduleService.isSongRandomStale(null, now), isTrue);
    });

    test('fetched 1 hour ago — not stale (within the 24h window)', () {
      final lastFetch = DateTime(2026, 8, 11, 11, 0, 0);
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(ScheduleService.isSongRandomStale(lastFetch, now), isFalse);
    });

    test('fetched exactly 24 hours ago — stale (boundary inclusive)', () {
      final lastFetch = DateTime(2026, 8, 10, 12, 0, 0);
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(ScheduleService.isSongRandomStale(lastFetch, now), isTrue);
    });

    test('fetched 25 hours ago — stale (well outside the window)', () {
      final lastFetch = DateTime(2026, 8, 10, 11, 0, 0);
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(ScheduleService.isSongRandomStale(lastFetch, now), isTrue);
    });

    test(
      'clock jumped backward (negative gap) — stale, matches the real '
      'device log ("fetched -2h ago")',
      () {
        final lastFetch = DateTime(2026, 8, 11, 14, 0, 0);
        final now = DateTime(2026, 8, 11, 12, 0, 0); // clock moved back 2h
        expect(now.difference(lastFetch).isNegative, isTrue);

        expect(ScheduleService.isSongRandomStale(lastFetch, now), isTrue);
      },
    );
  });

  group('ScheduleService.shouldSurfaceClockSkewWarning', () {
    // Bug report: a device in Bishkek (UTC+6) running a schedule synced to
    // Astana (UTC+5) — legitimately ~1h apart — hit a TLS handshake error
    // (unrelated network hiccup) and the app showed "проверьте системные
    // часы" (check your system clock), which was flat-out wrong: the
    // server-time delta was small, nowhere near what an actual broken clock
    // (and a real CERTIFICATE_VERIFY_FAILED) would look like. Previously
    // ANY TLS handshake failure was assumed to mean broken clock; now it's
    // gated on the tracked server/local delta actually being large.

    test('no server delta yet — surfaces the warning (safe default)', () {
      expect(ScheduleService.shouldSurfaceClockSkewWarning(null), isTrue);
    });

    test('small delta (~1h timezone-like difference) — does not surface', () {
      expect(
        ScheduleService.shouldSurfaceClockSkewWarning(const Duration(hours: 1)),
        isFalse,
      );
    });

    test('delta just under the threshold — does not surface', () {
      expect(
        ScheduleService.shouldSurfaceClockSkewWarning(
          ScheduleService.clockSkewWarningThreshold - const Duration(minutes: 1),
        ),
        isFalse,
      );
    });

    test('delta exactly at the threshold — surfaces (boundary inclusive)', () {
      expect(
        ScheduleService.shouldSurfaceClockSkewWarning(
          ScheduleService.clockSkewWarningThreshold,
        ),
        isTrue,
      );
    });

    test('large delta (genuinely broken clock) — surfaces', () {
      expect(
        ScheduleService.shouldSurfaceClockSkewWarning(const Duration(days: 30)),
        isTrue,
      );
    });

    test('negative large delta (clock set far in the future) — surfaces', () {
      expect(
        ScheduleService.shouldSurfaceClockSkewWarning(const Duration(hours: -10)),
        isTrue,
      );
    });
  });
}
