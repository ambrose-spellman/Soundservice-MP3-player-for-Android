// Regression tests for CacheService.evictLruUntilUnderLimit().
//
// Until today this function only ran once, from AppProvider.setCacheLimitGb()
// — the interactive "tap the 1/3/6 GB button" handler. The cache-limit gate
// in downloadAndCacheTrackWithCover() just refused every new download once
// _cachedTotalBytes reached the limit, with nothing to ever bring it back
// down again if the limit was hit through ordinary background downloading
// (no user interaction). A playlist that only becomes active once a day
// (e.g. a morning playlist) has the OLDEST lastPlayedAt of all playlists by
// the time its schedule window opens — so once the cache filled up, that
// playlist could never download anything again, PlaybackQueue never had a
// playable track for it, and the player could neither auto-start nor be
// manually started (bug: "player didn't auto-start in the morning, cache
// limit was 6 GB, manual restart helped").
//
// The fix wires evictLruUntilUnderLimit() into the gate itself (and into
// app startup), so hitting the limit now triggers automatic LRU eviction
// instead of a permanent block. This function was never covered by a test
// before — these tests protect the mechanism the fix now depends on running
// correctly and often, not just on a rare manual settings change.
//
// Pure local-filesystem logic (no network) — real temp directories, no
// mocking needed.

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

void main() {
  late Directory tempDir;
  late CacheService cache;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('evict_lru_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<void> makeTrack(
    int id, {
    required int sizeBytes,
    DateTime? lastPlayedAt,
    required DateTime cachedAt,
  }) async {
    final dir = Directory(p.join(tempDir.path, 'track_cache', '$id'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'audio.mp3'))
        .writeAsBytes(List.filled(sizeBytes, 0));
    final metadata = {
      'id': id,
      'title': 't$id',
      'artist': 'a$id',
      'url': 'https://example.com/$id.mp3',
      'duration': 100,
      'audio_path': p.join(dir.path, 'audio.mp3'),
      'cached_at': cachedAt.toIso8601String(),
      'last_played_at': lastPlayedAt?.toIso8601String(),
    };
    await File(p.join(dir.path, 'metadata.json'))
        .writeAsString(jsonEncode(metadata));
  }

  const oneMb = 1024 * 1024;

  group('evictLruUntilUnderLimit', () {
    test('does nothing when already under the limit', () async {
      await makeTrack(1, sizeBytes: oneMb, cachedAt: DateTime(2026, 1, 1));

      await cache.evictLruUntilUnderLimit(10 * oneMb, cacheDir: tempDir);

      expect(
        await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3'))
            .exists(),
        isTrue,
      );
    });

    test('evicts the least-recently-played track first', () async {
      // Track 1: played long ago — should be evicted first.
      await makeTrack(
        1,
        sizeBytes: 3 * oneMb,
        lastPlayedAt: DateTime(2026, 1, 1),
        cachedAt: DateTime(2026, 1, 1),
      );
      // Track 2: played recently — should survive.
      await makeTrack(
        2,
        sizeBytes: 3 * oneMb,
        lastPlayedAt: DateTime(2026, 6, 1),
        cachedAt: DateTime(2026, 1, 1),
      );

      // Total 6 MB, limit 4 MB — must evict track 1 (3 MB) to get under.
      await cache.evictLruUntilUnderLimit(4 * oneMb, cacheDir: tempDir);

      expect(
        await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3'))
            .exists(),
        isFalse,
        reason: 'oldest lastPlayedAt must be evicted first',
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '2', 'audio.mp3'))
            .exists(),
        isTrue,
        reason: 'more recently played track must survive',
      );
    });

    test('never evicts the protected (currently playing) track, even if it is the LRU-oldest',
        () async {
      // Track 1 is the oldest by lastPlayedAt AND is protected (playing now).
      await makeTrack(
        1,
        sizeBytes: 3 * oneMb,
        lastPlayedAt: DateTime(2026, 1, 1),
        cachedAt: DateTime(2026, 1, 1),
      );
      await makeTrack(
        2,
        sizeBytes: 3 * oneMb,
        lastPlayedAt: DateTime(2026, 2, 1),
        cachedAt: DateTime(2026, 1, 1),
      );

      await cache.evictLruUntilUnderLimit(
        4 * oneMb,
        protectedTrackId: 1,
        cacheDir: tempDir,
      );

      expect(
        await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3'))
            .exists(),
        isTrue,
        reason: 'protected track must never be evicted regardless of LRU order',
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '2', 'audio.mp3'))
            .exists(),
        isFalse,
      );
    });

    test('tracks never played fall back to cachedAt for LRU ordering', () async {
      // Track 1: cached long ago, never played.
      await makeTrack(1, sizeBytes: 3 * oneMb, cachedAt: DateTime(2026, 1, 1));
      // Track 2: cached recently, never played.
      await makeTrack(2, sizeBytes: 3 * oneMb, cachedAt: DateTime(2026, 6, 1));

      await cache.evictLruUntilUnderLimit(4 * oneMb, cacheDir: tempDir);

      expect(
        await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3'))
            .exists(),
        isFalse,
        reason: 'older cachedAt fallback must be evicted first when neither track has played',
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '2', 'audio.mp3'))
            .exists(),
        isTrue,
      );
    });

    test('stops evicting as soon as the limit is satisfied', () async {
      await makeTrack(1, sizeBytes: 2 * oneMb, lastPlayedAt: DateTime(2026, 1, 1), cachedAt: DateTime(2026, 1, 1));
      await makeTrack(2, sizeBytes: 2 * oneMb, lastPlayedAt: DateTime(2026, 2, 1), cachedAt: DateTime(2026, 1, 1));
      await makeTrack(3, sizeBytes: 2 * oneMb, lastPlayedAt: DateTime(2026, 3, 1), cachedAt: DateTime(2026, 1, 1));

      // 6 MB total, limit 5 MB — evicting just track 1 (2 MB) gets to 4 MB, under limit.
      await cache.evictLruUntilUnderLimit(5 * oneMb, cacheDir: tempDir);

      expect(
        await File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '2', 'audio.mp3')).exists(),
        isTrue,
        reason: 'must stop evicting once under the limit — track 2 should survive',
      );
      expect(
        await File(p.join(tempDir.path, 'track_cache', '3', 'audio.mp3')).exists(),
        isTrue,
      );
    });
  });
}
