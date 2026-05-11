// Tests for CacheService.getCachedTrackIds()
//
// getCachedTrackIds() does ONE listdir() of track_cache/ and returns a
// Set<int> of track IDs present on disk. This replaces N×isTrackCached()
// calls in _createMegaPlaylist(), cutting cold-start I/O from 72+ sequential
// file reads to a single directory scan (<100 ms on any disk).
//
// Tests use real temp directories — no filesystem mocking needed.

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

void main() {
  late Directory tempDir;
  late CacheService cache;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('cached_track_ids_test_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('getCachedTrackIds', () {
    test('returns empty set when track_cache directory does not exist', () async {
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, isEmpty);
    });

    test('returns empty set when track_cache directory exists but is empty', () async {
      await Directory(p.join(tempDir.path, 'track_cache')).create();
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, isEmpty);
    });

    test('returns ID for a single track directory', () async {
      await Directory(p.join(tempDir.path, 'track_cache', '42'))
          .create(recursive: true);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({42}));
    });

    test('returns all IDs for multiple track directories', () async {
      for (final id in [1, 100, 99999, 80676, 12345]) {
        await Directory(p.join(tempDir.path, 'track_cache', '$id'))
            .create(recursive: true);
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({1, 100, 99999, 80676, 12345}));
    });

    test('ignores plain files inside track_cache (only directories count)', () async {
      final trackCacheDir =
          await Directory(p.join(tempDir.path, 'track_cache')).create();
      await Directory(p.join(trackCacheDir.path, '10')).create();
      // Stray file with numeric name — must NOT be included
      await File(p.join(trackCacheDir.path, '99')).writeAsString('not a dir');
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({10}));
      expect(ids, isNot(contains(99)));
    });

    test('ignores directories with non-integer names', () async {
      final trackCacheDir =
          await Directory(p.join(tempDir.path, 'track_cache')).create();
      await Directory(p.join(trackCacheDir.path, '7')).create();
      await Directory(p.join(trackCacheDir.path, 'temp')).create();
      await Directory(p.join(trackCacheDir.path, '.hidden')).create();
      await Directory(p.join(trackCacheDir.path, '12abc')).create();
      await Directory(p.join(trackCacheDir.path, 'v2')).create();
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({7}));
    });

    test('does not recurse into subdirectories of track folders', () async {
      // track_cache/5/ contains audio.mp3 and a nested dir —
      // only "5" should appear in the result
      final trackDir = await Directory(
        p.join(tempDir.path, 'track_cache', '5'),
      ).create(recursive: true);
      await File(p.join(trackDir.path, 'audio.mp3'))
          .writeAsBytes([0, 1, 2, 3]);
      await Directory(p.join(trackDir.path, 'nested')).create();
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({5}));
    });

    test('includes track directory even without audio.mp3 — fast scan does not validate', () async {
      // getCachedTrackIds is an existence check only.
      // Empty/incomplete track dirs are handled by AudioService on play.
      await Directory(p.join(tempDir.path, 'track_cache', '8'))
          .create(recursive: true);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({8}));
    });

    test('returns correct set when track dirs contain audio and cover files', () async {
      for (final id in [11, 22, 33]) {
        final dir = await Directory(
          p.join(tempDir.path, 'track_cache', '$id'),
        ).create(recursive: true);
        await File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0]);
        await File(p.join(dir.path, 'cover.jpg')).writeAsBytes([0]);
        await File(p.join(dir.path, 'metadata.json')).writeAsString('{}');
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({11, 22, 33}));
    });

    test('50 track directories — returns all IDs', () async {
      const base = 80000;
      for (int id = base; id < base + 50; id++) {
        await Directory(p.join(tempDir.path, 'track_cache', '$id'))
            .create(recursive: true);
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids.length, equals(50));
      for (int id = base; id < base + 50; id++) {
        expect(ids, contains(id));
      }
    });

    test('result is a Set — each ID appears at most once', () async {
      await Directory(p.join(tempDir.path, 'track_cache', '77'))
          .create(recursive: true);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({77}));
      expect(ids.length, equals(1));
    });
  });
}
