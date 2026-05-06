// Tests for CacheService cache-maintenance methods:
//
//   getCacheSizeBytes()            — sums file sizes in track_cache + audio_cache
//   cleanOldAudioCache()           — deletes legacy audio_cache directory
//   evictInactiveTracksIfOverLimit — deletes only stale tracks absent from
//                                    active playlists when cache > limit
//
// All tests create an isolated temp directory that is deleted after each test.
// No production cache (LOCALAPPDATA\SoundService) is touched.
//
// Decision rules for eviction (all must hold):
//   1. Cache total > maxBytes
//   2. Track ID not in activeTrackIds
//   3. audio.mp3 modification time older than olderThanDays

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

/// Creates a fake track directory: <cacheDir>/track_cache/<id>/audio.mp3
/// with [sizeBytes] content and the file's modification time set to [age] ago.
Future<File> _createFakeTrack(
  Directory cacheDir,
  int trackId, {
  int sizeBytes = 1024,
  Duration age = const Duration(days: 15),
}) async {
  final trackDir = Directory(p.join(cacheDir.path, 'track_cache', '$trackId'));
  await trackDir.create(recursive: true);
  final file = File(p.join(trackDir.path, 'audio.mp3'));
  await file.writeAsBytes(List.filled(sizeBytes, 0));
  // Back-date the modification time so the eviction age check sees it as old.
  final modTime = DateTime.now().subtract(age);
  await file.setLastModified(modTime);
  return file;
}

/// Creates a fake file inside audio_cache (legacy structure).
Future<File> _createLegacyAudioCacheFile(
  Directory cacheDir,
  int trackId, {
  int sizeBytes = 512,
}) async {
  final legacyDir = Directory(p.join(cacheDir.path, 'audio_cache'));
  await legacyDir.create(recursive: true);
  final file = File(p.join(legacyDir.path, '$trackId.mp3'));
  await file.writeAsBytes(List.filled(sizeBytes, 0));
  return file;
}

// ─────────────────────────────────────────────────────────────────────────────

