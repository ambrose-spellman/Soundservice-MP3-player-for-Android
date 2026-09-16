// Regression tests for AudioPlayerService.addTrackToBlacklist(int trackId) —
// the per-track blacklist API added for the redesigned playlist "Songs"
// popup, where every row (not just the currently-playing track) gets a
// blacklist icon.
//
// addTrackToBlacklist() has two branches:
//   1. trackId == currentTrack.id -> delegates to the existing, already
//      covered addCurrentTrackToBlacklist() (crossfade path).
//   2. any other trackId -> bans on the server and removes the track from
//      the local mirror (_currentShuffledTracks) WITHOUT touching playback.
//
// These tests lock in:
//   - that the current-track case really goes through
//     addCurrentTrackToBlacklist()'s logic rather than a parallel
//     "just ban + remove" implementation. We prove this without touching any
//     native audio: addCurrentTrackToBlacklist() re-checks `currentTrack`
//     AFTER the awaited banSong() call and bails out (no removal, no
//     onRemoveTrackFromMegaPlaylist) if the current track changed while the
//     request was in flight. The direct/non-delegating branch has no such
//     re-check. We simulate that race inside the mocked banSong() answer and
//     assert the race-guard fired, which is only possible if delegation
//     happened.
//   - the non-playing-track path: banSong is called with the right id, the
//     track is removed from the mirror list, onRemoveTrackFromMegaPlaylist
//     fires, and currentTrack/playback are left untouched.
//   - the shared >15-tracks gate (see add_to_blacklist_gate_test.dart for the
//     mega-playlist-vs-mirror nuance already covered there) still blocks the
//     non-playing-track path and makes no server call.
//   - the _isAddingToBlacklist concurrency guard on the non-playing-track
//     path.
//
// NOT covered here: the real crossfade/native-audio behavior of
// addCurrentTrackToBlacklist() itself (SoLoud, actual file I/O) — that's
// exercised by add_to_blacklist_gate_test.dart only up to the point where it
// throws (ApiService not configured) and is otherwise validated live via QA,
// same boundary as the rest of this service's test coverage. ApiService is
// mocked at the class boundary (mocktail), not exercised for real.

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/api_service.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/blacklist_service.dart';

class _MockApiService extends Mock implements ApiService {}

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
  late _MockApiService apiService;

  setUp(() {
    service = AudioPlayerService();
    apiService = _MockApiService();
    service.state
      ..apiService = apiService
      ..authCode = 'auth-code'
      ..currentPlaylist = _playlist(5, []); // not the -1 mega-playlist
  });

  group('addTrackToBlacklist — delegates for the currently-playing track', () {
    test(
      'goes through addCurrentTrackToBlacklist (not a parallel "just ban" '
      'path): honors its post-ban race-guard when the current track changes '
      'while banSong() is in flight',
      () async {
        final tracks = List.generate(20, (i) => _track(i));
        service.state
          ..currentShuffledTracks = tracks
          ..currentTrackIndex = 0; // currentTrack == tracks[0]

        when(() => apiService.banSong(tracks[0].id, 'auth-code'))
            .thenAnswer((_) async {
          // Simulate the current track changing while the ban request is
          // still in flight (e.g. a concurrent next()/previous()).
          service.state.currentTrackIndex = 5;
        });

        int? removedId;
        service.onRemoveTrackFromMegaPlaylist = (id) => removedId = id;

        await service.addTrackToBlacklist(tracks[0].id);

        verify(() => apiService.banSong(tracks[0].id, 'auth-code')).called(1);

        // Only addCurrentTrackToBlacklist()'s post-ban re-check produces
        // this outcome: since currentTrack is no longer tracks[0] by the
        // time banSong() resolves, it must bail out WITHOUT removing the
        // track or notifying the mega-playlist callback. A "just ban +
        // remove" implementation (no delegation) would have removed it
        // unconditionally.
        expect(
          service.state.currentShuffledTracks.map((t) => t.id),
          contains(tracks[0].id),
        );
        expect(removedId, isNull);
      },
    );
  });

  group('addTrackToBlacklist — non-playing track', () {
    test(
      'bans the given track, removes it from the mirror, notifies the '
      'mega-playlist callback, and leaves currentTrack/playback untouched',
      () async {
        final tracks = List.generate(20, (i) => _track(i));
        service.state
          ..currentShuffledTracks = List.of(tracks)
          ..currentTrackIndex = 0; // currentTrack == tracks[0]

        final target = tracks[5];
        when(() => apiService.banSong(target.id, 'auth-code'))
            .thenAnswer((_) async {});

        int? removedId;
        service.onRemoveTrackFromMegaPlaylist = (id) => removedId = id;

        await service.addTrackToBlacklist(target.id);

        verify(() => apiService.banSong(target.id, 'auth-code')).called(1);
        expect(removedId, target.id);
        expect(
          service.state.currentShuffledTracks.map((t) => t.id),
          isNot(contains(target.id)),
        );
        expect(service.state.currentShuffledTracks.length, 19);
        // currentTrack (index 0, the actually-playing track) is untouched.
        expect(service.currentTrack?.id, tracks[0].id);
      },
    );
  });

  group('addTrackToBlacklist — track-count gate', () {
    test(
      'throws BlacklistNotEnoughTracksException and never calls banSong '
      'when there are <=15 tracks',
      () async {
        final tracks = List.generate(10, (i) => _track(i));
        service.state
          ..currentShuffledTracks = tracks
          ..currentTrackIndex = 0; // currentTrack == tracks[0]

        final target = tracks[3]; // deliberately not the current track

        await expectLater(
          () => service.addTrackToBlacklist(target.id),
          throwsA(isA<BlacklistNotEnoughTracksException>()),
        );

        verifyNever(() => apiService.banSong(any(), any()));
        expect(
          service.state.currentShuffledTracks.map((t) => t.id),
          contains(target.id),
        );
      },
    );

    test(
      'uses the real pool count via onGetOriginalPlaylist even when '
      'currentPlaylist.id != -1 (single active playlist)',
      () async {
        // setUp() already set currentPlaylist to _playlist(5, []) — a real,
        // non -1 id, matching what _switchToPlaylist() does when only one
        // playlist is active. The mirror is tiny but the real pool (what
        // onGetOriginalPlaylist(-1) returns) has plenty of tracks.
        final tracks = [_track(1), _track(2)];
        service.state
          ..currentShuffledTracks = tracks
          ..currentTrackIndex = 0;
        service.onGetOriginalPlaylist =
            (_) => _playlist(-1, List.generate(27, (i) => _track(100 + i)));

        final target = tracks[1]; // not the current track
        when(() => apiService.banSong(target.id, 'auth-code'))
            .thenAnswer((_) async {});

        await service.addTrackToBlacklist(target.id);

        verify(() => apiService.banSong(target.id, 'auth-code')).called(1);
      },
    );
  });

  group('addTrackToBlacklist — concurrency guard', () {
    test(
      'no-ops (no throw, no server call) when already adding to blacklist',
      () async {
        final tracks = List.generate(20, (i) => _track(i));
        service.state
          ..currentShuffledTracks = tracks
          ..currentTrackIndex = 0
          ..isAddingToBlacklist = true;

        final target = tracks[5]; // not the current track

        await service.addTrackToBlacklist(target.id);

        verifyNever(() => apiService.banSong(any(), any()));
        expect(
          service.state.currentShuffledTracks.map((t) => t.id),
          contains(target.id),
        );
        // Guard returns before touching anything — flag stays as caller left it.
        expect(service.state.isAddingToBlacklist, isTrue);
      },
    );
  });
}
