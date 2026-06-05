// Pure-replica test for the de-dup guard at the top of
// ScheduleService._checkAndUpdatePlaylists. Fixes the startup duplicate where
// initialize() calls getPlaylists, then a "+5s" timer callback hits it again
// 5 seconds later.

import 'package:flutter_test/flutter_test.dart';

/// Replica of the guard: returns true iff the periodic check should hit the
/// server now. Skips if the previous successful fetch was within the window.
bool shouldFetchPlaylists(
  DateTime? lastFetchedAt,
  DateTime now, {
  int withinSeconds = 30,
}) {
  if (lastFetchedAt == null) return true;
  final sinceLast = now.difference(lastFetchedAt).inSeconds;
  return sinceLast >= withinSeconds;
}

void main() {
  group('Playlist fetch de-dup', () {
    test('never fetched → fetch', () {
      expect(shouldFetchPlaylists(null, DateTime(2026, 1, 1, 12, 0, 0)), isTrue);
    });

    test('THE FIX: +5s startup tick after init fetch → skipped', () {
      final initFetch = DateTime(2026, 1, 1, 12, 0, 0);
      final plusFiveSeconds = initFetch.add(const Duration(seconds: 5));
      expect(shouldFetchPlaylists(initFetch, plusFiveSeconds), isFalse);
    });

    test('regular 1-min timer tick (60s gap) → fetch', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final oneMinuteLater = last.add(const Duration(seconds: 60));
      expect(shouldFetchPlaylists(last, oneMinuteLater), isTrue);
    });

    test('exactly 30s after fetch → fetch (boundary)', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final thirtySecondsLater = last.add(const Duration(seconds: 30));
      expect(shouldFetchPlaylists(last, thirtySecondsLater), isTrue);
    });

    test('29s after fetch → skipped', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final twentyNineSecondsLater = last.add(const Duration(seconds: 29));
      expect(shouldFetchPlaylists(last, twentyNineSecondsLater), isFalse);
    });

    test('custom window respected', () {
      final last = DateTime(2026, 1, 1, 12, 0, 0);
      final fifteenSecondsLater = last.add(const Duration(seconds: 15));
      expect(
        shouldFetchPlaylists(last, fifteenSecondsLater, withinSeconds: 10),
        isTrue, // 15s > 10s window
      );
      expect(
        shouldFetchPlaylists(last, fifteenSecondsLater, withinSeconds: 20),
        isFalse, // 15s < 20s window
      );
    });
  });
}
