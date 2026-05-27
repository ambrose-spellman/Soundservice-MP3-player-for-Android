/// Decides when to auto-start playback at launch — event-driven on readiness.
///
/// Fixes Bug 3 (first launch stays paused ~50% of the time): the old flow armed
/// a one-shot `Completer` with a 10 s timeout, so if the first track wasn't
/// ready in time (cold-start I/O, SoLoud init race, first track still
/// downloading), it gave up and never auto-played — even once the track became
/// ready a moment later.
///
/// This controller instead keeps the auto-start *intent* alive and fires play()
/// exactly once the moment the track becomes ready, as long as the user has not
/// taken manual control (pause) and there are active playlists. The integration
/// calls [onStateChanged] from every readiness/pause signal (track initialized,
/// download-complete, queue auto-start, user pause/resume).
///
/// Pure, deterministic, no I/O — fully unit-testable.
class StartupAutoplay {
  bool _wantAutoplay = false;
  bool _fired = false;

  /// True while an auto-start is still pending (armed and not yet fired).
  bool get pending => _wantAutoplay && !_fired;

  /// Arm auto-start at init. Gated by schedule/user state:
  ///  - no active playlists → nothing to play, stay idle;
  ///  - user already paused → respect it.
  void arm({required bool hasActivePlaylists, required bool isPausedByUser}) {
    _wantAutoplay = hasActivePlaylists && !isPausedByUser;
    _fired = false;
  }

  /// Cancel any pending auto-start (e.g. logout, playlists became empty).
  void cancel() {
    _wantAutoplay = false;
  }

  /// Feed every readiness / pause-state change. Returns true EXACTLY ONCE — the
  /// moment playback should start. Returns false while still waiting (not ready)
  /// instead of giving up, which is the actual Bug 3 fix.
  ///
  ///  - user paused → intent cancelled, never fires;
  ///  - not armed or already fired → false;
  ///  - track not ready yet → false (keep waiting);
  ///  - armed + ready + not paused → true, once.
  bool onStateChanged({
    required bool trackReady,
    required bool isPausedByUser,
  }) {
    if (isPausedByUser) {
      // User took manual control → drop the pending auto-start entirely.
      _wantAutoplay = false;
      return false;
    }
    if (!_wantAutoplay || _fired) return false;
    if (!trackReady) return false; // not ready — keep the intent alive
    _fired = true;
    return true;
  }
}
