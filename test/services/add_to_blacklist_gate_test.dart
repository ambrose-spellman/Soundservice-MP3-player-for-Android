// Regression tests for the addCurrentTrackToBlacklist() eligibility gate
// (>15 downloaded tracks required) after the mega-playlist cleanup.
//
// AudioService._currentShuffledTracks is now just a 1-2 element mirror of
// PlaybackQueue's [current, next] in queue-driven mode — it is NOT the real
// track count anymore. The gate must use onGetOriginalPlaylist(-1) (backed
// by ScheduleService's real, unshrunk mega-playlist list) whenever that
// callback is available, falling back to _currentShuffledTracks.length only
// when it isn't (e.g. no ScheduleService wired at all, as in the early-guard
// tests below).
//
// Earlier this only called onGetOriginalPlaylist when
// currentPlaylist?.id == -1, on the assumption that -1 reliably means
// "mega-playlist mode". That assumption was wrong: _switchToPlaylist() sets
// currentPlaylist to the real, non -1 id whenever exactly one playlist is
// active — a very common case — so the real-count lookup silently never ran
// and the gate fell back to the 1-2 element mirror, permanently blocking
// blacklisting even with dozens of tracks actually downloaded. Fixed to
// always prefer onGetOriginalPlaylist(-1) when the callback is set,
// regardless of currentPlaylist.id.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/blacklist_service.dart';

Track _track(int id) =>
    Track(id: id, title: 't$id', artist: 'a', url: 'u$id', duration: 100);

Playlist _playlist(int id, List<Track> tracks) => Playlist(
      id: id,
      name: 'p$id',
      startTime: '00:00',
      endTime: '23:59',
      days: const [1, 2, 3, 4, 5, 6, 7],
      startDate: '',
      endDate: '',
      tracks: tracks,
    );

void main() {
  late AudioPlayerService service;

  setUp(() {
    service = AudioPlayerService();
  });

  group('addCurrentTrackToBlacklist — early guards', () {
    test('no-ops (no throw) when already adding to blacklist', () async {
      service.state.isAddingToBlacklist = true;
      service.state.currentShuffledTracks = List.generate(20, (i) => _track(i));

      await service.addCurrentTrackToBlacklist();
      // Guard returns before touching anything else — flag stays as caller left it.
      expect(service.state.isAddingToBlacklist, isTrue);
    });

    test('no-ops (no throw) when there are no tracks at all', () async {
      service.state.currentShuffledTracks = [];

      await service.addCurrentTrackToBlacklist();
    });
  });

  group('addCurrentTrackToBlacklist — track-count gate', () {
    test('throws BlacklistNotEnoughTracksException outside mega-playlist mode with <=15 tracks', () async {
      service.state.currentPlaylist = _playlist(5, []);
      service.state.currentShuffledTracks =
          List.generate(10, (i) => _track(i));

      expect(
        () => service.addCurrentTrackToBlacklist(),
        throwsA(isA<BlacklistNotEnoughTracksException>()),
      );
    });

    test(
      'mega-playlist mode: uses the real playlist count via onGetOriginalPlaylist, '
      'not the shrunk queue-driven mirror',
      () async {
        // Mirror only has 2 elements (as it does once PlaybackQueue drives
        // selection), but the real mega-playlist has plenty of tracks.
        service.state.currentPlaylist = _playlist(-1, []);
        service.state.currentShuffledTracks = [_track(1), _track(2)];
        service.onGetOriginalPlaylist =
            (_) => _playlist(-1, List.generate(20, (i) => _track(100 + i)));

        // Gate passes (doesn't throw BlacklistNotEnoughTracksException) and
        // execution proceeds to the server-ban step, which throws its own
        // (different) exception because no ApiService is configured in this
        // test — that distinct exception is proof the count gate was cleared.
        await expectLater(
          service.addCurrentTrackToBlacklist(),
          throwsA(isNot(isA<BlacklistNotEnoughTracksException>())),
        );
      },
    );

    test(
      'mega-playlist mode: still blocks when the real playlist count is <=15, '
      'even if the mirror happens to look larger',
      () async {
        service.state.currentPlaylist = _playlist(-1, []);
        service.state.currentShuffledTracks =
            List.generate(20, (i) => _track(i));
        service.onGetOriginalPlaylist =
            (_) => _playlist(-1, List.generate(10, (i) => _track(100 + i)));

        expect(
          () => service.addCurrentTrackToBlacklist(),
          throwsA(isA<BlacklistNotEnoughTracksException>()),
        );
      },
    );

    test(
      'single active playlist (currentPlaylist.id != -1) still uses the real '
      'pool count via onGetOriginalPlaylist, not the shrunk mirror — '
      'regression for the case where exactly one playlist is active',
      () async {
        // This is the exact real-world shape of the bug: _switchToPlaylist()
        // sets currentPlaylist to the real playlist (id 7, not -1) when only
        // one playlist is active, while the queue-driven mirror is still
        // just [current, next]. onGetOriginalPlaylist(-1) is ScheduleService's
        // real total across all active playlists (e.g. 27 downloaded tracks)
        // and must be used regardless of currentPlaylist.id.
        service.state.currentPlaylist = _playlist(7, []);
        service.state.currentShuffledTracks = [_track(1), _track(2)];
        service.onGetOriginalPlaylist =
            (_) => _playlist(-1, List.generate(27, (i) => _track(100 + i)));

        await expectLater(
          service.addCurrentTrackToBlacklist(),
          throwsA(isNot(isA<BlacklistNotEnoughTracksException>())),
        );
      },
    );
  });
}
