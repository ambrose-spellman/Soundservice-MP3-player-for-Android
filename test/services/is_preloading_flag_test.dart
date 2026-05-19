// Tests for isPreloading flag lifecycle in ScheduleService.
//
// The flag solves a false-positive in the stall detector.
//
// Context:
//   preloadAllPlaylists() deliberately does NOT set _isDownloading=true
//   (comment in the source: "НЕ устанавливаем _isDownloading").
//   The old stall detector checked only isDownloading, so it always saw
//   isDownloading=false during preload → fired "offline" after 60 s.
//
// Fix:
//   Added bool _isPreloading that wraps the full preloadAllPlaylists() call.
//   _notifyCompletors() checks BOTH isPreloading && isDownloading before
//   declaring offline: it only fires offline-detection when neither is active.
//
// Critical ordering:
//   _isPreloading = false  MUST happen BEFORE _updateMegaPlaylist() calls
//   notifyListeners().  If the order is reversed, _notifyCompletors() still
//   sees isPreloading=true during the very notification that could trigger
//   offline detection, so the Completer is never completed.
//
// Tests use pure-Dart replica — no Flutter/SoLoud/ScheduleService.

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Replica of the preloadAllPlaylists() lifecycle
// ─────────────────────────────────────────────────────────────────────────────

class _FakePreloader {
  bool isPreloading = false;
  bool isDownloading = false;
  int notifyCount = 0;

  // Snapshot of isPreloading at the moment notifyListeners was called
  List<bool> isPreloadingAtNotifyTime = [];

  void _notifyListeners() {
    notifyCount++;
    isPreloadingAtNotifyTime.add(isPreloading);
  }

  void _updateMegaPlaylist() {
    _notifyListeners();
  }

  /// CORRECT ordering: flag reset BEFORE _updateMegaPlaylist (notify)
  Future<void> preloadCorrect(Future<void> Function() work) async {
    isPreloading = true;
    try {
      await work();
    } finally {
      isPreloading = false; // reset first
    }
    _updateMegaPlaylist(); // then notify
    _notifyListeners(); // extra notify (also after flag reset)
  }

