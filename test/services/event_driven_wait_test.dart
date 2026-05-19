// Tests for event-driven Completer-based waiting (no polling loops).
//
// Covers:
//   _notifyCompletors()       — fires Completers based on current state
//   _waitForFirstTracks()     — waits for N tracks without polling
//   _waitForTrackInitialization() — waits for currentTrack without polling
//
// Root problem these replace:
//   Old code polled every 200ms for up to 10 minutes. On slow/fast networks
//   this created a race: the stall-detector (60s timeout) fired "offline"
//   even while downloads were running because preloadAllPlaylists() never
//   set _isDownloading=true.
//
// New design: ScheduleService.notifyListeners() → _onScheduleServiceChanged()
//   → _notifyCompletors() → Completer.complete() when condition is met.
//   No timers, no polling, no fixed timeouts — resolves exactly when ready.
//
// Tests use pure-Dart replica classes — no Flutter/SoLoud/ScheduleService.

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Replica of the relevant AppProvider + ScheduleService state
// ─────────────────────────────────────────────────────────────────────────────

class _FakeState {
  // ScheduleService-side
  int minTracksBeforePlay = 2;
  bool isPreloading = false;
  bool isDownloading = false;
  String? currentTrack;

  // AppProvider-side
  bool isLoadingFirstTracks = true;
  bool isOfflineNoTracks = false;
  int firstTracksDownloaded = 0;
  int firstTracksTotal = 0;

  // Completers
  Completer<void>? tracksReadyCompleter;
  Completer<void>? trackInitCompleter;

  // Mega-playlist (the authoritative "tracks are ready" signal)
  List<String> megaPlaylistTracks = [];

  int countDownloadedTracks() {
    if (megaPlaylistTracks.isNotEmpty) return megaPlaylistTracks.length;
    return firstTracksDownloaded;
  }

  /// Exact replica of AppProvider._notifyCompletors()
  void notifyCompletors() {
    final tc = tracksReadyCompleter;
    if (tc != null && !tc.isCompleted) {
      if (!isLoadingFirstTracks) {
        tc.complete();
        return;
      }

      final target = minTracksBeforePlay;
      firstTracksTotal = target;
      firstTracksDownloaded = countDownloadedTracks().clamp(0, target);

      if (firstTracksDownloaded >= target) {
        tc.complete();
      } else if (!isPreloading && !isDownloading) {
        isOfflineNoTracks = megaPlaylistTracks.isEmpty;
        tc.complete();
      }
    }

    final ic = trackInitCompleter;
    if (ic != null && !ic.isCompleted) {
      if (currentTrack != null) ic.complete();
    }
  }

  /// Exact replica of AppProvider._waitForFirstTracks()
  Future<void> waitForFirstTracks() async {
    if (!isLoadingFirstTracks) return;
    final target = minTracksBeforePlay;
    firstTracksTotal = target;
    firstTracksDownloaded = countDownloadedTracks().clamp(0, target);
    if (firstTracksDownloaded >= target) return;
    tracksReadyCompleter = Completer<void>();
    try {
      await tracksReadyCompleter!.future;
    } finally {
      tracksReadyCompleter = null;
    }
  }

  /// Exact replica of AppProvider._waitForTrackInitialization()
  Future<void> waitForTrackInitialization({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (currentTrack != null) return;
    trackInitCompleter = Completer<void>();
    try {
      await trackInitCompleter!.future.timeout(
        timeout,
        onTimeout: () {},
      );
    } finally {
      trackInitCompleter = null;
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── notifyCompletors — _tracksReadyCompleter ──────────────────────────────
  group('notifyCompletors — tracksReadyCompleter', () {
    test('completes when megaPlaylistTracks.length >= target', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true; // still downloading
      s.tracksReadyCompleter = Completer<void>();
      final future = s.tracksReadyCompleter!.future;

      // Simulate: 2 tracks arrive via megaPlaylist
      s.megaPlaylistTracks = ['a', 'b'];
      s.notifyCompletors();

      await expectLater(future, completes);
    });

    test('does NOT complete while downloading and not enough tracks', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 3
        ..isPreloading = true
        ..isDownloading = false
        ..megaPlaylistTracks = ['a'];
      s.tracksReadyCompleter = Completer<void>();

      s.notifyCompletors();

      // Completer still open
      expect(s.tracksReadyCompleter!.isCompleted, isFalse);
    });

    test('does NOT complete while isDownloading=true even with no tracks', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = false
        ..isDownloading = true
        ..megaPlaylistTracks = [];
      s.tracksReadyCompleter = Completer<void>();

      s.notifyCompletors();

      expect(s.tracksReadyCompleter!.isCompleted, isFalse);
    });

    test('completes with offline detection when !isPreloading && !isDownloading',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = false
        ..isDownloading = false
        ..megaPlaylistTracks = [];
      s.tracksReadyCompleter = Completer<void>();
      final future = s.tracksReadyCompleter!.future;

      s.notifyCompletors();

      await expectLater(future, completes);
      expect(s.isOfflineNoTracks, isTrue,
          reason: 'Empty megaPlaylist + no active downloads → offline');
    });

    test('isOfflineNoTracks=false when megaPlaylist non-empty despite no active downloads',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 5
        ..isPreloading = false
        ..isDownloading = false
        ..megaPlaylistTracks = ['a', 'b', 'c']; // < 5 but not empty
      s.tracksReadyCompleter = Completer<void>();

      s.notifyCompletors();

      // Completed because !isPreloading && !isDownloading
      expect(s.tracksReadyCompleter!.isCompleted, isTrue);
      expect(s.isOfflineNoTracks, isFalse,
          reason: 'megaPlaylist non-empty → not offline, just fewer tracks than target');
    });

