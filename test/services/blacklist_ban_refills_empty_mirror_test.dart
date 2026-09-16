// Regression test: banning the currently-playing track used to leave the
// player permanently stuck with no current track whenever the queue-driven
// mirror (_currentShuffledTracks, just [current, next?]) only held the
// current track with no "next" preloaded yet — a common state right after a
// track starts. Removing the banned track emptied the mirror, and the old
// code just stopped playback and returned without ever asking the queue for
// a replacement, even though the real pool (mega-playlist) still had plenty
// of other tracks.
//
// User-visible symptom: tap the blacklist button on the player's "Сейчас в
// эфире" panel — the cover/controls vanish and NowPlayingCard shows its
// loading spinner (currentTrack == null but the pool is non-empty, see
// now_playing_card.dart) forever, since nothing ever repopulated
// currentTrack. Looked like the player "ушёл на загрузку" (went into
// loading) and never came back.
//
// Same fix shape as bug 74 (play() re-asking the queue when the mirror is
// empty) — addCurrentTrackToBlacklist() now does the same right after the
// removal empties the mirror, before falling back to stop().

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/api_service.dart';
import 'package:sound_service/services/audio_service.dart';

class _MockApiService extends Mock implements ApiService {}

Track _track(int id) =>
    Track(id: id, title: 't$id', artist: 'a', url: 'u$id', duration: 100);

void main() {
  late AudioPlayerService service;
  late _MockApiService apiService;

  setUp(() {
    service = AudioPlayerService();
    apiService = _MockApiService();
    // Stubbed defensively: playerStateStream listeners set up in the
    // AudioPlayerService constructor react to stop()/track changes by
    // reporting channel status — unstubbed, mocktail's default null return
    // doesn't satisfy the Future<void> signature and throws.
    when(() => apiService.sendChannelStatus(any(), any()))
        .thenAnswer((_) async {});
    service.state
      ..apiService = apiService
      ..authCode = 'auth-code';
  });

  group('addCurrentTrackToBlacklist — mirror refill after emptying', () {
    test(
      'mirror had only the banned track (no next preloaded) — pulls a '
      'replacement from the queue instead of getting stuck',
      () async {
        final current = _track(1);
        service.state
          ..currentShuffledTracks = [current]
          ..currentTrackIndex = 0;

        final replacement = _track(99);
        service.onRequestNextTrack = () async => replacement;

        when(() => apiService.banSong(current.id, 'auth-code'))
            .thenAnswer((_) async {});

        // Mirror refill (_setMirrorFromQueue) runs synchronously before the
        // method tries to actually load the replacement track's audio
        // source — that later step hits Connectivity() with no platform
        // binding in this test environment and throws/rethrows. We only
        // care about the mirror-refill outcome, which already happened.
        try {
          await service.addCurrentTrackToBlacklist();
        } catch (_) {}

        verify(() => apiService.banSong(current.id, 'auth-code')).called(1);
        expect(service.currentTrack?.id, replacement.id);
        expect(service.state.currentShuffledTracks, isNotEmpty);
      },
    );

    test(
      'mirror had a next track preloaded — removal leaves it in place, '
      'no queue call needed',
      () async {
        final current = _track(1);
        final next = _track(2);
        service.state
          ..currentShuffledTracks = [current, next]
          ..currentTrackIndex = 0;

        var requestCount = 0;
        service.onRequestNextTrack = () async {
          requestCount++;
          return _track(999);
        };

        when(() => apiService.banSong(current.id, 'auth-code'))
            .thenAnswer((_) async {});

        // See comment in the previous test — the later audio-source
        // resolution step throws in this test environment; irrelevant here.
        try {
          await service.addCurrentTrackToBlacklist();
        } catch (_) {}

        expect(requestCount, 0);
        expect(service.currentTrack?.id, next.id);
      },
    );

    test(
      'mirror emptied and the queue has nothing either — stops playback '
      'cleanly instead of hanging forever',
      () async {
        final current = _track(1);
        service.state
          ..currentShuffledTracks = [current]
          ..currentTrackIndex = 0;

        service.onRequestNextTrack = () async => null;

        when(() => apiService.banSong(current.id, 'auth-code'))
            .thenAnswer((_) async {});

        await service.addCurrentTrackToBlacklist();

        verify(() => apiService.banSong(current.id, 'auth-code')).called(1);
        expect(service.currentTrack, isNull);
        expect(service.state.currentShuffledTracks, isEmpty);
      },
    );
  });
}
