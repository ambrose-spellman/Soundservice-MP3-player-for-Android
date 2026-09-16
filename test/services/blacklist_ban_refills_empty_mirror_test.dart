// Regression tests: banning the currently-playing track used to leave the
// player either permanently stuck (empty mirror) or — worse — crossfading
// right back into the SAME track it just banned.
//
// _currentShuffledTracks is just the queue-driven mirror [current, next?].
// addCurrentTrackToBlacklist() used to only ask the queue (onRequestNextTrack,
// i.e. PlaybackQueue.advance()) for a replacement when removing the banned
// track emptied the mirror completely. If the mirror still had a preloaded
// "next" slot, the code crossfaded straight into it WITHOUT ever calling
// advance() — so PlaybackQueue.current silently stayed pointed at the
// just-banned track. The next time the queue picked/refilled (which, per a
// separate bug, didn't even know the track was banned — see
// playback_queue_test.dart's "banned tracks" group), it could hand that same
// stale id straight back out. Live device log showed exactly this:
// "TRUE CROSSFADE (blacklist): <track>" immediately followed by another ban
// of the identical id.
//
// Fixed by always committing the transition through the queue after a ban —
// the same onRequestNextTrack()-then-_setMirrorFromQueue() pattern next()
// already uses on every natural track completion — regardless of what
// happened to be sitting in the mirror.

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

  group('addCurrentTrackToBlacklist — always commits the transition via the queue', () {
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
      'mirror already had a next track preloaded — STILL asks the queue '
      '(does not just consume the mirror-cached next), so the queue\'s own '
      'current stays in sync and can never hand back the just-banned id',
      () async {
        final current = _track(1);
        final staleNext = _track(2); // what was preloaded before the ban
        service.state
          ..currentShuffledTracks = [current, staleNext]
          ..currentTrackIndex = 0;

        var requestCount = 0;
        final fromQueue = _track(999); // what the queue actually commits to
        service.onRequestNextTrack = () async {
          requestCount++;
          return fromQueue;
        };

        when(() => apiService.banSong(current.id, 'auth-code'))
            .thenAnswer((_) async {});

        // See comment in the previous test — the later audio-source
        // resolution step throws in this test environment; irrelevant here.
        try {
          await service.addCurrentTrackToBlacklist();
        } catch (_) {}

        expect(
          requestCount,
          1,
          reason: 'must commit via the queue even when the mirror already '
              'had a next track, or PlaybackQueue.current desyncs from '
              'what is actually playing',
        );
        expect(service.currentTrack?.id, fromQueue.id);
      },
    );

    test(
      'queue has nothing to give (starved) — stops playback cleanly '
      'instead of hanging forever',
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
