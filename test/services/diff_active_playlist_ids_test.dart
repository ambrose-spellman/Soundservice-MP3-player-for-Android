// Regression tests for ScheduleService.diffActivePlaylistIds() — the diff
// that decides which playlists just became active (and should trigger a
// download kickoff) and which deactivated.
//
// Before the mega-playlist cleanup, this set was reconstructed after the
// fact from which playlist names appeared in _megaPlaylistTracks. That
// reconstruction produced false "playlists changed" on every single tick
// until every active playlist had downloaded at least one track — because
// a playlist with zero downloaded tracks contributes nothing to
// _megaPlaylistTracks and so looked "not active yet" even though the
// schedule said it was active. This is one of the two spurious-detection
// bugs diagnosed this session. The fix tracks the real previous active-id
// set directly instead of reconstructing it, kept here as a pure/static
// function so it's testable without instantiating ScheduleService (which
// eagerly constructs ApiService/CacheService/AudioPlayerService).

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/schedule_service.dart';

void main() {
  group('diffActivePlaylistIds', () {
    test('first run (nothing known yet): all current playlists are newly activated', () {
      final diff = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1, 2},
        lastKnownActivePlaylistIds: {},
        downloadTriggeredPlaylistIds: {},
      );

      expect(diff.newlyActivated, {1, 2});
      expect(diff.deactivated, isEmpty);
    });

    test('no schedule change: nothing newly activated or deactivated', () {
      final diff = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1, 2},
        lastKnownActivePlaylistIds: {1, 2},
        downloadTriggeredPlaylistIds: {1, 2},
      );

      expect(diff.newlyActivated, isEmpty);
      expect(diff.deactivated, isEmpty);
    });

    test(
      'a playlist with zero downloaded tracks yet is not re-flagged as newly activated on every tick',
      () {
        // This is exactly the bug: playlist 2 has been active for several
        // ticks already (tracked in lastKnown + downloadTriggered) but still
        // has 0 downloaded tracks, so it would be invisible to any diff
        // reconstructed from _megaPlaylistTracks content. The real diff must
        // not re-trigger a download kickoff for it every tick.
        final diff = ScheduleService.diffActivePlaylistIds(
          currentActivePlaylistIds: {1, 2},
          lastKnownActivePlaylistIds: {1, 2},
          downloadTriggeredPlaylistIds: {1, 2},
        );

        expect(diff.newlyActivated, isEmpty);
      },
    );

    test('a genuinely new playlist is detected even while another is mid-download', () {
      final diff = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1, 2, 3},
        lastKnownActivePlaylistIds: {1, 2},
        downloadTriggeredPlaylistIds: {1, 2},
      );

      expect(diff.newlyActivated, {3});
      expect(diff.deactivated, isEmpty);
    });

    test('a deactivated playlist is reported so its download-triggered flag can be cleared', () {
      final diff = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1},
        lastKnownActivePlaylistIds: {1, 2},
        downloadTriggeredPlaylistIds: {1, 2},
      );

      expect(diff.deactivated, {2});
      expect(diff.newlyActivated, isEmpty);
    });

    test('a playlist that deactivates and reactivates before its flag was cleared is treated as new again', () {
      // downloadTriggeredPlaylistIds still contains 2 (caller hasn't cleared
      // it yet in this snapshot) but it's no longer in lastKnown — current
      // set winning it back should still surface as newly activated once
      // lastKnown catches up. This models the deactivate-then-reactivate
      // sequence across two consecutive calls.
      final firstTick = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1},
        lastKnownActivePlaylistIds: {1, 2},
        downloadTriggeredPlaylistIds: {1, 2},
      );
      expect(firstTick.deactivated, {2});

      // Caller applies: downloadTriggeredPlaylistIds.removeAll(deactivated),
      // lastKnownActivePlaylistIds = currentActivePlaylistIds ({1}).
      final secondTick = ScheduleService.diffActivePlaylistIds(
        currentActivePlaylistIds: {1, 2},
        lastKnownActivePlaylistIds: {1},
        downloadTriggeredPlaylistIds: {1},
      );
      expect(secondTick.newlyActivated, {2});
    });
  });
}
