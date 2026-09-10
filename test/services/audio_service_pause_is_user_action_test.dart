// Regression tests for AudioPlayerService.pause({bool isUserAction = true})
// (bugs 59/65 — a playlist activates via schedule but comes up paused
// instead of auto-playing).
//
// Before the fix, pause() unconditionally set _isPausedByUser = true,
// including for the one *system* caller — ScheduleService._switchToPlaylist()
// pausing because there's currently no playlist to play. isPausedByUser is
// later checked before auto-resuming playback when a playlist activates by
// schedule, so a system pause masquerading as a manual one silently blocked
// the next scheduled auto-play. The fix adds an isUserAction parameter
// (default true, matching every real button-press caller) and only sets the
// flag when it's a genuine user action; ScheduleService's system pause now
// calls pause(isUserAction: false).
//
// AudioPlayerService() itself is safe to construct directly in a host-side
// test — its constructor only wires a SoLoudCrossfadeController (no native
// SoLoud calls happen until a source is actually loaded/played) and
// subscribes to its own playerStateStream. pause() with no track loaded
// (_currentHandle == null) short-circuits inside SoLoudCrossfadeController
// before any native/platform-channel call, so it's safe to await here. This
// does NOT cover actual audio output/native pause behavior — that's
// validated live via on-device QA.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio_service.dart';

void main() {
  group('AudioPlayerService.pause — isUserAction flag', () {
    test('pause(isUserAction: false) does NOT mark isPausedByUser', () async {
      final service = AudioPlayerService();

      expect(service.isPausedByUser, isFalse);

      await service.pause(isUserAction: false);

      expect(
        service.isPausedByUser,
        isFalse,
        reason:
            'a system pause (e.g. "no active playlist to play") must not '
            'masquerade as a manual pause, or the next scheduled playlist '
            'activation will silently fail to auto-play (bugs 59/65)',
      );
    });

    test('pause() with default args marks isPausedByUser true', () async {
      final service = AudioPlayerService();

      await service.pause();

      expect(service.isPausedByUser, isTrue);
    });

    test('pause(isUserAction: true) explicitly marks isPausedByUser true', () async {
      final service = AudioPlayerService();

      await service.pause(isUserAction: true);

      expect(service.isPausedByUser, isTrue);
    });
  });
}
