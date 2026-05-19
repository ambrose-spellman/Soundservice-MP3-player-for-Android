// Tests for Fix 3: forceReinit on playlist switch (hum prevention)
//
// Root cause of the hum bug:
//   _setPlaylistInternal used to call pause()+stop()+disposeSource()+loadFile()+play()
//   in quick succession. Between disposeSource() and loadFile(), the miniaudio/WASAPI
//   mixing thread could still be reading the freed AudioSource memory — stale pointer
//   → garbage audio (hum). The hum persisted until a full engine reinit.
//
// Fix:
//   Replace pause()+stop() with _audioPlayer.forceReinit() at the top of
//   _setPlaylistInternal. forceReinit() nulls all handles BEFORE calling deinit(),
//   so the WASAPI thread has nothing to read from freed memory.
//   _ensureInitialized() in the subsequent setSource() brings the engine back clean.
//
// What these tests verify (pure-Dart, no SoLoud):
//   • forceReinit state contract: all handles+sources cleared, engine marked un-inited
//   • forceReinit clears nextSource too (unlike stop(), which only clears current)
//   • forceReinit is idempotent: safe when engine was never initialised
//   • After forceReinit the engine re-initialises on the next setSource call
//   • Calling stop() before forceReinit is a no-op (already null)
//   • Multiple successive playlist switches each start from a clean slate
//   • forceReinit during active crossfade also clears the next-handle

import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Pure-Dart simulation of SoLoudCrossfadeController state
// (mirrors the fields that forceReinit touches)
// ─────────────────────────────────────────────────────────────────────────────

class _FakeHandle {
  final int id;
  const _FakeHandle(this.id);
}

class _FakeSource {
  final String path;
  const _FakeSource(this.path);
}

/// Simulates the state managed by SoLoudCrossfadeController.
/// Mirrors the exact fields that forceReinit() clears.
class _FakeControllerState {
  _FakeHandle? currentHandle;
  _FakeSource? currentSource;
  String? currentSourceUri;

  _FakeHandle? nextHandle;
  _FakeSource? nextSource;
  String? nextSourceUri;

  bool isInitialized = false;
  bool isPlaying = false;
  bool isPaused = false;
  bool isCrossfading = false;
  bool isChangingSource = false;
  int deinitCalls = 0;

  // ── simulate setSource(path) ──────────────────────────────────────────────
  // Mirrors: _ensureInitialized → loadFile → _currentSource = newSource
  void setSource(String path) {
    if (!isInitialized) {
      isInitialized = true; // _ensureInitialized() reinits the engine
    }
    isChangingSource = true;
    currentHandle = null; // stop old handle
    if (currentSource != null) {
      // disposeSource — safe because forceReinit already nulled it on switch
      currentSource = null;
    }
    currentSource = _FakeSource(path);
    currentSourceUri = path;
    isChangingSource = false;
  }

  // ── simulate play() ───────────────────────────────────────────────────────
  void play() {
    if (currentSource == null) return;
    currentHandle = _FakeHandle(currentSource.hashCode);
    isPlaying = true;
    isPaused = false;
  }

  // ── simulate pause() ─────────────────────────────────────────────────────
  void pause() {
    isPaused = true;
    isPlaying = false;
  }

  // ── simulate stop() ──────────────────────────────────────────────────────
  // Mirrors controller stop(): clears handle, leaves source intact.
  void stop() {
    currentHandle = null;
    isPlaying = false;
    isPaused = false;
    // nextHandle only cleared if _isCrossfading
    if (isCrossfading && nextHandle != null) {
      nextHandle = null;
    }
    // currentSource intentionally NOT cleared — mirrors the real stop()
  }

  // ── simulate forceReinit() ────────────────────────────────────────────────
  // Mirrors the real forceReinit() exactly:
  //   1. Null handles BEFORE deinit (stale pointers → hum if engine still running)
  //   2. Null sources
  //   3. Reset flags
  //   4. deinit()
  //   5. isInitialized = false
  void forceReinit() {
    currentHandle = null;      // ← cleared BEFORE deinit
    nextHandle = null;         // ← cleared BEFORE deinit
    currentSource = null;
    nextSource = null;
    nextSourceUri = null;
    isCrossfading = false;
    isChangingSource = false;
    isPlaying = false;
    isPaused = false;

    deinitCalls++;             // simulates _soloud.deinit()
    isInitialized = false;     // engine down until next _ensureInitialized
  }

  // ── simulate prepareNextTrack(path) ──────────────────────────────────────
  void prepareNextTrack(String path) {
    nextSource = _FakeSource(path);
    nextSourceUri = path;
  }

