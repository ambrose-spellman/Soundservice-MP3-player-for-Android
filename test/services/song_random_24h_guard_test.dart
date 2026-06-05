// Pure-replica test for the 24-hour guard around getSongIsRandomSetting in
// ScheduleService._checkAndUpdatePlaylists (1-min tick). Previously the setting
// was fetched every minute — wasteful, since it changes very rarely on the
// server. Now the periodic tick only re-fetches if the last successful fetch
// was ≥ 24h ago. Init and manual sync paths set the timestamp separately.

import 'package:flutter_test/flutter_test.dart';

/// Replica of the guard: returns true iff the periodic check should request
/// song_is_random from the server now.
bool shouldFetchSongRandom(
  DateTime? lastFetchedAt,
  DateTime now, {
  int withinHours = 24,
}) {
  if (lastFetchedAt == null) return true;
  return now.difference(lastFetchedAt).inHours >= withinHours;
}

void main() {
  group('song_is_random 24h guard', () {
    test('never fetched → fetch', () {
      expect(
        shouldFetchSongRandom(null, DateTime(2026, 1, 1, 12, 0, 0)),
        isTrue,
      );
    });

    test('THE FIX: 1-minute tick right after init fetch → skipped', () {
      final init = DateTime(2026, 1, 1, 12, 0, 0);
      final oneMinuteLater = init.add(const Duration(minutes: 1));
      expect(shouldFetchSongRandom(init, oneMinuteLater), isFalse);
    });

    test('next 1-min tick 23h after last fetch → still skipped', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final almost24h = last.add(const Duration(hours: 23, minutes: 59));
      expect(shouldFetchSongRandom(last, almost24h), isFalse);
    });

    test('exactly 24h after last fetch → fetch (boundary)', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final exactly24h = last.add(const Duration(hours: 24));
      expect(shouldFetchSongRandom(last, exactly24h), isTrue);
    });

    test('25h after last fetch → fetch', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final twentyFiveHours = last.add(const Duration(hours: 25));
      expect(shouldFetchSongRandom(last, twentyFiveHours), isTrue);
    });

    test('cost-shape: 1440 ticks/day touch the server ≤1 time after init', () {
      // Simulate a full day of 1-minute ticks following an init fetch at T=0.
      final initFetch = DateTime(2026, 1, 1, 0, 0, 0);
      DateTime? lastFetched = initFetch;
      var serverHits = 0;
      for (var minute = 1; minute <= 60 * 24; minute++) {
        final now = initFetch.add(Duration(minutes: minute));
        if (shouldFetchSongRandom(lastFetched, now)) {
          serverHits++;
          lastFetched = now;
        }
      }
      // In 24h of ticks, the only fetch happens at exactly T+24h (the 1440th
      // tick) — that's the boundary. Net: 1 server hit per day instead of 1440.
      expect(serverHits, 1);
    });

    test('custom window respected', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final twoHoursLater = last.add(const Duration(hours: 2));
      expect(
        shouldFetchSongRandom(last, twoHoursLater, withinHours: 1),
        isTrue, // 2h > 1h window
      );
      expect(
        shouldFetchSongRandom(last, twoHoursLater, withinHours: 6),
        isFalse, // 2h < 6h window
      );
    });
  });
}
