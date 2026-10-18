// Regression tests for AudioPlayerService.recoverAfterSystemResume() racing
// an in-flight track switch via _isNavigating (fix: commit 2850110).
//
// recoverAfterSystemResume() used to force-clear _isNavigating unconditionally
// and immediately on entry — meant to recover a flag stuck because sleep
// interrupted some operation's finally block. But if a REAL, currently
// executing switch (e.g. ScheduleService._switchToPlaylistImpl(), which also
// holds _isNavigating) happened to be in flight at the exact moment the
// system woke up, the blind reset ripped the flag out from under it —
// recoverAfterSystemResume() then immediately reads
// currentShuffledTracks[currentTrackIndex] and drives the engine itself,
// racing the in-flight switch for control of playback ("plays one track,
// shows another", reported specifically after waking from sleep).
//
// Fixed by waiting briefly (mirrors the existing next()/previous() pattern
// elsewhere in this file) for isNavigating to clear on its own before
// force-resetting it.
//
// AudioPlayerService() is safe to construct directly in a host-side test —
// see audio_service_pause_is_user_action_test.dart. With no playlist ever
// set, currentShuffledTracks stays empty, so recoverAfterSystemResume() hits
// its "No current track — skipping recovery" early return right after the
// wait-loop/flag-reset block, before touching any native SoLoud call — which
// means the wait-loop itself is fully exercised and timeable in isolation.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio_service.dart';

void main() {
  late AudioPlayerService service;

  setUp(() {
    service = AudioPlayerService();
  });

  group('recoverAfterSystemResume — _isNavigating race', () {
    test('does not wait at all when isNavigating is already false', () async {
      expect(service.state.isNavigating, isFalse);

      final sw = Stopwatch()..start();
      await service.recoverAfterSystemResume();
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(200),
          reason: 'nothing to wait for — must return promptly');
    });

    test('lets a real in-flight navigation finish instead of clobbering it immediately',
        () async {
      service.state.isNavigating = true;

      // Simulate a real, concurrently-executing track switch (e.g.
      // _switchToPlaylistImpl()) completing shortly after recovery starts —
      // it clears the flag itself, same as its own finally block would.
      Future.delayed(const Duration(milliseconds: 150), () {
        service.state.isNavigating = false;
      });

      final sw = Stopwatch()..start();
      await service.recoverAfterSystemResume();
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(900),
          reason: 'must notice the flag clearing quickly, not wait the full ~1s timeout');
    });

    test('force-clears isNavigating after ~1s if it never clears on its own (genuinely stuck from sleep)',
        () async {
      service.state.isNavigating = true;

      final sw = Stopwatch()..start();
      await service.recoverAfterSystemResume();
      sw.stop();

      expect(service.state.isNavigating, isFalse,
          reason: 'a genuinely stuck flag must still be force-cleared eventually');
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(900),
          reason: 'must wait out the full ~1s bounded retry before giving up');
    });
  });
}