  // ── simulate executeCrossfade start ──────────────────────────────────────
  void startCrossfade() {
    if (nextSource == null) return;
    nextHandle = _FakeHandle(nextSource.hashCode);
    isCrossfading = true;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Helper: simulate _setPlaylistInternal sequence with the fix applied
// ─────────────────────────────────────────────────────────────────────────────

/// Simulates the fixed _setPlaylistInternal(newTrackPath):
///   forceReinit() → setSource(newTrackPath) → play()
void simulatePlaylistSwitch(
  _FakeControllerState ctrl,
  String newTrackPath,
) {
  ctrl.forceReinit();
  ctrl.setSource(newTrackPath);
  ctrl.play();
}

/// Simulates the OLD (buggy) _setPlaylistInternal(newTrackPath):
///   pause() → stop() → disposeSource+loadFile=setSource → play()
///
/// Used in contrast tests to show what forceReinit uniquely fixes.
void simulatePlaylistSwitchOld(
  _FakeControllerState ctrl,
  String newTrackPath,
) {
  if (ctrl.isPlaying) ctrl.pause();
  ctrl.stop();
  // In old code: disposeSource(currentSource) then loadFile(newPath)
  // setSource() does both:
  ctrl.setSource(newTrackPath);
  ctrl.play();
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // Fix 3 — forceReinit state contract
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 3 — forceReinit: state contract', () {
    test('clears current handle and source', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      expect(ctrl.currentHandle, isNotNull);
      expect(ctrl.currentSource, isNotNull);

      ctrl.forceReinit();

      expect(ctrl.currentHandle, isNull,
          reason: 'handle must be null before WASAPI thread can read freed memory');
      expect(ctrl.currentSource, isNull);
      expect(ctrl.isPlaying, isFalse);
      expect(ctrl.isPaused, isFalse);
      expect(ctrl.isInitialized, isFalse);
    });

    test('clears nextHandle and nextSource (crossfade preload)', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3')
        ..startCrossfade();

      expect(ctrl.nextHandle, isNotNull);
      expect(ctrl.nextSource, isNotNull);
      expect(ctrl.isCrossfading, isTrue);

      ctrl.forceReinit();

      expect(ctrl.nextHandle, isNull);
      expect(ctrl.nextSource, isNull);
      expect(ctrl.nextSourceUri, isNull);
      expect(ctrl.isCrossfading, isFalse);
    });

