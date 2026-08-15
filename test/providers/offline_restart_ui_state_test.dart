// Tests for two AppProvider bugs found during the offline-restart debugging
// session (2026-07-15), both reproduced only with a saved auth code and a
// warm cache (i.e. every restart after the very first login):
//
// 1. shouldShowDownloadingScreen — the "Подготовка плейлиста" screen used to
//    appear on ANY restart whenever fewer than minTracksBeforePlay tracks
//    were cached for the currently scheduled playlist, even though the app
//    was already playing fine from the mega playlist. It also fully replaced
//    the player body, so it blocked play/pause controls. The fix restricts
//    it to a genuinely fresh login (isSavedCode == false) — on a restart the
//    player is shown immediately and downloads continue in the background.
//
// 2. resolveCurrentPlaylist — AppProvider._onScheduleServiceChanged used to
//    unconditionally overwrite _currentPlaylist with ScheduleService's
//    currentActivePlaylist, which is null until the schedule is confirmed
//    (typically only once online). This silently wiped out the valid
//    "Mega Playlist" object that _selectAndSetupPlaylist() had just set,
//    which made CurrentTrackInfo see currentPlaylist == null and render
//    nothing — no cover, no title, no artist — for the entire offline
//    session, even though a track was actively playing.
//
// Both are exposed via @visibleForTesting static functions on AppProvider so
// they can be verified without instantiating AppProvider/ScheduleService,
// which pull in the native SoLoud audio engine — not viable in a plain
// unit-test host.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/providers/app_provider.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/exceptions/api_exceptions.dart';

Playlist _playlist(int id, String name) => Playlist(
  id: id,
  name: name,
  startTime: '00:00',
  endTime: '23:59',
  days: const [1, 2, 3, 4, 5, 6, 7],
  startDate: '',
  endDate: '',
  tracks: const [],
);

void main() {
  group('shouldShowDownloadingScreen', () {
    test('fresh login, tracks still downloading → show screen', () {
      expect(
        AppProvider.shouldShowDownloadingScreen(
          isFreshLogin: true,
          downloaded: 1,
          total: 5,
        ),
        isTrue,
      );
    });

    test('fresh login, enough tracks already → do not show', () {
      expect(
        AppProvider.shouldShowDownloadingScreen(
          isFreshLogin: true,
          downloaded: 5,
          total: 5,
        ),
        isFalse,
      );
    });

    test('restart, tracks still downloading → do NOT show (bug fix)', () {
      // This is the exact scenario reported by the client: restart with a
      // warm cache where one scheduled playlist has fewer than the required
      // track count. Before the fix this returned true and blocked the
      // player (including the pause button) with a full-screen overlay.
      expect(
        AppProvider.shouldShowDownloadingScreen(
          isFreshLogin: false,
          downloaded: 4,
          total: 5,
        ),
        isFalse,
      );
    });

    test('restart, zero tracks cached → still do not show', () {
      expect(
        AppProvider.shouldShowDownloadingScreen(
          isFreshLogin: false,
          downloaded: 0,
          total: 5,
        ),
        isFalse,
      );
    });
  });

  group('resolveCurrentPlaylist', () {
    test('keeps existing playlist when schedule has no active playlist yet',
        () {
      // Offline restart: ScheduleService.currentActivePlaylist is null until
      // the schedule is confirmed with the server, but the mega playlist is
      // already correctly assigned. The old unconditional assignment wiped
      // this out to null, breaking CurrentTrackInfo (blank cover/title).
      final megaPlaylist = _playlist(-1, 'Mega Playlist');
      expect(
        AppProvider.resolveCurrentPlaylist(
          current: megaPlaylist,
          newActive: null,
        ),
        same(megaPlaylist),
      );
    });

    test('adopts the newly active playlist once the schedule resolves it',
        () {
      final megaPlaylist = _playlist(-1, 'Mega Playlist');
      final fashion = _playlist(20394, 'Fashion');
      expect(
        AppProvider.resolveCurrentPlaylist(
          current: megaPlaylist,
          newActive: fashion,
        ),
        same(fashion),
      );
    });

    test('stays null when there is genuinely nothing yet', () {
      expect(
        AppProvider.resolveCurrentPlaylist(current: null, newActive: null),
        isNull,
      );
    });
  });

  group('isAuthorizationFailure', () {
    test('accepts an explicit unauthorized response', () {
      expect(
        AppProvider.isAuthorizationFailure(
          UnauthorizedException('access rejected', statusCode: 401),
        ),
        isTrue,
      );
    });

    test('does not treat network and TLS startup errors as logout', () {
      expect(
        AppProvider.isAuthorizationFailure(
          NetworkException('HandshakeException: CERTIFICATE_VERIFY_FAILED'),
        ),
        isFalse,
      );
      expect(
        AppProvider.isAuthorizationFailure(
          NetworkException('SocketException: Failed host lookup'),
        ),
        isFalse,
      );
    });
  });
}
