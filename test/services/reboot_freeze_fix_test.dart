// Tests for three fixes to the "infinite loading after PC reboot" bug.
//
// Root cause (consistent pattern: PC shutdown at night → reboot in morning):
//
//   1. _createMegaPlaylist() launches in background from initialize().
//      If PC boots before the playlist schedule starts (e.g. boot 08:50,
//      schedule from 09:00), _createMegaPlaylist finds no active playlists
//      and returns immediately with _megaPlaylistTracks.clear().
//      buildMegaPlaylistFromCache() waits 20 s for the list to be non-empty
//      → full 20-second timeout, then continues with empty mega-playlist.
//
//   2. _selectAndSetupPlaylist() fallback path (lines ~1390-1418 in
//      app_provider.dart): when mega-playlist is recovered via
//      refreshAllPlaylistsCacheStatus() the code never set
//      _isLoadingFirstTracks = false, so _waitForFirstTracks() was entered
//      even though tracks were already available.
//
//   3. _countDownloadedTracks() ignored megaPlaylistTracks entirely and
//      relied only on getPlaylistDownloadedCount() which is reset to 0 on
//      every app start. Even after _createMegaPlaylist() finished
//      (populating megaPlaylistTracks with 50 cached tracks), the polling
//      loop in _waitForFirstTracks() saw 0 downloaded tracks and kept
//      running for up to 10 minutes.
//
//   Combined effect: user sees the OnboardingLoadingScreen for up to 10
//   minutes after every cold boot.
//
// Three fixes applied:
//
//   Fix 1 — _waitForFirstTracks() loop now re-checks _isLoadingFirstTracks
//            on every iteration: if cleared externally (e.g. by
//            onPlaylistReadyWithTwoTracks callback) the loop exits
//            immediately instead of running until the counter threshold.
//
//   Fix 2 — fallback path in _selectAndSetupPlaylist() now explicitly sets
//            _isLoadingFirstTracks = false + _firstTracksDownloaded = total
//            before returning, so _waitForFirstTracks() fast-paths out.
//
//   Fix 3 — _countDownloadedTracks() checks megaPlaylistTracks.length
//            FIRST. As soon as _createMegaPlaylist() finishes in the
//            background the polling loop immediately detects the tracks and
//            exits, regardless of whether getPlaylistDownloadedCount() has
//            been updated yet.
//
// What these tests verify (pure-Dart, no Flutter/SoLoud/ScheduleService):
//   Group 1: Fix 1 — loop respects external flag clear
//   Group 2: Fix 3 — countDownloadedTracks mega-playlist priority
//   Group 3: Fix 2 — fallback path clears loading flag
//   Group 4: integration — full reboot scenario simulation

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Pure-Dart simulation of the relevant AppProvider + ScheduleService state.
// Mirrors only the fields/methods touched by the three fixes.
// ─────────────────────────────────────────────────────────────────────────────

class _FakeScheduleState {
  /// Tracks visible after _createMegaPlaylist() finishes.
  /// Starts empty; populated asynchronously (simulates background task).
  List<String> megaPlaylistTracks = [];

  /// Simulates _playlistDownloadedCount — reset to 0 on every app start.
  final Map<int, int> _downloadedCount = {};

  int minTracksBeforePlay = 5;

  int getPlaylistDownloadedCount(int id) => _downloadedCount[id] ?? 0;
  void setPlaylistDownloadedCount(int id, int count) =>
      _downloadedCount[id] = count;
}

/// Simulates the AppProvider fields and logic relevant to the three fixes.
class _FakeAppState {
  final _FakeScheduleState schedule;

  bool isLoadingFirstTracks = true;
  int firstTracksDownloaded = 0;
  int firstTracksTotal;

  /// Playlist currently active in the player (id=-1 means mega-playlist).
  int? currentPlaylistId;

  /// Active playlist ids for the current schedule window.
  List<int> activePlaylists;