  /// WRONG ordering: flag reset AFTER notify (the original bug)
  Future<void> preloadWrong(Future<void> Function() work) async {
    isPreloading = true;
    try {
      await work();
      _updateMegaPlaylist(); // notify FIRST — _isPreloading still true here
    } finally {
      isPreloading = false; // too late
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Replica of _notifyCompletors offline-detection branch
// ─────────────────────────────────────────────────────────────────────────────

class _FakeOfflineDetector {
  bool isPreloading;
  bool isDownloading;
  List<String> megaPlaylistTracks;
  bool isOfflineNoTracks = false;
  Completer<void>? completer;

  _FakeOfflineDetector({
    required this.isPreloading,
    required this.isDownloading,
    required this.megaPlaylistTracks,
  });

  void notifyCompletors() {
    final c = completer;
    if (c == null || c.isCompleted) return;
    // Only offline-detect when neither preload nor download is active
    if (!isPreloading && !isDownloading) {
      isOfflineNoTracks = megaPlaylistTracks.isEmpty;
      c.complete();
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── isPreloading flag state transitions ───────────────────────────────────
  group('isPreloading — flag lifecycle', () {
    test('starts as false', () {
      final p = _FakePreloader();
      expect(p.isPreloading, isFalse);
    });

    test('is true during preload work', () async {
      final p = _FakePreloader();
      bool? duringWork;

      await p.preloadCorrect(() async {
        duringWork = p.isPreloading;
      });

      expect(duringWork, isTrue, reason: 'Flag must be true while work runs');
    });

    test('is false after preload completes (success)', () async {
      final p = _FakePreloader();
      await p.preloadCorrect(() async {});
      expect(p.isPreloading, isFalse);
    });

    test('is false after preload throws (finally block)', () async {
      final p = _FakePreloader();

      // Simulate: work throws, but finally still resets the flag
      bool threw = false;
      try {
        await p.preloadCorrect(() async {
          throw Exception('preload failed');
        });
      } catch (_) {
        threw = true;
      }

      expect(threw, isTrue);
      expect(p.isPreloading, isFalse,
          reason: 'finally block resets flag even on exception');
    });
  });

  // ── Critical ordering: flag reset BEFORE notifyListeners ─────────────────
  group('isPreloading — flag must be false when notifyListeners fires', () {
    test('CORRECT: isPreloading=false at notifyListeners time', () async {
      final p = _FakePreloader();
      await p.preloadCorrect(() async {});

      expect(p.isPreloadingAtNotifyTime, isNotEmpty);
      for (final v in p.isPreloadingAtNotifyTime) {
        expect(v, isFalse,
            reason: 'Every notifyListeners call must see isPreloading=false');
      }
    });

    test('WRONG: isPreloading=true when notifyListeners fires (original bug)',
        () async {
      final p = _FakePreloader();
      await p.preloadWrong(() async {});

      // The first notification (from _updateMegaPlaylist) happens while
      // isPreloading is still true — this is the bug
      expect(p.isPreloadingAtNotifyTime.first, isTrue,
          reason: 'Bug: first notify sees isPreloading=true');
    });

    test('contrast: correct vs wrong ordering are distinguishable', () async {
      final correct = _FakePreloader();
      final wrong = _FakePreloader();

      await correct.preloadCorrect(() async {});
      await wrong.preloadWrong(() async {});

      // Correct: all notifications see false
      expect(correct.isPreloadingAtNotifyTime.every((v) => !v), isTrue);
      // Wrong: at least one notification sees true
      expect(wrong.isPreloadingAtNotifyTime.any((v) => v), isTrue);
    });
  });

  // ── Offline detection gated on both flags ─────────────────────────────────
  group('offline detection — requires both isPreloading=false AND isDownloading=false', () {
    test('does NOT fire when isPreloading=true', () {
      final d = _FakeOfflineDetector(
        isPreloading: true,
        isDownloading: false,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();

      d.notifyCompletors();

      expect(d.completer!.isCompleted, isFalse,
          reason: 'Preload still running — not offline yet');
    });

    test('does NOT fire when isDownloading=true', () {
      final d = _FakeOfflineDetector(
        isPreloading: false,
        isDownloading: true,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();

      d.notifyCompletors();

      expect(d.completer!.isCompleted, isFalse,
          reason: 'Download still running — not offline yet');
    });

    test('does NOT fire when both preloading and downloading', () {
      final d = _FakeOfflineDetector(
        isPreloading: true,
        isDownloading: true,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();

      d.notifyCompletors();

      expect(d.completer!.isCompleted, isFalse);
    });

    test('fires offline when neither preloading nor downloading (empty playlist)',
        () async {
      final d = _FakeOfflineDetector(
        isPreloading: false,
        isDownloading: false,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();
      final future = d.completer!.future;

      d.notifyCompletors();

      await expectLater(future, completes);
      expect(d.isOfflineNoTracks, isTrue);
    });

    test('fires (not offline) when neither flag and tracks exist', () async {
      final d = _FakeOfflineDetector(
        isPreloading: false,
        isDownloading: false,
        megaPlaylistTracks: ['track-1', 'track-2'],
      );
      d.completer = Completer<void>();
      final future = d.completer!.future;

      d.notifyCompletors();

      await expectLater(future, completes);
      expect(d.isOfflineNoTracks, isFalse,
          reason: 'Tracks exist → not offline');
    });
  });

  // ── Integration: correct flow unblocks offline detection ──────────────────
  group('integration — correct ordering enables offline detection', () {
    test('notifyCompletors can complete offline path after correct preload',
        () async {
      final p = _FakePreloader();
      final d = _FakeOfflineDetector(
        isPreloading: true, // starts as preloading
        isDownloading: false,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();

      // Before preload ends: offline detection blocked
      d.notifyCompletors();
      expect(d.completer!.isCompleted, isFalse);

      // After correct preload: isPreloading reset BEFORE notify
      d.isPreloading = false;
      d.notifyCompletors(); // this is the notify that fires after flag reset
      await expectLater(d.completer!.future, completes);
      expect(d.isOfflineNoTracks, isTrue);
    });

    test('wrong ordering leaves offline detection permanently blocked', () async {
      final d = _FakeOfflineDetector(
        isPreloading: true, // flag set at preload start
        isDownloading: false,
        megaPlaylistTracks: [],
      );
      d.completer = Completer<void>();

      // Wrong order: notify fires BEFORE flag is reset
      d.notifyCompletors(); // isPreloading still true — blocked
      expect(d.completer!.isCompleted, isFalse);

      // Then flag is reset (too late — the notification already fired)
      d.isPreloading = false;
      // No more notifications come — Completer is never completed

      // In the real bug, _notifyCompletors was never called again after the flag reset
      expect(d.completer!.isCompleted, isFalse,
          reason: 'Bug: detection window was missed because flag reset came after notify');
    });
  });
}
