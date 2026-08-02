// Regression test for the mirror-growth bug found live during migration QA:
// AudioService._currentShuffledTracks is supposed to be a 1-2 element mirror
// of PlaybackQueue's [current, next] once PlaybackQueue drives selection
// (onRequestNextTrack != null). refreshDownloadedTracks() used to
// unconditionally addAll() newly-downloaded tracks into that mirror on every
// 10-minute timer tick, regardless of mode — a real QA log showed it grow to
// 23 elements. setShuffledTracks() already had the onRequestNextTrack guard;
// refreshDownloadedTracks() did not. This locks in the fix
// (track_source_resolver.dart's early-return guard) and the legacy-mode
// behavior it must not disturb.

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio/audio_service_state.dart';
import 'package:sound_service/services/audio/controllers/soloud_crossfade_controller.dart';
import 'package:sound_service/services/audio/controllers/track_source_resolver.dart';
import 'package:sound_service/services/cache_service.dart';

class _MockCacheService extends Mock implements CacheService {}

Track _track(int id) =>
    Track(id: id, title: 't$id', artist: 'a', url: 'u$id', duration: 100);

Playlist _megaPlaylist(List<Track> tracks) => Playlist(
      id: -1,
      name: 'Mega Playlist',
      startTime: '00:00',
      endTime: '23:59',
      days: const [1, 2, 3, 4, 5, 6, 7],
      startDate: '',
      endDate: '',
      tracks: tracks,
    );

void main() {
  late AudioServiceState state;
  late _MockCacheService cacheService;
  late TrackSourceResolver resolver;
  late bool syncCalled;

  Future<void> sync() async {
    syncCalled = true;
  }

  setUp(() {
    cacheService = _MockCacheService();
    when(() => cacheService.isTrackCached(any())).thenAnswer((_) async => true);

    state = AudioServiceState(SoLoudCrossfadeController())
      ..cacheService = cacheService
      ..currentPlaylist = _megaPlaylist([_track(1), _track(2)])
      ..currentShuffledTracks = [_track(1), _track(2)];
    resolver = TrackSourceResolver(state);
    syncCalled = false;
  });

  group('refreshDownloadedTracks', () {
    test('no-ops when queue-driven (onRequestNextTrack set) — mirror must not grow', () async {
      state.onRequestNextTrack = () async => null;
      state.onGetOriginalPlaylist =
          (_) => _megaPlaylist([_track(1), _track(2), _track(3), _track(4)]);

      await resolver.refreshDownloadedTracks(syncWithPlayer: sync);

      expect(state.currentShuffledTracks.length, 2);
      expect(state.currentShuffledTracks.map((t) => t.id), [1, 2]);
      expect(syncCalled, isFalse);
      verifyNever(() => cacheService.isTrackCached(any()));
    });

    test('still adds newly-downloaded tracks when not queue-driven (legacy mode)', () async {
      state.onRequestNextTrack = null;
      state.onGetOriginalPlaylist =
          (_) => _megaPlaylist([_track(1), _track(2), _track(3), _track(4)]);

      await resolver.refreshDownloadedTracks(syncWithPlayer: sync);

      expect(state.currentShuffledTracks.map((t) => t.id).toSet(), {1, 2, 3, 4});
      expect(syncCalled, isTrue);
    });
  });
}
