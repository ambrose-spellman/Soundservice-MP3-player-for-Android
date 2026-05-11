// Tests for the cold-start loader freeze fix (2026-05-11).
//
// Root cause: _createMegaPlaylist() called isTrackCached() for every track
// (72+ sequential file I/O on cold FORESEE eMMC → up to 20 s at boot).
// buildMegaPlaylistFromCache had a 20-second timeout; when it fired,
// megaPlaylistTracks stayed empty and _waitForFirstTracks polled for 10 min.
//
// Two fixes:
//   Fix A — getCachedTrackIds(): ONE listdir() replaces N×isTrackCached().
//            _createMegaPlaylist() uses it for the initial cold-start build.
//   Fix B — _waitForFirstTracks(): early exit when megaPlaylistTracks is
//            already non-empty before the loop starts (covers the case where
//            buildMegaPlaylistFromCache succeeded but _isLoadingFirstTracks
//            was still true from the previous download-started callback).
//
// Tests use replica classes — no full ScheduleService/AppProvider setup needed.

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

class _Track {
  final int id;
  const _Track(this.id);
}

class _Playlist {
  final List<_Track> tracks;
  const _Playlist(this.tracks);
}

/// OLD approach: calls isTrackCached() per track — 1 async I/O per call.
Future<List<_Track>> _oldGetDownloadedTracks(
  _Playlist playlist,
  Future<bool> Function(int id) isTrackCached,
) async {
  final result = <_Track>[];
  for (final track in playlist.tracks) {
    if (await isTrackCached(track.id)) result.add(track);
  }
  return result;
}

/// NEW approach: uses pre-scanned Set<int> — pure in-memory lookup, no I/O.
List<_Track> _newGetDownloadedTracks(
  _Playlist playlist,
  Set<int> cachedIds,
) =>
    playlist.tracks.where((t) => cachedIds.contains(t.id)).toList();

// ─────────────────────────────────────────────────────────────────────────────
// Replica of _waitForFirstTracks logic
// ─────────────────────────────────────────────────────────────────────────────

class _WaitForFirstTracksRunner {
  bool isLoadingFirstTracks;
  final List<int> megaPlaylistTracks;
  final int minTracksBeforePlay;
  int iterationsRun = 0;
  bool timedOut = false;

  _WaitForFirstTracksRunner({
    required this.isLoadingFirstTracks,
    required this.megaPlaylistTracks,
    required this.minTracksBeforePlay,
  });

