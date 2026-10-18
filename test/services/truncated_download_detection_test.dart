// Regression tests for the two options implemented to catch downloads
// truncated by a slow/flaky connection — root cause of "noise in long mixes"
// client reports:
//
// 1. CacheService.minExpectedAudioBytes() — when a server response omits
//    Content-Length, downloadAndCacheTrackWithCover() used to accept ANY
//    file >= 10 KB as "complete" (the exact-size check against expectedSize
//    is skipped entirely when expectedSize is null). A connection that drops
//    mid-download without throwing could leave a multi-MB mix truncated at
//    just over 10 KB and have it silently accepted. The fix replaces the
//    flat 10 KB floor with a duration-aware minimum (~64 Kbit/s).
//
// 2. AudioPlayerService.isDurationSuspiciouslyShort() — a second line of
//    defense for files that already made it onto disk (old downloads, or a
//    truncation that still happens to exceed the new floor): once SoLoud
//    resolves the actual decoded duration, compare it against the server's
//    reported track.duration. A large shortfall flags the file as corrupt
//    (CacheService.deleteCorruptTrackFile() removes it so it's naturally
//    re-downloaded on the next pass).
//
// Both are pure, @visibleForTesting static functions — no native audio or
// network required.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/cache_service.dart';

void main() {
  group('CacheService.minExpectedAudioBytes', () {
    test('falls back to the flat 10 KB floor when duration is unknown (0)', () {
      expect(CacheService.minExpectedAudioBytes(0), 10240);
    });

    test('falls back to the flat 10 KB floor for a negative duration (bad metadata)', () {
      expect(CacheService.minExpectedAudioBytes(-5), 10240);
    });

    test('scales with duration at ~64 Kbit/s for a long track', () {
      // 38:08 mix (2288s) — the exact track from the client report.
      final min = CacheService.minExpectedAudioBytes(2288);
      expect(min, 2288 * 8000);
      // The real validated file was ~91.5 MB — comfortably above this floor,
      // so legitimate full downloads are never rejected by it.
      expect(min, lessThan(91525028));
    });

    test('a file truncated to ~10% of a long track is now rejected (was silently accepted before)',
        () {
      const durationSeconds = 2288; // 38:08
      const truncatedSize = 15000; // just over the OLD flat 10 KB floor
      final min = CacheService.minExpectedAudioBytes(durationSeconds);
      expect(truncatedSize, lessThan(min),
          reason: 'this is exactly the gap that let truncated long mixes through before');
    });

    test('never exceeds the flat floor for very short tracks', () {
      // A 1-second track at 8000 bytes/s would compute to 8000 bytes —
      // still under the flat floor, so the flat floor must win.
      expect(CacheService.minExpectedAudioBytes(1), 10240);
    });
  });

  group('AudioPlayerService.isDurationSuspiciouslyShort', () {
    test('false when expectedSeconds is unknown (0 or negative)', () {
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(seconds: 1), 0),
        isFalse,
      );
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(seconds: 1), -10),
        isFalse,
      );
    });

    test('false when actual duration matches or exceeds expected', () {
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(minutes: 38, seconds: 8), 2288),
        isFalse,
      );
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(minutes: 40), 2288),
        isFalse,
      );
    });

    test('false for small VBR/rounding differences (within 10%)', () {
      // 2288s expected, actual 2100s — about 8.2% short, within tolerance.
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(seconds: 2100), 2288),
        isFalse,
      );
    });

    test('true for a severely truncated file (matches the reported scenario)',
        () {
      // 38:08 expected, but the decoded file only has ~5 minutes of audio —
      // consistent with a connection dropping early into a long download.
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(minutes: 5), 2288),
        isTrue,
      );
    });

    test('true right at the boundary — just over 10% short', () {
      // 10% of 2288s is 228.8s; 10% + a bit short crosses the threshold.
      expect(
        AudioPlayerService.isDurationSuspiciouslyShort(
          const Duration(seconds: 2000), 2288), // ~12.6% short
        isTrue,
      );
    });
  });
}