void main() {
  late Directory tempDir;
  late CacheService cache;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('cache_eviction_test_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  // ───────────────────────────── getCacheSizeBytes ──────────────────────────

  group('getCacheSizeBytes', () {
    test('returns 0 when cache directory is empty', () async {
      final size = await cache.getCacheSizeBytes(cacheDir: tempDir);
      expect(size, 0);
    });

    test('sums sizes of files in track_cache', () async {
      await _createFakeTrack(tempDir, 1, sizeBytes: 1000);
      await _createFakeTrack(tempDir, 2, sizeBytes: 2000);

      final size = await cache.getCacheSizeBytes(cacheDir: tempDir);
      expect(size, 3000);
    });

    test('includes legacy audio_cache in total', () async {
      await _createFakeTrack(tempDir, 10, sizeBytes: 1000);
      await _createLegacyAudioCacheFile(tempDir, 99, sizeBytes: 500);

      final size = await cache.getCacheSizeBytes(cacheDir: tempDir);
      expect(size, 1500);
    });

    test('counts all files inside a track directory (audio + cover + metadata)', () async {
      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '7'));
      await trackDir.create(recursive: true);
      await File(p.join(trackDir.path, 'audio.mp3')).writeAsBytes(List.filled(800, 0));
      await File(p.join(trackDir.path, 'cover.jpg')).writeAsBytes(List.filled(200, 0));
      await File(p.join(trackDir.path, 'metadata.json')).writeAsBytes(List.filled(50, 0));

      final size = await cache.getCacheSizeBytes(cacheDir: tempDir);
      expect(size, 1050);
    });

    test('returns 0 when track_cache exists but is empty', () async {
      await Directory(p.join(tempDir.path, 'track_cache')).create();

      final size = await cache.getCacheSizeBytes(cacheDir: tempDir);
      expect(size, 0);
    });
  });

  // ───────────────────────────── cleanOldAudioCache ────────────────────────

  group('cleanOldAudioCache', () {
    test('deletes audio_cache directory when it exists', () async {
      await _createLegacyAudioCacheFile(tempDir, 1);
      await _createLegacyAudioCacheFile(tempDir, 2);

      final legacyDir = Directory(p.join(tempDir.path, 'audio_cache'));
      expect(await legacyDir.exists(), isTrue);

      await cache.cleanOldAudioCache(cacheDir: tempDir);

      expect(await legacyDir.exists(), isFalse);
    });

    test('does nothing when audio_cache does not exist', () async {
      // Should complete without throwing
      await expectLater(
        cache.cleanOldAudioCache(cacheDir: tempDir),
        completes,
      );
    });

    test('does not touch track_cache', () async {
      await _createFakeTrack(tempDir, 5, sizeBytes: 100);
      await _createLegacyAudioCacheFile(tempDir, 5);

      await cache.cleanOldAudioCache(cacheDir: tempDir);

      final trackFile = File(
        p.join(tempDir.path, 'track_cache', '5', 'audio.mp3'),
      );
      expect(await trackFile.exists(), isTrue);
    });
  });

  // ─────────────────────── evictInactiveTracksIfOverLimit ──────────────────

  group('evictInactiveTracksIfOverLimit', () {
    test('does not evict anything when cache is under limit', () async {
      await _createFakeTrack(tempDir, 1, sizeBytes: 100, age: const Duration(days: 30));
      await _createFakeTrack(tempDir, 2, sizeBytes: 100, age: const Duration(days: 30));

      await cache.evictInactiveTracksIfOverLimit(
        {},
        maxBytes: 10000, // way above actual 200 bytes
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      expect(await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3')).exists(), isTrue);
      expect(await File(p.join(tempDir.path, 'track_cache', '2', 'audio.mp3')).exists(), isTrue);
    });

    test('does not evict active tracks even when over limit and old', () async {
      await _createFakeTrack(tempDir, 10, sizeBytes: 500, age: const Duration(days: 30));
      await _createFakeTrack(tempDir, 11, sizeBytes: 500, age: const Duration(days: 30));

      await cache.evictInactiveTracksIfOverLimit(
        {10, 11}, // both active
        maxBytes: 100, // limit well below actual 1000 bytes
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      expect(await File(p.join(tempDir.path, 'track_cache', '10', 'audio.mp3')).exists(), isTrue);
      expect(await File(p.join(tempDir.path, 'track_cache', '11', 'audio.mp3')).exists(), isTrue);
    });

    test('does not evict recently downloaded tracks (newer than olderThanDays)', () async {
      // Track created 2 days ago — newer than the 10-day threshold
      await _createFakeTrack(tempDir, 20, sizeBytes: 500, age: const Duration(days: 2));

      await cache.evictInactiveTracksIfOverLimit(
        {}, // not active
        maxBytes: 100, // limit exceeded
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      expect(await File(p.join(tempDir.path, 'track_cache', '20', 'audio.mp3')).exists(), isTrue);
    });

    test('evicts old inactive track when over limit', () async {
      await _createFakeTrack(tempDir, 30, sizeBytes: 500, age: const Duration(days: 20));

      await cache.evictInactiveTracksIfOverLimit(
        {}, // not active
        maxBytes: 100, // limit exceeded
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '30'));
      expect(await trackDir.exists(), isFalse);
    });

    test('evicts only inactive tracks, keeps active ones', () async {
      // Track 40: active + old → KEEP
      await _createFakeTrack(tempDir, 40, sizeBytes: 400, age: const Duration(days: 20));
      // Track 41: inactive + old → EVICT
      await _createFakeTrack(tempDir, 41, sizeBytes: 400, age: const Duration(days: 20));
      // Track 42: inactive + new → KEEP (not old enough)
      await _createFakeTrack(tempDir, 42, sizeBytes: 400, age: const Duration(days: 5));

      await cache.evictInactiveTracksIfOverLimit(
        {40}, // only track 40 is active
        maxBytes: 100,
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      expect(
        await File(p.join(tempDir.path, 'track_cache', '40', 'audio.mp3')).exists(),
        isTrue, reason: 'Active track must not be evicted',
      );
      expect(
        await Directory(p.join(tempDir.path, 'track_cache', '41')).exists(),
        isFalse, reason: 'Inactive old track must be evicted',
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '42', 'audio.mp3')).exists(),
        isTrue, reason: 'Recently downloaded track must not be evicted',
      );
    });

    test('stops evicting once cache drops below limit', () async {
      // 5 old inactive tracks × 200 bytes = 1000 bytes total
      for (int id = 50; id <= 54; id++) {
        await _createFakeTrack(tempDir, id, sizeBytes: 200, age: const Duration(days: 20));
      }

      // Limit: 600 bytes → need to delete at least 2 tracks (400 bytes freed)
      await cache.evictInactiveTracksIfOverLimit(
        {},
        maxBytes: 600,
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      // Count remaining track directories
      final trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      final remaining = trackCacheDir
          .listSync()
          .whereType<Directory>()
          .length;

      // After eviction cache should be ≤ 600 bytes → at most 3 tracks remain
      expect(remaining, lessThanOrEqualTo(3));
      // But not all were deleted — limit was reached
      expect(remaining, greaterThan(0));
    });

    test('handles empty track_cache gracefully', () async {
      await Directory(p.join(tempDir.path, 'track_cache')).create();

      await expectLater(
        cache.evictInactiveTracksIfOverLimit(
          {},
          maxBytes: 0, // force over-limit check
          olderThanDays: 10,
          cacheDir: tempDir,
        ),
        completes,
      );
    });

    test('handles missing track_cache directory gracefully', () async {
      await expectLater(
        cache.evictInactiveTracksIfOverLimit(
          {},
          maxBytes: 0,
          olderThanDays: 10,
          cacheDir: tempDir,
        ),
        completes,
      );
    });

    test('full scenario: mixed active/inactive tracks, limit exceeded', () async {
      // Active playlist tracks: 100, 101, 102
      // Old deleted playlist tracks: 200, 201
      // Newly cached tracks from recent sync: 300 (8 days old)

      for (final id in [100, 101, 102]) {
        await _createFakeTrack(tempDir, id, sizeBytes: 300, age: const Duration(days: 25));
      }
      for (final id in [200, 201]) {
        await _createFakeTrack(tempDir, id, sizeBytes: 300, age: const Duration(days: 25));
      }
      await _createFakeTrack(tempDir, 300, sizeBytes: 300, age: const Duration(days: 8));

      // Total: 6 × 300 = 1800 bytes. Limit: 1200. Must free ≥ 600 bytes.
      // Candidates: 200 (300B), 201 (300B). Deleting both = 600B freed → exactly at limit.
      // Track 300 is only 8 days old → must not be touched.
      await cache.evictInactiveTracksIfOverLimit(
        {100, 101, 102},
        maxBytes: 1200,
        olderThanDays: 10,
        cacheDir: tempDir,
      );

      // Active tracks preserved
      for (final id in [100, 101, 102]) {
        expect(
          await File(p.join(tempDir.path, 'track_cache', '$id', 'audio.mp3')).exists(),
          isTrue, reason: 'Active track $id must be preserved',
        );
      }
      // Old inactive tracks deleted
      for (final id in [200, 201]) {
        expect(
          await Directory(p.join(tempDir.path, 'track_cache', '$id')).exists(),
          isFalse, reason: 'Inactive old track $id must be evicted',
        );
      }
      // Recently cached track preserved
      expect(
        await File(p.join(tempDir.path, 'track_cache', '300', 'audio.mp3')).exists(),
        isTrue, reason: 'Recently cached track must not be evicted',
      );
    });
  });
}