  /// FIXED version: exits immediately when megaPlaylistTracks is non-empty.
  Future<void> runFixed({
    int maxAttempts = 20,
    Duration pollInterval = const Duration(milliseconds: 5),
  }) async {
    if (!isLoadingFirstTracks) return; // fast-path: already done

    // FIX: if mega playlist already built from cache, no need to wait
    if (megaPlaylistTracks.isNotEmpty) return;

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      iterationsRun++;
      if (!isLoadingFirstTracks) return;
      if (megaPlaylistTracks.length >= minTracksBeforePlay) return;
      await Future.delayed(pollInterval);
    }
    timedOut = true;
  }

  /// OLD version: no early exit — polls even when tracks are already cached.
  Future<void> runOld({
    int maxAttempts = 20,
    Duration pollInterval = const Duration(milliseconds: 5),
  }) async {
    if (!isLoadingFirstTracks) return;

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      iterationsRun++;
      if (!isLoadingFirstTracks) return;
      if (megaPlaylistTracks.length >= minTracksBeforePlay) return;
      await Future.delayed(pollInterval);
    }
    timedOut = true;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── Fix A: fast playlist build via getCachedTrackIds ─────────────────────

  group('Fix A — getCachedTrackIds replaces N×isTrackCached in _createMegaPlaylist', () {
    const playlist = _Playlist([_Track(10), _Track(20), _Track(30)]);

    test('new: returns only tracks present in cachedIds', () {
      final result = _newGetDownloadedTracks(playlist, {10, 30});
      expect(result.map((t) => t.id), containsAllInOrder([10, 30]));
    });

    test('new: empty cachedIds → no tracks returned', () {
      expect(_newGetDownloadedTracks(playlist, {}), isEmpty);
    });

    test('new: all tracks cached → all returned', () {
      expect(_newGetDownloadedTracks(playlist, {10, 20, 30}).length, equals(3));
    });

    test('new: extra IDs in set (other playlists) do not cause errors', () {
      final result = _newGetDownloadedTracks(playlist, {10, 999, 888, 30});
      expect(result.map((t) => t.id).toList(), equals([10, 30]));
    });

    test('new and old produce the same result for identical input', () async {
      final cachedIds = {10, 30};
      Future<bool> isTrackCached(int id) async => cachedIds.contains(id);

      final oldResult = await _oldGetDownloadedTracks(playlist, isTrackCached);
      final newResult = _newGetDownloadedTracks(playlist, cachedIds);

      expect(
        newResult.map((t) => t.id).toSet(),
        equals(oldResult.map((t) => t.id).toSet()),
      );
    });

    test('old: calls isTrackCached() once per track (root cause of N×I/O)', () async {
      int ioCalls = 0;
      Future<bool> isTrackCached(int id) async {
        ioCalls++;
        return true;
      }
      await _oldGetDownloadedTracks(playlist, isTrackCached);
      expect(ioCalls, equals(3)); // 3 tracks → 3 I/O calls
    });

    test('old: 36-track playlist causes 36 I/O calls', () async {
      final big = _Playlist(List.generate(36, (i) => _Track(i + 1)));
      int ioCalls = 0;
      await _oldGetDownloadedTracks(big, (id) async {
        ioCalls++;
        return true;
      });
      expect(ioCalls, equals(36)); // 36 × (metadata.json + audio.mp3) = 72+ real ops
    });

    test('new: 36-track playlist — zero per-track async I/O calls', () {
      final big = _Playlist(List.generate(36, (i) => _Track(i + 1)));
      final cachedIds = Set<int>.from(List.generate(36, (i) => i + 1));
      // Pure in-memory Set.contains() — no awaits, no I/O
      final result = _newGetDownloadedTracks(big, cachedIds);
      expect(result.length, equals(36));
    });

    test('new: order of tracks in result matches playlist order', () {
      const ordered = _Playlist([_Track(3), _Track(1), _Track(4), _Track(2)]);
      final result = _newGetDownloadedTracks(ordered, {1, 2, 3, 4});
      expect(result.map((t) => t.id).toList(), equals([3, 1, 4, 2]));
    });
  });

  // ── Fix B: _waitForFirstTracks early exit ────────────────────────────────

  group('Fix B — _waitForFirstTracks exits immediately when cache is ready', () {
    test('fixed: returns without polling when megaPlaylistTracks is non-empty', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: true,
        megaPlaylistTracks: [1, 2, 3], // cache built successfully
        minTracksBeforePlay: 5,
      );
      await runner.runFixed();
      expect(runner.iterationsRun, equals(0)); // no polling at all
      expect(runner.timedOut, isFalse);
    });

    test('old: runs full loop when megaPlaylistTracks is non-empty but < threshold', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: true,
        megaPlaylistTracks: [1, 2, 3], // 3 tracks, threshold = 5
        minTracksBeforePlay: 5,
      );
      await runner.runOld(maxAttempts: 10);
      expect(runner.iterationsRun, equals(10)); // ran full loop — the bug
      expect(runner.timedOut, isTrue);
    });

    test('fixed: fast-path still works when isLoadingFirstTracks is false', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: false,
        megaPlaylistTracks: [],
        minTracksBeforePlay: 2,
      );
      await runner.runFixed();
      expect(runner.iterationsRun, equals(0));
    });

    test('fixed: polls when megaPlaylistTracks is empty — fresh install, need downloads', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: true,
        megaPlaylistTracks: [], // nothing cached
        minTracksBeforePlay: 2,
      );
      await runner.runFixed(maxAttempts: 5);
      expect(runner.iterationsRun, equals(5));
      expect(runner.timedOut, isTrue);
    });

    test('fixed: exits loop when flag cleared externally (onPlaylistReadyCallback)', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: true,
        megaPlaylistTracks: [],
        minTracksBeforePlay: 5,
      );
      Timer(const Duration(milliseconds: 18), () {
        runner.isLoadingFirstTracks = false;
      });
      await runner.runFixed(
        maxAttempts: 200,
        pollInterval: const Duration(milliseconds: 5),
      );
      expect(runner.timedOut, isFalse);
      expect(runner.iterationsRun, lessThan(20));
    });

    test('fixed: exits loop when tracks reach threshold during polling', () async {
      final runner = _WaitForFirstTracksRunner(
        isLoadingFirstTracks: true,
        megaPlaylistTracks: [],
        minTracksBeforePlay: 2,
      );
      Timer(const Duration(milliseconds: 20), () {
        runner.megaPlaylistTracks.addAll([1, 2]);
      });
      await runner.runFixed(
        maxAttempts: 200,
        pollInterval: const Duration(milliseconds: 5),
      );
      expect(runner.timedOut, isFalse);
    });
  });

  // ── Overnight cold-start scenario ─────────────────────────────────────────

  group('Scenario — overnight cold start (all tracks downloaded, schedule unchanged)', () {
    test(
      'new: getCachedTrackIds → _createMegaPlaylist fast → '
      '_waitForFirstTracks exits immediately → splash gone',
      () async {
        // Full playlist on disk (36 tracks, all downloaded)
        final allIds = Set<int>.from(List.generate(36, (i) => i + 80000));
        final playlist = _Playlist(List.generate(36, (i) => _Track(i + 80000)));

        // Fast scan (replaces 72+ file reads):
        final megaTracks = _newGetDownloadedTracks(playlist, allIds);

        final runner = _WaitForFirstTracksRunner(
          isLoadingFirstTracks: true,
          megaPlaylistTracks: megaTracks.map((t) => t.id).toList(),
          minTracksBeforePlay: 5,
        );
        await runner.runFixed();

        expect(megaTracks.length, equals(36));
        expect(runner.iterationsRun, equals(0)); // loader dismissed instantly
      },
    );

    test(
      'old: buildMegaPlaylistFromCache times out on slow disk → megaTracks empty → '
      '_waitForFirstTracks hangs the full loop',
      () async {
        // Simulate: cold disk caused _createMegaPlaylist to take >20s →
        // buildMegaPlaylistFromCache timed out → megaPlaylistTracks still empty

        final runner = _WaitForFirstTracksRunner(
          isLoadingFirstTracks: true,
          megaPlaylistTracks: [], // timeout — empty despite tracks on disk
          minTracksBeforePlay: 5,
        );
        await runner.runOld(maxAttempts: 10);

        expect(runner.timedOut, isTrue); // would hang 10 min in production
        expect(runner.iterationsRun, equals(10));
      },
    );

    test(
      'new + old fix B: even if buildMegaPlaylistFromCache is 1 track (prior session) '
      'loader exits immediately without waiting for threshold',
      () async {
        // This covers the 2026-05-08 log scenario: 1 track in cache from
        // previous session, threshold=5 → old code hung for 5 minutes.
        final runner = _WaitForFirstTracksRunner(
          isLoadingFirstTracks: true,
          megaPlaylistTracks: [80676], // 1 track — not enough for threshold=5
          minTracksBeforePlay: 5,
        );
        await runner.runFixed();
        expect(runner.iterationsRun, equals(0)); // exits at once
      },
    );
  });
}
