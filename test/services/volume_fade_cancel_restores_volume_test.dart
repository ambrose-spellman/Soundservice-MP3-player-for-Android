// Regression tests for VolumeFadeController.cancelFadeOut()/cancelFadeIn()
// (bug 64 — track plays silently after an ad/network-restore transition;
// nudging the volume slider "fixed" it).
//
// cancelFadeOut()/cancelFadeIn() used to just cancel the pending Timer and
// flip the isFadingOut/isFadingIn flag, leaving the player's actual volume
// wherever the 60-step fade loop had last set it — e.g. cancelled two steps
// into a fade-out and the player is stuck at ~95% faded-down volume forever,
// since nothing else ever revisits volume until the user manually touches
// the slider. The fix adds _restoreNormalVolume(), called from both cancel
// methods (still gated behind the existing `if (_state.isFadingOut)` /
// `if (_state.isFadingIn)` check — cancelling when nothing is fading must
// stay a no-op).
//
// AudioServiceState(SoLoudCrossfadeController()) is safe to construct
// directly per this repo's established pattern (see
// commercial_playback_manager_guards_test.dart). SoLoudCrossfadeController's
// setVolume() only touches native SoLoud when a track handle exists
// (_currentHandle != null); with no track ever loaded here, setVolume() is a
// pure in-memory write to its _volume field, readable back via `.volume` —
// so we can assert on it directly without touching real audio. This does NOT
// cover the actual native SoLoud crossfade volume ramp — that's validated
// live via on-device QA.
//
// Timing note: fadeIn()/fadeOut() are async functions that run synchronously
// up to their first `await` (the very first step's `await completer.future`)
// before yielding. That first step already flips isFadingIn/isFadingOut to
// true and performs the step-0 setVolume() call, so calling cancelFadeIn()/
// cancelFadeOut() immediately after firing (not awaiting) fadeIn()/fadeOut()
// reliably interrupts mid-fade without needing fake_async or real delays.
// The interrupted fade's Future is deliberately left un-awaited (cancelling
// its Timer means it never completes) — that's pre-existing behavior, not
// something this fix changed.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio/audio_service_state.dart';
import 'package:sound_service/services/audio/controllers/soloud_crossfade_controller.dart';
import 'package:sound_service/services/audio/controllers/volume_fade_controller.dart';

void main() {
  late AudioServiceState state;
  late VolumeFadeController controller;

  setUp(() {
    state = AudioServiceState(SoLoudCrossfadeController());
    state.normalVolume = 0.8;
    controller = VolumeFadeController(state);
  });

  group('cancelFadeOut', () {
    test('cancelling mid-fade restores normalVolume', () {
      // Fire (don't await) — runs synchronously up to the first await,
      // leaving isFadingOut=true and volume already stepped down.
      // ignore: unawaited_futures
      controller.fadeOut(const Duration(seconds: 5));
      expect(state.isFadingOut, isTrue);

      controller.cancelFadeOut();

      expect(state.isFadingOut, isFalse);
      expect(state.audioPlayer.volume, state.normalVolume);
    });

    test('cancelling when nothing is fading is a no-op (does not touch volume)', () {
      state.audioPlayer.setVolume(0.3);
      expect(state.isFadingOut, isFalse);

      controller.cancelFadeOut();

      expect(
        state.audioPlayer.volume,
        0.3,
        reason: 'cancel with nothing in-flight must not call setVolume at all',
      );
    });
  });

  group('cancelFadeIn', () {
    test('cancelling mid-fade restores normalVolume', () {
      // ignore: unawaited_futures
      controller.fadeIn(const Duration(seconds: 5));
      expect(state.isFadingIn, isTrue);

      controller.cancelFadeIn();

      expect(state.isFadingIn, isFalse);
      expect(state.audioPlayer.volume, state.normalVolume);
    });

    test('cancelling when nothing is fading is a no-op (does not touch volume)', () {
      state.audioPlayer.setVolume(0.3);
      expect(state.isFadingIn, isFalse);

      controller.cancelFadeIn();

      expect(
        state.audioPlayer.volume,
        0.3,
        reason: 'cancel with nothing in-flight must not call setVolume at all',
      );
    });
  });
}
