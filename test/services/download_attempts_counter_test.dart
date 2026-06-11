// Tests for the public surface of CacheService's download-attempt tracker:
// downloadAttemptsBySession, dumpDownloadAttemptsSummary, resetDownloadAttemptCounts.
//
// Why this exists: after the May 12 cedb778 + c80339f changes traffic to
// Google Cloud started growing. The counter lets us spot the same trackId
// being downloaded more than once per session — the direct signature of an
// orphan-dir false-positive or a missed guard. The summary is dumped into
// the log file via the "save log" button so we can inspect TV-box behaviour
// without remote access.
//
// The counter is `static` on CacheService — it's a per-process metric, not
// per-instance, because CacheService gets instantiated in several places
// (ScheduleService, main.dart, track_info.dart).
//
// The actual increment is exercised by integration tests / production logs
// (the private _logDownloadAttempt fires inside downloadAndCacheAudio /
// downloadAndCacheTrackWithCover and writes a WARN line for count >= 2).

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/cache_service.dart';

void main() {
  setUp(() {
    CacheService.resetDownloadAttemptCounts();
  });

  group('downloadAttemptsBySession', () {
    test('fresh counter is empty', () {
      expect(CacheService.downloadAttemptsBySession, isEmpty);
    });

    test('returned map is unmodifiable (callers cannot rewrite the metric)', () {
      // Once production code records attempts, the metric must not be
      // silently rewritten by accident from another module.
      expect(
        () => CacheService.downloadAttemptsBySession[1] = 99,
        throwsUnsupportedError,
      );
    });
  });

  group('resetDownloadAttemptCounts', () {
    test('reset on empty does not throw', () {
      expect(CacheService.resetDownloadAttemptCounts, returnsNormally);
      expect(CacheService.downloadAttemptsBySession, isEmpty);
    });

    test('reset is idempotent', () {
      CacheService.resetDownloadAttemptCounts();
      CacheService.resetDownloadAttemptCounts();
      CacheService.resetDownloadAttemptCounts();
      expect(CacheService.downloadAttemptsBySession, isEmpty);
    });
  });

  group('dumpDownloadAttemptsSummary — empty state contract', () {
    test('summary on empty state has a clear "no downloads" message', () {
      final s = CacheService.dumpDownloadAttemptsSummary();
      expect(s, contains('empty'));
      expect(s, contains('no downloads'));
    });

    test('summary is non-empty even when no downloads happened '
        '(so the log line is searchable)', () {
      // We want to grep logs for "download attempts" and find SOMETHING,
      // not silence — silence is indistinguishable from a logging bug.
      final s = CacheService.dumpDownloadAttemptsSummary();
      expect(s, isNotEmpty);
      expect(s.contains('CacheService'), isTrue);
    });

    test('summary does not list any tracks when counter is empty', () {
      final s = CacheService.dumpDownloadAttemptsSummary();
      expect(s, isNot(contains('× attempts')),
          reason: 'no repeated tracks should be listed for empty state');
    });
  });

  group('summary respects topN limit', () {
    // We cannot drive the private _logDownloadAttempt directly. This test
    // documents the API contract: callers may pass topN, the method does not
    // throw on extreme values.
    test('topN=0 does not throw', () {
      expect(
        () => CacheService.dumpDownloadAttemptsSummary(topN: 0),
        returnsNormally,
      );
    });

    test('topN=1000 does not throw', () {
      expect(
        () => CacheService.dumpDownloadAttemptsSummary(topN: 1000),
        returnsNormally,
      );
    });
  });
}