    test('clears preloaded nextSource even when crossfade not yet started', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3'); // preloaded but crossfade not started

      expect(ctrl.nextSource, isNotNull);
      expect(ctrl.nextHandle, isNull); // handle created only at executeCrossfade()

      ctrl.forceReinit();

      expect(ctrl.nextSource, isNull,
          reason: 'preloaded source must be freed to avoid memory leak on switch');
      expect(ctrl.nextHandle, isNull);
    });

    test('marks engine as not initialized → next setSource() triggers reinit', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl.forceReinit();
      expect(ctrl.isInitialized, isFalse);

      // setSource() calls _ensureInitialized() which reinits engine
      ctrl.setSource('/cache/b.mp3');
      expect(ctrl.isInitialized, isTrue,
          reason: 'engine re-initialized by setSource via _ensureInitialized()');
    });

    test('deinit() called exactly once per forceReinit', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl.forceReinit();
      expect(ctrl.deinitCalls, 1);

      // Second switch
      ctrl.setSource('/cache/b.mp3');
      ctrl.play();
      ctrl.forceReinit();
      expect(ctrl.deinitCalls, 2);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // Fix 3 — forceReinit vs stop(): what stop() misses
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 3 — forceReinit vs stop(): critical differences', () {
    test('stop() leaves currentSource alive; forceReinit() nulls it', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      // OLD behaviour: stop() before setSource
      ctrl.stop();
      expect(ctrl.currentSource, isNotNull,
          reason: 'stop() does NOT free source — WASAPI thread can still read it');

      // Fix: forceReinit() frees source before engine deinit
      final ctrl2 = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl2.forceReinit();
      expect(ctrl2.currentSource, isNull,
          reason: 'forceReinit() clears source before deinit → no stale pointer');
    });

    test('stop() does not clear nextSource when not crossfading', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3'); // preloaded, isCrossfading still false

      ctrl.stop(); // OLD: stop() only clears nextHandle if isCrossfading
      expect(ctrl.nextSource, isNotNull,
          reason: 'old stop() misses nextSource when crossfade not yet started');

      // Fix: forceReinit always clears nextSource
      final ctrl2 = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3');

      ctrl2.forceReinit();
      expect(ctrl2.nextSource, isNull);
    });

    test('stop() keeps engine initialized; forceReinit() deinits it', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl.stop();
      expect(ctrl.isInitialized, isTrue,
          reason: 'stop() keeps engine running — WASAPI thread stays active');

      final ctrl2 = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl2.forceReinit();
      expect(ctrl2.isInitialized, isFalse,
          reason: 'forceReinit() shuts engine — no WASAPI thread reading freed memory');
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // Fix 3 — idempotency and safety
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 3 — forceReinit: idempotency and safety', () {
    test('safe on cold start (engine never initialised)', () {
      final ctrl = _FakeControllerState(); // isInitialized=false, all null
      expect(() => ctrl.forceReinit(), returnsNormally,
          reason: 'forceReinit is safe when engine was never started');
      expect(ctrl.isInitialized, isFalse);
      expect(ctrl.currentHandle, isNull);
    });

    test('idempotent: two successive forceReinit calls are safe', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      ctrl.forceReinit();
      expect(() => ctrl.forceReinit(), returnsNormally);
      expect(ctrl.isInitialized, isFalse);
      expect(ctrl.currentHandle, isNull);
      expect(ctrl.deinitCalls, 2);
    });

    test('stop() before forceReinit is redundant but safe (no double-free)', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      // The second _audioPlayer.stop() in _setPlaylistInternal line 983
      // runs after forceReinit — all handles already null, no side-effects
      ctrl.stop();           // handle → null (handle was valid)
      ctrl.forceReinit();    // all state → null, deinit
      expect(ctrl.currentHandle, isNull);
      expect(ctrl.currentSource, isNull);
      expect(ctrl.isInitialized, isFalse);
      expect(ctrl.deinitCalls, 1);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // Fix 3 — full playlist switch sequence
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 3 — full playlist switch sequence', () {
    test('new track plays correctly after forceReinit', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/track-a.mp3')
        ..play();

      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.currentSourceUri, '/cache/track-a.mp3');

      simulatePlaylistSwitch(ctrl, '/cache/track-b.mp3');

      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.currentSourceUri, '/cache/track-b.mp3');
      expect(ctrl.isInitialized, isTrue); // reinited by setSource
      expect(ctrl.currentHandle, isNotNull);
    });

    test('three successive playlist switches each start clean', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play();

      simulatePlaylistSwitch(ctrl, '/cache/b.mp3');
      expect(ctrl.deinitCalls, 1);
      expect(ctrl.currentSourceUri, '/cache/b.mp3');

      simulatePlaylistSwitch(ctrl, '/cache/c.mp3');
      expect(ctrl.deinitCalls, 2);
      expect(ctrl.currentSourceUri, '/cache/c.mp3');

      simulatePlaylistSwitch(ctrl, '/cache/d.mp3');
      expect(ctrl.deinitCalls, 3);
      expect(ctrl.currentSourceUri, '/cache/d.mp3');

      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.nextSource, isNull, reason: 'each switch clears preloaded next');
    });

    test('switch during crossfade preparation clears both current and next state', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3'); // pre-load done, crossfade not yet

      simulatePlaylistSwitch(ctrl, '/cache/c.mp3'); // schedule-driven switch

      expect(ctrl.currentSourceUri, '/cache/c.mp3');
      expect(ctrl.nextSource, isNull,
          reason: 'forceReinit clears stale preloaded source mid-crossfade-prep');
      expect(ctrl.nextHandle, isNull);
      expect(ctrl.isPlaying, isTrue);
    });

    test('switch during active crossfade clears both handles', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..prepareNextTrack('/cache/b.mp3')
        ..startCrossfade(); // nextHandle now active at vol=0

      expect(ctrl.isCrossfading, isTrue);
      expect(ctrl.nextHandle, isNotNull);

      simulatePlaylistSwitch(ctrl, '/cache/c.mp3');

      // Both handles cleared — no ghost voice producing hum
      expect(ctrl.nextHandle, isNull);
      expect(ctrl.isCrossfading, isFalse);
      expect(ctrl.currentSourceUri, '/cache/c.mp3');
    });

    test('switch from paused state reinits and plays new track', () {
      final ctrl = _FakeControllerState()
        ..isInitialized = true
        ..setSource('/cache/a.mp3')
        ..play()
        ..pause();

      expect(ctrl.isPlaying, isFalse);
      expect(ctrl.isPaused, isTrue);

      simulatePlaylistSwitch(ctrl, '/cache/b.mp3');

      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.isPaused, isFalse);
      expect(ctrl.currentSourceUri, '/cache/b.mp3');
    });

    test('switch on cold engine (no track playing) is safe', () {
      final ctrl = _FakeControllerState(); // never initialised
      expect(() => simulatePlaylistSwitch(ctrl, '/cache/a.mp3'), returnsNormally);
      expect(ctrl.isPlaying, isTrue);
      expect(ctrl.currentSourceUri, '/cache/a.mp3');
    });
  });
}