  _FakeAppState({
    required this.schedule,
    required this.firstTracksTotal,
    this.activePlaylists = const [],
    this.currentPlaylistId,
  });

  // ── Fix 3: countDownloadedTracks checks megaPlaylistTracks first ──────────
  int countDownloadedTracks() {
    // Mega-playlist is built only from verified cached files → most reliable.
    // Even if getPlaylistDownloadedCount() is still 0 (reset on start),
    // we can detect cached tracks as soon as _createMegaPlaylist() finishes.
    if (schedule.megaPlaylistTracks.isNotEmpty) {
      return schedule.megaPlaylistTracks.length;
    }

    // Fallback: use in-memory download counters.
    if (currentPlaylistId != null && currentPlaylistId != -1) {
      return schedule.getPlaylistDownloadedCount(currentPlaylistId!);
    }
    int total = 0;
    for (final id in activePlaylists) {
      total += schedule.getPlaylistDownloadedCount(id);
      if (total >= firstTracksTotal) break;
    }
    return total;
  }

  // ── Fix 1: _waitForFirstTracks — checks _isLoadingFirstTracks inside loop ─
  /// Returns the number of iterations actually executed before exit.
  Future<int> runWaitForFirstTracks({
    int maxAttempts = 3000,
    Duration pollInterval = const Duration(milliseconds: 1),
  }) async {
    if (!isLoadingFirstTracks) return 0; // fast-path

    int iterations = 0;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      // Fix 1: re-check flag on every iteration
      if (!isLoadingFirstTracks) return iterations;

      final downloaded = countDownloadedTracks();
      firstTracksDownloaded = downloaded.clamp(0, firstTracksTotal);

      if (firstTracksDownloaded >= firstTracksTotal) return iterations;

      iterations++;
      await Future.delayed(pollInterval);
    }
    return iterations; // timeout
  }

  // ── Fix 2: simulates the fallback path in _selectAndSetupPlaylist ─────────
  /// Called when mega-playlist was recovered via refreshAllPlaylistsCacheStatus.
  /// Before Fix 2: only changed _currentLoadingStage, never cleared the flag.
  /// After  Fix 2: explicitly clears _isLoadingFirstTracks.
  void applyFallbackPathWithFix() {
    // This mirrors the corrected lines 1410-1415 in app_provider.dart
    isLoadingFirstTracks = false;
    firstTracksDownloaded = firstTracksTotal;
  }

  /// Simulates the BUGGY fallback path (before Fix 2) for comparison.
  void applyFallbackPathWithoutFix() {
    // Only stage change, flag left as-is — this is the bug.
    // _currentLoadingStage = LoadingStage.ready;  (omitted — not relevant here)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── Group 1: Fix 1 — loop respects external flag clear ───────────────────
  group('Fix 1 — _waitForFirstTracks exits when flag cleared externally', () {
    test('fast-path: flag already false → 0 iterations', () async {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
      )..isLoadingFirstTracks = false;

      final iterations = await state.runWaitForFirstTracks(maxAttempts: 100);
      expect(iterations, 0,
          reason: 'Should exit immediately via fast-path check');
    });

    test('flag cleared at iteration 5 → loop exits at iteration 5', () async {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
        activePlaylists: [1],
      );

      // Simulate external clear of the flag after 5 ms
      Future.delayed(const Duration(milliseconds: 5), () {
        state.isLoadingFirstTracks = false;
      });

      final start = DateTime.now();
      await state.runWaitForFirstTracks(
        maxAttempts: 500,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      // Should have exited well before the 500-iteration timeout (500ms)
      expect(elapsed, lessThan(100),
          reason: 'Should exit within ~5ms of flag being cleared externally');
    });

    test('without fix: loop runs full timeout when flag cleared but not checked',
        () async {
      // Demonstrates the old (buggy) behavior by NOT checking the flag inside.
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
        activePlaylists: [1],
      );

      // Clear the flag early — without the fix this would be ignored
      state.isLoadingFirstTracks = false;

      // Old loop: does NOT check flag inside
      int iterations = 0;
      const maxAttempts = 10;
      for (int attempt = 0; attempt < maxAttempts; attempt++) {
        // NO check of isLoadingFirstTracks here (the bug)
        final downloaded = state.countDownloadedTracks();
        state.firstTracksDownloaded = downloaded.clamp(0, state.firstTracksTotal);
        if (state.firstTracksDownloaded >= state.firstTracksTotal) break;
        iterations++;
        await Future.delayed(const Duration(milliseconds: 1));
      }

      // Without the fix it ran all iterations (flag clear was ignored)
      expect(iterations, equals(maxAttempts),
          reason: 'Old loop ignores flag, runs to timeout');

      // With the fix (runWaitForFirstTracks) it exits at iteration 0
      state.isLoadingFirstTracks = false; // already false from above
      final fixedIterations =
          await state.runWaitForFirstTracks(maxAttempts: maxAttempts);
      expect(fixedIterations, 0,
          reason: 'Fixed loop exits immediately via fast-path');
    });

    test('tracks reach threshold → loop exits normally (no flag needed)',
        () async {
      final schedule = _FakeScheduleState();
      schedule.setPlaylistDownloadedCount(1, 0);

      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 3,
        activePlaylists: [1],
      );

      // Simulate downloads completing after 10ms
      Future.delayed(const Duration(milliseconds: 10), () {
        schedule.megaPlaylistTracks = ['a.mp3', 'b.mp3', 'c.mp3'];
      });

      await state.runWaitForFirstTracks(
        maxAttempts: 200,
        pollInterval: const Duration(milliseconds: 1),
      );

      expect(state.firstTracksDownloaded, greaterThanOrEqualTo(3));
    });
  });

  // ── Group 2: Fix 3 — countDownloadedTracks mega-playlist priority ─────────
  group('Fix 3 — countDownloadedTracks uses megaPlaylistTracks first', () {
    test('mega empty + counter 0 → returns 0', () {
      final schedule = _FakeScheduleState();
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
      );
      expect(state.countDownloadedTracks(), 0);
    });

    test('mega empty + counter has data → returns counter value', () {
      final schedule = _FakeScheduleState();
      schedule.setPlaylistDownloadedCount(1, 4);
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
      );
      expect(state.countDownloadedTracks(), 4);
    });

    test('mega has 3 tracks + counter is 0 → returns 3 (not 0)', () {
      final schedule = _FakeScheduleState()
        ..megaPlaylistTracks = ['a.mp3', 'b.mp3', 'c.mp3'];
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
      );
      // KEY: counter is still 0 (reset on boot), but mega has 3 tracks
      expect(state.countDownloadedTracks(), 3,
          reason: 'mega-playlist takes priority over zero counter');
    });

    test('mega has 10 tracks + counter has 2 → returns 10 (mega wins)', () {
      final schedule = _FakeScheduleState()
        ..megaPlaylistTracks =
            List.generate(10, (i) => 'track_$i.mp3');
      schedule.setPlaylistDownloadedCount(1, 2);
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
      );
      expect(state.countDownloadedTracks(), 10,
          reason: 'mega-playlist overrides lower counter value');
    });

    test('mega populated mid-wait → loop detects it and exits', () async {
      final schedule = _FakeScheduleState();
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
      );

      // Simulate _createMegaPlaylist() finishing after 15ms in background
      Future.delayed(const Duration(milliseconds: 15), () {
        schedule.megaPlaylistTracks =
            List.generate(5, (i) => 'track_$i.mp3');
      });

      final start = DateTime.now();
      await state.runWaitForFirstTracks(
        maxAttempts: 500,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      expect(elapsed, lessThan(100),
          reason: 'Loop should detect mega-playlist within ~15ms of it being populated');
      expect(state.firstTracksDownloaded, greaterThanOrEqualTo(5));
    });

    test('OLD behavior: counter stays 0 even with 50 mega tracks (the bug)',
        () {
      final schedule = _FakeScheduleState()
        ..megaPlaylistTracks = List.generate(50, (i) => 'track_$i.mp3');

      // OLD countDownloadedTracks (no mega-playlist check):
      int oldCount(
          _FakeScheduleState s, List<int> active, int? currentId) {
        if (currentId != null && currentId != -1) {
          return s.getPlaylistDownloadedCount(currentId);
        }
        int total = 0;
        for (final id in active) {
          total += s.getPlaylistDownloadedCount(id);
        }
        return total;
      }

      final oldResult = oldCount(schedule, [1], -1);
      expect(oldResult, 0,
          reason: 'Old code returned 0 even with 50 mega tracks');

      // New countDownloadedTracks:
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [1],
        currentPlaylistId: -1,
      );
      expect(state.countDownloadedTracks(), 50,
          reason: 'New code reads mega-playlist length correctly');
    });

    test('multiple active playlists — counter sums correctly when mega empty',
        () {
      final schedule = _FakeScheduleState();
      schedule.setPlaylistDownloadedCount(10, 3);
      schedule.setPlaylistDownloadedCount(20, 2);
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [10, 20],
      );
      expect(state.countDownloadedTracks(), 5,
          reason: 'Fallback sums across multiple active playlists');
    });
  });

  // ── Group 3: Fix 2 — fallback path clears loading flag ───────────────────
  group('Fix 2 — fallback path in _selectAndSetupPlaylist sets flag to false',
      () {
    test('with fix: flag is false after fallback path', () async {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
      )..isLoadingFirstTracks = true;

      state.applyFallbackPathWithFix();

      expect(state.isLoadingFirstTracks, false,
          reason: 'Fix 2 must clear the flag so _waitForFirstTracks fast-paths');
      expect(state.firstTracksDownloaded, equals(state.firstTracksTotal),
          reason: 'Progress counter should be at maximum after flag is cleared');
    });

    test('without fix: flag stays true → _waitForFirstTracks still runs', () {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
      )..isLoadingFirstTracks = true;

      state.applyFallbackPathWithoutFix();

      expect(state.isLoadingFirstTracks, true,
          reason: 'Bug: flag not cleared, causes unnecessary 10-min wait');
    });

    test('with fix: _waitForFirstTracks fast-paths after fallback', () async {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
      )..isLoadingFirstTracks = true;

      state.applyFallbackPathWithFix();

      // Now _waitForFirstTracks should fast-path (0 iterations)
      final iterations = await state.runWaitForFirstTracks(maxAttempts: 100);
      expect(iterations, 0,
          reason: 'Fast-path exits immediately when flag already false');
    });

    test('without fix: _waitForFirstTracks runs full timeout', () async {
      final state = _FakeAppState(
        schedule: _FakeScheduleState(),
        firstTracksTotal: 5,
        activePlaylists: [1], // counter stays 0
      )..isLoadingFirstTracks = true;

      state.applyFallbackPathWithoutFix(); // flag still true

      final start = DateTime.now();
      const maxAttempts = 10;
      final iterations = await state.runWaitForFirstTracks(
        maxAttempts: maxAttempts,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      expect(iterations, equals(maxAttempts),
          reason: 'Without fix runs all iterations (simulates 10-min timeout)');
      expect(elapsed, greaterThanOrEqualTo(maxAttempts - 2),
          reason: 'Each iteration is ~1ms so total ≥ maxAttempts ms');
    });
  });

  // ── Group 4: integration — full reboot scenario ───────────────────────────
  group('Integration — reboot scenario (boot before schedule, then starts)',
      () {
    test(
        'scenario: boot 08:50, schedule 09:00 — mega empty at start, '
        'populated at 09:00 — Fix 3 detects it quickly', () async {
      final schedule = _FakeScheduleState()..minTracksBeforePlay = 5;
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [42], // will become active at 09:00
      );

      // At boot time: _createMegaPlaylist found no active playlists → empty.
      // _waitForFirstTracks starts with mega empty and counter = 0.
      expect(state.countDownloadedTracks(), 0);

      // Simulate: schedule timer fires at 09:00, _createMegaPlaylist runs,
      // finds 50 cached tracks and populates megaPlaylistTracks.
      Future.delayed(const Duration(milliseconds: 20), () {
        schedule.megaPlaylistTracks =
            List.generate(50, (i) => 'cached_track_$i.mp3');
      });

      final start = DateTime.now();
      await state.runWaitForFirstTracks(
        maxAttempts: 1000,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      expect(elapsed, lessThan(150),
          reason: 'Fix 3: loop detects mega-playlist within ~20ms of it '
              'being populated — not 10 minutes');
      expect(state.firstTracksDownloaded, greaterThanOrEqualTo(5));
    });

    test(
        'scenario: all three fixes cooperate — '
        'flag cleared by Fix 2 → Fix 1 exits → Fix 3 not even needed',
        () async {
      final schedule = _FakeScheduleState()..minTracksBeforePlay = 5;
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [42],
      );

      // Fix 2: fallback path ran and cleared the flag
      state.applyFallbackPathWithFix();

      // Fix 1: loop fast-paths because flag is already false
      final iterations = await state.runWaitForFirstTracks(maxAttempts: 1000);

      expect(iterations, 0,
          reason: 'All three fixes cooperate: flag cleared → fast-path → '
              'no waiting at all');
    });

    test(
        'scenario: very slow HDD — buildMegaPlaylistFromCache timed out, '
        'createMegaPlaylist finishes later — Fix 3 still saves the day',
        () async {
      final schedule = _FakeScheduleState()..minTracksBeforePlay = 5;
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 5,
        activePlaylists: [42],
        currentPlaylistId: -1, // mega-playlist set as current
      );

      // Simulate: buildMegaPlaylistFromCache timed out (20s), mega is still
      // empty. _waitForFirstTracks starts. Counter = 0 (cleared on boot).
      // Later, _createMegaPlaylist finishes → populates megaPlaylistTracks.
      Future.delayed(const Duration(milliseconds: 30), () {
        // _createMegaPlaylist finally finishes after HDD warmup
        schedule.megaPlaylistTracks =
            List.generate(20, (i) => 'track_$i.mp3');
      });

      final start = DateTime.now();
      await state.runWaitForFirstTracks(
        maxAttempts: 2000,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      expect(elapsed, lessThan(200),
          reason: 'Fix 3 exits as soon as createMegaPlaylist finishes, '
              'not after the full 10-minute timeout');
      expect(state.firstTracksDownloaded, greaterThanOrEqualTo(5));
    });

    test(
        'worst case: no cached tracks, downloads needed — '
        'loop waits for preloadAllPlaylists to update counter', () async {
      final schedule = _FakeScheduleState()..minTracksBeforePlay = 3;
      final state = _FakeAppState(
        schedule: schedule,
        firstTracksTotal: 3,
        activePlaylists: [42],
      );

      // No cached tracks, no mega-playlist → must wait for downloads.
      // Simulate preloadAllPlaylists updating counter after 30ms.
      Future.delayed(const Duration(milliseconds: 30), () {
        schedule.setPlaylistDownloadedCount(42, 3);
      });

      final start = DateTime.now();
      await state.runWaitForFirstTracks(
        maxAttempts: 2000,
        pollInterval: const Duration(milliseconds: 1),
      );
      final elapsed = DateTime.now().difference(start).inMilliseconds;

      expect(elapsed, lessThan(200),
          reason: 'Even without mega-playlist, counter-based fallback works '
              'as soon as preloadAllPlaylists updates it');
      expect(state.firstTracksDownloaded, greaterThanOrEqualTo(3));
    });
  });
}
