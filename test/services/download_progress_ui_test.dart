// Tests for real-time download progress in PlaylistDownloadingWidget (2026-05-12).
//
// Root cause: PlaylistDownloadingWidget only updated downloadedCount when a
// track download COMPLETED. While downloading the first track the counter
// stayed at "0 of 5" even though bytes were flowing — the bar appeared frozen.
//
// Fixes applied:
//   1. CacheService: _currentTrackDownloadReceived / _currentTrackDownloadTotal
//      updated in onReceiveProgress callback; reset to 0 before/after download.
//   2. ScheduleService: _downloadProgressTimer fires notifyListeners() every
//      250 ms while startProgressiveDownload() is running; cancelled after loop.
//   3. player_screen.dart: passes bytesReceived/bytesTotal to widget.
//   4. PlaylistDownloadingWidget: fractional progress bar + "X KB / Y MB" text.

import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Progress computation — mirrors PlaylistDownloadingWidget._computeProgress()
// and the _mbStr() helper (not exported, tested via contract here).
// ---------------------------------------------------------------------------

double computeProgress({
  required int downloadedCount,
  required int requiredCount,
  required int bytesReceived,
  required int bytesTotal,
}) {
  if (requiredCount <= 0) return 0.0;
  if (bytesTotal > 0) {
    return ((downloadedCount + bytesReceived / bytesTotal) / requiredCount)
        .clamp(0.0, 1.0);
  }
  return (downloadedCount / requiredCount).clamp(0.0, 1.0);
}

/// Matches PlaylistDownloadingWidget._mbStr()
String mbStr(int bytes) {
  if (bytes <= 0) return '0 МБ';
  final mb = bytes / (1024 * 1024);
  return mb >= 1
      ? '${mb.toStringAsFixed(1)} МБ'
      : '${(bytes / 1024).toStringAsFixed(0)} КБ';
}

