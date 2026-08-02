// Regression tests for CommercialPlaybackManager.playCommercials()'s
// pre-flight guards — the checks that decide whether a commercial is allowed
// to interrupt music at all, before any crossfade/native audio work starts.
//
// This does NOT cover the actual crossfade/resume mechanics (those go
// through SoLoud native calls that aren't safely exercisable in a host-side
// `flutter test` run) — that part was validated live on-device during
// migration QA (two full commercial interrupt/resume cycles, logged and
// reviewed). What *is* pure and regression-worthy is the ordering/priority
// of the guards themselves: a commercial must never double-fire while one
// is already playing, must never interrupt mid-navigation (queue
// advance()/crossfade in flight), and must never "start" against a paused
// player — silently marking isPlayingCommercial=true in any of those cases
// would wedge the queue's next real crossfade.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/commercial.dart';
import 'package:sound_service/services/audio/audio_service_state.dart';
import 'package:sound_service/services/audio/controllers/commercial_playback_manager.dart';
import 'package:sound_service/services/audio/controllers/soloud_crossfade_controller.dart';
import 'package:sound_service/services/audio/controllers/track_source_resolver.dart';
import 'package:sound_service/services/audio/controllers/volume_fade_controller.dart';

void main() {
  late AudioServiceState state;
  late CommercialPlaybackManager manager;

  const track = CommercialTrack(id: 1, url: 'http://x/1.mp3');

  setUp(() {
    state = AudioServiceState(SoLoudCrossfadeController());
    final resolver = TrackSourceResolver(state);
    manager = CommercialPlaybackManager(
      state,
      resolver,
      VolumeFadeController(state),
    );
  });

  group('playCommercials — pre-flight guards', () {
    test('returns false and does not set isPlayingCommercial when a commercial is already playing', () async {
      state.isPlayingCommercial = true;

      final result = await manager.playCommercials([track], 'ad');

      expect(result, isFalse);
      expect(state.isPlayingCommercial, isTrue, reason: 'must not be reset by the guard exit');
    });

    test('returns false when there are no commercial tracks to play', () async {
      final result = await manager.playCommercials([], 'ad');

      expect(result, isFalse);
      expect(state.isPlayingCommercial, isFalse);
    });

    test('returns false when the queue is mid-navigation (crossfade/advance in flight)', () async {
      state.isNavigating = true;

      final result = await manager.playCommercials([track], 'ad');

      expect(result, isFalse);
      expect(state.isPlayingCommercial, isFalse);
    });

    test('returns false when the player is not actually playing', () async {
      // SoLoudCrossfadeController defaults to not playing.
      final result = await manager.playCommercials([track], 'ad');

      expect(result, isFalse);
      expect(state.isPlayingCommercial, isFalse);
    });
  });
}
