// Tests for the watchdog logic behind AppProvider._waitForFirstTracks().
//
// Bug this fixes: _waitForFirstTracks() used to await a Completer with NO
// timeout at all ("ждёт ровно столько сколько нужно"). If the one event
// that resolves it (_notifyCompletors, driven by ScheduleService.notify-
// Listeners) was ever missed — a real race the client hit on both fast
// connections (first launch) and after an offline reboot — the "Подготовка
// плейлиста" screen hung forever; only a manual restart recovered.
//
// The fix wraps the wait in a loop: each iteration waits up to 15s, then
// re-checks real state directly instead of trusting only the missed event.
// Getting this right matters in both directions:
//   - must NOT declare "ready" or "offline" while a slow-but-alive download
//     is still legitimately in progress (that was the older bug fixed by
//     621e441 — a flat timeout falsely showing "no internet")
//   - must NOT hang forever if the event is genuinely never coming again
//
// The two decision points are pure and exposed via @visibleForTesting
// (evaluateWaitForFirstTracksReady / evaluateWaitForFirstTracksStalled) so
// they can be verified without instantiating AppProvider/ScheduleService,
// which pull in the native SoLoud audio engine — not viable in a plain
// unit-test host.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/providers/app_provider.dart';

void main() {
  group('evaluateWaitForFirstTracksReady', () {
    test('not ready when downloaded is below target', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksReady(downloaded: 4, target: 5),
        isFalse,
      );
    });

    test('ready exactly at target', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksReady(downloaded: 5, target: 5),
        isTrue,
      );
    });

    test('ready when downloaded exceeds target', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksReady(downloaded: 7, target: 5),
        isTrue,
      );
    });

    test('target 0 (no active playlists) is trivially ready', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksReady(downloaded: 0, target: 0),
        isTrue,
      );
    });
  });

  group('evaluateWaitForFirstTracksStalled', () {
    test('not stalled while preloading is active — keep waiting, no matter '
        'how slow (this is what must NOT regress: a live-but-slow download '
        'must never be declared offline)', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksStalled(
          isPreloading: true,
          isDownloading: false,
        ),
        isFalse,
      );
    });

    test('not stalled while sequential downloading is active', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksStalled(
          isPreloading: false,
          isDownloading: true,
        ),
        isFalse,
      );
    });

    test('not stalled while both flags are active', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksStalled(
          isPreloading: true,
          isDownloading: true,
        ),
        isFalse,
      );
    });

    test('stalled once both preloading and downloading stop — this is the '
        'genuine "give up, show offline" case', () {
      expect(
        AppProvider.evaluateWaitForFirstTracksStalled(
          isPreloading: false,
          isDownloading: false,
        ),
        isTrue,
      );
    });
  });

  group('watchdog loop scenario walk-through', () {
    // These mirror the exact iteration order used inside
    // _waitForFirstTracks(): ready check first, stalled check second.
    // A single call site combining both makes the "missed event" recovery
    // path explicit end-to-end.
    bool isReadyOrGiveUp({
      required int downloaded,
      required int target,
      required bool isPreloading,
      required bool isDownloading,
    }) {
      if (AppProvider.evaluateWaitForFirstTracksReady(
        downloaded: downloaded,
        target: target,
      )) {
        return true; // ready to play
      }
      if (AppProvider.evaluateWaitForFirstTracksStalled(
        isPreloading: isPreloading,
        isDownloading: isDownloading,
      )) {
        return true; // give up → offline state
      }
      return false; // keep looping
    }

    test('missed-event recovery: download already finished, watchdog tick '
        'must resolve to ready on the very next re-check', () {
      // Simulates: real completion event was lost, but by the time the
      // 15s watchdog tick fires, tracks are actually all there.
      expect(
        isReadyOrGiveUp(
          downloaded: 5,
          target: 5,
          isPreloading: false,
          isDownloading: false,
        ),
        isTrue,
      );
    });

    test('slow-but-alive connection: watchdog tick must keep looping, not '
        'give up, while download activity continues', () {
      expect(
        isReadyOrGiveUp(
          downloaded: 2,
          target: 5,
          isPreloading: true,
          isDownloading: false,
        ),
        isFalse,
        reason: 'must keep waiting — this is the exact regression 621e441 '
            'fixed and must not come back',
      );
    });

    test('genuine stall: connection dropped mid-preload, watchdog tick '
        'must resolve to give-up/offline', () {
      expect(
        isReadyOrGiveUp(
          downloaded: 1,
          target: 5,
          isPreloading: false,
          isDownloading: false,
        ),
        isTrue,
      );
    });
  });
}
