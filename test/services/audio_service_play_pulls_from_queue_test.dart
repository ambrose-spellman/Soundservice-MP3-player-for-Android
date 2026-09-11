// Regression test for AudioPlayerService.play() when the queue mirror is
// empty (bug 74 — "player paused, activated a playlist, schedule updated
// correctly, but Play does nothing — player looks frozen").
//
// In queue-driven mode (onRequestNextTrack set by ScheduleService),
// _currentShuffledTracks is just a [current, next] mirror of PlaybackQueue.
// setPlaylist() populates it once by asking the queue for a track — but if
// the queue had nothing ready at that exact moment (e.g. right after a
// schedule activation, while downloads are still catching up), the mirror
// stayed empty forever: nothing else ever re-asked the queue, so tapping
// Play hit the "no current track" guard and silently no-opped on every
// subsequent tap, even once tracks did become available.
//
// play() now re-asks the queue for a track when the mirror is empty before
// giving up. This test proves that recovery path runs and populates
// currentTrack — it does not exercise the deeper native audio-source
// resolution (AudioPlayerService()/SoLoudCrossfadeController() are safe to
// construct directly per this repo's established pattern; see
// add_to_blacklist_gate_test.dart), which is validated live via on-device
// QA like the rest of this service's playback-engine behavior.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio_service.dart';

Track _track(int id) =>
    Track(id: id, title: 't$id', artist: 'a', url: 'u$id', duration: 100);

void main() {
  group('AudioPlayerService.play() — empty mirror recovery', () {
    test(
      'pulls a track from the queue and sets it as current when the mirror is empty',
      () async {
        final service = AudioPlayerService();
        final track = _track(42);
        var requestCount = 0;
        service.onRequestNextTrack = () async {
          requestCount++;
          return track;
        };

        expect(service.currentTrack, isNull);

        await service.play();

        expect(requestCount, 1);
        expect(service.currentTrack?.id, track.id);
      },
    );

    test(
      'still no-ops (no throw) when the queue has nothing to give either',
      () async {
        final service = AudioPlayerService();
        service.onRequestNextTrack = () async => null;

        await service.play();

        expect(service.currentTrack, isNull);
      },
    );

    test(
      'does not touch the queue when onRequestNextTrack is not wired (legacy/non-queue mode)',
      () async {
        final service = AudioPlayerService();
        // No onRequestNextTrack set, mirror stays empty — should just no-op
        // like before, not throw.
        await service.play();

        expect(service.currentTrack, isNull);
      },
    );
  });
}
