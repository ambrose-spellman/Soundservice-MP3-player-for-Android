import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio/startup_autoplay.dart';

void main() {
  group('StartupAutoplay — Bug 3: first-launch auto-play', () {
    test('track ready immediately → fires once', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isTrue);
    });

    test('THE FIX: track becomes ready LATER → still fires (no give-up)', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      // First readiness signal: track not ready yet (still downloading / loading).
      expect(s.onStateChanged(trackReady: false, isPausedByUser: false), isFalse);
      expect(s.pending, isTrue); // intent kept alive — unlike the old timeout
      // A later signal once the track initialized → now it plays.
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isTrue);
    });

    test('fires EXACTLY once across many signals', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      var fires = 0;
      for (var i = 0; i < 5; i++) {
        if (s.onStateChanged(trackReady: true, isPausedByUser: false)) fires++;
      }
      expect(fires, 1);
      expect(s.pending, isFalse);
    });

    test('no active playlists → never fires', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: false, isPausedByUser: false);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isFalse);
      expect(s.pending, isFalse);
    });

    test('user paused at init → never fires', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: true);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: true), isFalse);
    });

    test('user pauses while waiting for readiness → intent cancelled', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      expect(s.onStateChanged(trackReady: false, isPausedByUser: false), isFalse);
      // User pauses before the track became ready.
      expect(s.onStateChanged(trackReady: false, isPausedByUser: true), isFalse);
      expect(s.pending, isFalse);
      // Even when the track later becomes ready, we do NOT override the user.
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isFalse);
    });

    test('ready → not ready → ready: fires only at the first ready', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isTrue);
      // Spurious not-ready/ready churn afterwards must not re-fire.
      expect(s.onStateChanged(trackReady: false, isPausedByUser: false), isFalse);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isFalse);
    });

    test('cancel() drops a pending auto-start', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      s.cancel();
      expect(s.pending, isFalse);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isFalse);
    });

    test('re-arm resets a previously fired controller', () {
      final s = StartupAutoplay()
        ..arm(hasActivePlaylists: true, isPausedByUser: false);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isTrue);
      // New session / playlist swap re-arms.
      s.arm(hasActivePlaylists: true, isPausedByUser: false);
      expect(s.pending, isTrue);
      expect(s.onStateChanged(trackReady: true, isPausedByUser: false), isTrue);
    });
  });
}