    test('completes on external cancellation (!isLoadingFirstTracks)', () async {
      final s = _FakeState()
        ..isLoadingFirstTracks = false; // flag cleared externally
      s.tracksReadyCompleter = Completer<void>();
      final future = s.tracksReadyCompleter!.future;

      s.notifyCompletors();

      await expectLater(future, completes);
    });

    test('does nothing when tracksReadyCompleter is null', () {
      final s = _FakeState()..megaPlaylistTracks = ['a', 'b', 'c'];
      s.tracksReadyCompleter = null;

      // Must not throw
      expect(() => s.notifyCompletors(), returnsNormally);
    });

    test('does nothing when completer is already completed', () async {
      final s = _FakeState()..megaPlaylistTracks = ['a', 'b'];
      s.tracksReadyCompleter = Completer<void>()..complete();

      // Must not throw "Future already completed"
      expect(() => s.notifyCompletors(), returnsNormally);
    });

    test('updates firstTracksDownloaded and firstTracksTotal on each call',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 5
        ..isPreloading = true;
      s.tracksReadyCompleter = Completer<void>();

      s.megaPlaylistTracks = ['a', 'b'];
      s.notifyCompletors();

      expect(s.firstTracksTotal, equals(5));
      expect(s.firstTracksDownloaded, equals(2));
    });

    test('firstTracksDownloaded is clamped to target', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true
        ..megaPlaylistTracks = ['a', 'b', 'c', 'd', 'e']; // 5, target=2
      s.tracksReadyCompleter = Completer<void>();

      s.notifyCompletors();

      expect(s.firstTracksDownloaded, equals(2),
          reason: 'Clamped to minTracksBeforePlay');
    });
  });

  // ── notifyCompletors — _trackInitCompleter ────────────────────────────────
  group('notifyCompletors — trackInitCompleter', () {
    test('completes when currentTrack is set', () async {
      final s = _FakeState()..currentTrack = 'track-1';
      s.trackInitCompleter = Completer<void>();
      final future = s.trackInitCompleter!.future;

      s.notifyCompletors();

      await expectLater(future, completes);
    });

    test('does NOT complete when currentTrack is null', () {
      final s = _FakeState()..currentTrack = null;
      s.trackInitCompleter = Completer<void>();

      s.notifyCompletors();

      expect(s.trackInitCompleter!.isCompleted, isFalse);
    });

    test('does nothing when trackInitCompleter is null', () {
      final s = _FakeState()..currentTrack = 'track-1';
      s.trackInitCompleter = null;

      expect(() => s.notifyCompletors(), returnsNormally);
    });

    test('tracksReady and trackInit completers are independent', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..megaPlaylistTracks = ['a', 'b']
        ..currentTrack = null;
      s.tracksReadyCompleter = Completer<void>();
      s.trackInitCompleter = Completer<void>();

      s.notifyCompletors();

      // Tracks ready → completed
      expect(s.tracksReadyCompleter!.isCompleted, isTrue);
      // Track init → still waiting
      expect(s.trackInitCompleter!.isCompleted, isFalse);
    });
  });

  // ── waitForFirstTracks ────────────────────────────────────────────────────
  group('waitForFirstTracks', () {
    test('fast-path: returns immediately when isLoadingFirstTracks=false',
        () async {
      final s = _FakeState()..isLoadingFirstTracks = false;
      await s.waitForFirstTracks(); // must return without creating Completer
      expect(s.tracksReadyCompleter, isNull);
    });

    test('fast-path: returns immediately when enough tracks already downloaded',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..megaPlaylistTracks = ['a', 'b'];
      await s.waitForFirstTracks();
      expect(s.tracksReadyCompleter, isNull);
    });

    test('waits until notifyCompletors fires (tracks become ready)', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true;

      bool done = false;
      final waitFuture = s.waitForFirstTracks().then((_) => done = true);

      // Give async event loop a tick
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse, reason: 'Still waiting — no tracks yet');

      // Simulate tracks arriving
      s.megaPlaylistTracks = ['a', 'b'];
      s.notifyCompletors();

      await waitFuture;
      expect(done, isTrue);
    });

    test('tracksReadyCompleter is null after completion (finally cleanup)',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = false
        ..isDownloading = false;

      final waitFuture = s.waitForFirstTracks();
      // Immediately fire offline detection
      s.notifyCompletors();
      await waitFuture;

      expect(s.tracksReadyCompleter, isNull,
          reason: 'finally block must clear the completer');
    });

    test('resolves via external cancellation (flag cleared after wait started)',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 5
        ..isPreloading = true;

      bool done = false;
      final waitFuture = s.waitForFirstTracks().then((_) => done = true);

      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);

      // External cancellation: onPlaylistReadyWithTwoTracks cleared the flag
      s.isLoadingFirstTracks = false;
      s.notifyCompletors();

      await waitFuture;
      expect(done, isTrue);
    });

    test('multiple notifyCompletors calls — completes exactly once', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true;

      final waitFuture = s.waitForFirstTracks();

      s.megaPlaylistTracks = ['a', 'b'];
      s.notifyCompletors();
      // Second call must not throw
      s.notifyCompletors();

      await expectLater(waitFuture, completes);
    });
  });

  // ── waitForTrackInitialization ────────────────────────────────────────────
  group('waitForTrackInitialization', () {
    test('fast-path: returns immediately when currentTrack is set', () async {
      final s = _FakeState()..currentTrack = 'track-42';
      await s.waitForTrackInitialization();
      expect(s.trackInitCompleter, isNull);
    });

    test('waits until currentTrack is set via notifyCompletors', () async {
      final s = _FakeState()..currentTrack = null;

      bool done = false;
      final waitFuture =
          s.waitForTrackInitialization().then((_) => done = true);

      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);

      s.currentTrack = 'track-1';
      s.notifyCompletors();

      await waitFuture;
      expect(done, isTrue);
    });

    test('trackInitCompleter is null after completion (finally cleanup)',
        () async {
      final s = _FakeState()..currentTrack = null;

      final waitFuture = s.waitForTrackInitialization();
      s.currentTrack = 'track-7';
      s.notifyCompletors();
      await waitFuture;

      expect(s.trackInitCompleter, isNull,
          reason: 'finally block must clear the completer');
    });

    test('times out after specified duration when no track arrives', () async {
      final s = _FakeState()..currentTrack = null;

      final stopwatch = Stopwatch()..start();
      await s.waitForTrackInitialization(
        timeout: const Duration(milliseconds: 50),
      );
      stopwatch.stop();

      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(40),
          reason: 'Should wait ~50ms');
      expect(s.trackInitCompleter, isNull,
          reason: 'finally block clears completer even on timeout');
    });

    test('timeout does NOT set isOfflineNoTracks (only tracks-ready path does)',
        () async {
      final s = _FakeState()..currentTrack = null;
      await s.waitForTrackInitialization(
        timeout: const Duration(milliseconds: 20),
      );
      expect(s.isOfflineNoTracks, isFalse);
    });
  });

  // ── End-to-end scenario ───────────────────────────────────────────────────
  group('end-to-end: startup sequence without polling', () {
    test('slow network: waits for tracks, then waits for currentTrack', () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true;

      // Step 1: start waiting for tracks
      final tracksFuture = s.waitForFirstTracks();

      await Future<void>.delayed(Duration.zero);

      // Step 2: 2 tracks download
      s.megaPlaylistTracks = ['a', 'b'];
      s.isPreloading = false;
      s.notifyCompletors();
      await tracksFuture;

      // Step 3: wait for player to load a track
      final initFuture = s.waitForTrackInitialization();
      await Future<void>.delayed(Duration.zero);

      s.currentTrack = 'track-1';
      s.notifyCompletors();
      await initFuture;

      expect(s.tracksReadyCompleter, isNull);
      expect(s.trackInitCompleter, isNull);
    });

    test('offline: preload finishes with 0 tracks → isOfflineNoTracks=true',
        () async {
      final s = _FakeState()
        ..minTracksBeforePlay = 2
        ..isPreloading = true;

      final waitFuture = s.waitForFirstTracks();

      // Preload finishes — no tracks
      s.isPreloading = false;
      s.megaPlaylistTracks = [];
      s.notifyCompletors();

      await waitFuture;
      expect(s.isOfflineNoTracks, isTrue);
    });

    test('fast start: tracks already in cache — both waits fast-path', () async {
      final s = _FakeState()
        ..isLoadingFirstTracks = false
        ..currentTrack = 'track-cached';

      final sw = Stopwatch()..start();
      await s.waitForFirstTracks();
      await s.waitForTrackInitialization();
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(10),
          reason: 'Both waits should short-circuit instantly');
    });
  });
}