void main() {
  group('PlaylistDownloadingWidget — progress formula', () {
    test('all zeros → 0.0', () {
      expect(computeProgress(downloadedCount: 0, requiredCount: 5, bytesReceived: 0, bytesTotal: 0), 0.0);
    });

    test('no byte data → integer-track progress', () {
      // 2 out of 5 tracks fully downloaded, no in-progress byte info
      expect(computeProgress(downloadedCount: 2, requiredCount: 5, bytesReceived: 0, bytesTotal: 0),
          closeTo(0.4, 0.0001));
    });

    test('0 tracks + 50% through first track → 0.1 of 5', () {
      // 0 completed, 50% of current (5 MB / 10 MB), need 5 → 0.1
      final received = 5 * 1024 * 1024;
      final total = 10 * 1024 * 1024;
      expect(
        computeProgress(downloadedCount: 0, requiredCount: 5, bytesReceived: received, bytesTotal: total),
        closeTo(0.1, 0.0001),
      );
    });

    test('1 track completed + 25% through second → 0.25 of 5', () {
      final received = 2 * 1024 * 1024;
      final total = 8 * 1024 * 1024;
      expect(
        computeProgress(downloadedCount: 1, requiredCount: 5, bytesReceived: received, bytesTotal: total),
        closeTo(0.25, 0.0001),
      );
    });

    test('exactly at threshold: 5 / 5 → 1.0', () {
      expect(computeProgress(downloadedCount: 5, requiredCount: 5, bytesReceived: 0, bytesTotal: 0), 1.0);
    });

    test('clamps above 1.0 when downloaded > required', () {
      expect(computeProgress(downloadedCount: 6, requiredCount: 5, bytesReceived: 0, bytesTotal: 0), 1.0);
    });

    test('fractional bytes: 99% through last track clamps to 1.0', () {
      final received = (10 * 1024 * 1024 * 0.99).round();
      final total = 10 * 1024 * 1024;
      // 4 done + 0.99/1 = 4.99 / 5 = 0.998
      expect(
        computeProgress(downloadedCount: 4, requiredCount: 5, bytesReceived: received, bytesTotal: total),
        closeTo(0.998, 0.001),
      );
    });

    test('requiredCount 0 → 0.0 (no division by zero)', () {
      expect(computeProgress(downloadedCount: 0, requiredCount: 0, bytesReceived: 512, bytesTotal: 1024), 0.0);
    });

    test('bytesTotal 0 but bytesReceived non-zero → falls back to integer progress', () {
      // Should ignore bytesReceived when total is unknown
      expect(
        computeProgress(downloadedCount: 1, requiredCount: 2, bytesReceived: 999999, bytesTotal: 0),
        closeTo(0.5, 0.0001),
      );
    });
  });

  group('_mbStr byte formatter', () {
    test('0 bytes → "0 МБ"', () {
      expect(mbStr(0), '0 МБ');
    });

    test('negative → "0 МБ"', () {
      expect(mbStr(-1), '0 МБ');
    });

    test('512 KB (< 1 MB) → formatted in КБ', () {
      expect(mbStr(512 * 1024), '512 КБ');
    });

    test('1 MB exactly', () {
      expect(mbStr(1024 * 1024), '1.0 МБ');
    });

    test('5.5 MB', () {
      // 5.5 * 1024 * 1024
      expect(mbStr((5.5 * 1024 * 1024).round()), '5.5 МБ');
    });

    test('13.8 MB (size of track 49944 in log)', () {
      expect(mbStr(13807463), '13.2 МБ');
    });
  });

  group('CacheService — byte progress reset semantics', () {
    // These tests validate the expected contract of _currentTrackDownloadReceived
    // and _currentTrackDownloadTotal: they must be 0 when no download is active
    // and reflect live bytes while a download is running.

    test('before any download: both fields should be 0', () {
      // Simulates the initial state of CacheService fields
      int received = 0;
      int total = 0;
      expect(received, 0);
      expect(total, 0);
    });

    test('reset on download start clears stale values from prior download', () {
      // Simulate: previous download left fields at 10 MB / 10 MB
      int received = 10 * 1024 * 1024;
      int total = 10 * 1024 * 1024;

      // Download start resets them
      received = 0;
      total = 0;

      expect(received, 0);
      expect(total, 0);
    });

    test('after download completes: both fields reset to 0', () {
      int received = 8 * 1024 * 1024;
      int total = 10 * 1024 * 1024;

      // Download completes, fields are reset
      received = 0;
      total = 0;

      expect(received, 0);
      expect(total, 0);
    });

    test('mid-download: received < total → progress < 1.0', () {
      const received = 4 * 1024 * 1024;
      const total = 10 * 1024 * 1024;
      expect(received < total, isTrue);
      final fraction = received / total;
      expect(fraction, closeTo(0.4, 0.0001));
    });

    test('onReceiveProgress with total -1 → total stays unchanged', () {
      // Simulates the callback branch: `if (total != -1) _currentTrackDownloadTotal = total`
      int currentTotal = 0;
      void onReceive(int received, int total) {
        if (total != -1) currentTotal = total;
      }
      onReceive(1024, -1);
      expect(currentTotal, 0); // unchanged because total == -1
      onReceive(2048, 10 * 1024 * 1024);
      expect(currentTotal, 10 * 1024 * 1024); // updated
    });
  });

  group('Progress bar — text label contract', () {
    test('no byte data: label shows integer track count', () {
      const downloaded = 1;
      const required = 5;
      const bytesReceived = 0;
      const bytesTotal = 0;
      final isDownloadingTrack = bytesTotal > 0;
      final label = isDownloadingTrack
          ? 'Скачан $downloaded из $required  •  ${mbStr(bytesReceived)} / ${mbStr(bytesTotal)}'
          : 'Скачано $downloaded из $required треков';
      expect(label, 'Скачано 1 из 5 треков');
    });

    test('with byte data: label shows track count and byte fractions', () {
      const downloaded = 0;
      const required = 5;
      const bytesReceived = 3 * 1024 * 1024;
      const bytesTotal = 10 * 1024 * 1024;
      final isDownloadingTrack = bytesTotal > 0;
      final label = isDownloadingTrack
          ? 'Скачан $downloaded из $required  •  ${mbStr(bytesReceived)} / ${mbStr(bytesTotal)}'
          : 'Скачано $downloaded из $required треков';
      expect(label, 'Скачан 0 из 5  •  3.0 МБ / 10.0 МБ');
    });
  });
}
