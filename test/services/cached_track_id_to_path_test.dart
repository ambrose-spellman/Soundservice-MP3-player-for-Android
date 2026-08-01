// Tests for CacheService.getCachedTrackIdToPath()
//
// getCachedTrackIdToPath() differs from getCachedTrackIds() in one critical way:
// it checks that audio.mp3 ACTUALLY EXISTS inside the directory, not just the
// directory itself.
//
// This matters because track_cache/<id>/ is created at download-start, while
// audio.mp3 only appears after the download completes (temp file is renamed
// from audio.mp3.tmp → audio.mp3). Without this check, the mega-playlist
// would include in-progress downloads, causing:
//   1. _waitForFirstTracks() to exit early (falsely "enough tracks ready")
//   2. AudioService to find 0 local files ("Found 0 local files out of N")
//   3. Player starting after 1 track instead of the required minimum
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
    tempDir = await Directory.systemTemp.createTemp('cached_track_id_to_path_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  // ── Helper ─────────────────────────────────────────────────────────────────
  Future<Directory> _makeTrackDir(int id) =>
      Directory(p.join(tempDir.path, 'track_cache', '$id'))
          .create(recursive: true);

  Future<void> _writeAudio(Directory dir) =>
      File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0, 1, 2, 3]);

  Future<void> _writeTmpAudio(Directory dir) =>
      File(p.join(dir.path, 'audio.mp3.tmp')).writeAsBytes([0, 1]);

  // ── No-directory cases ─────────────────────────────────────────────────────
  group('getCachedTrackIdToPath — missing/empty directory', () {
    test('returns empty map when track_cache directory does not exist', () async {
      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, isEmpty);
    });

    test('returns empty map when track_cache exists but is empty', () async {
      await Directory(p.join(tempDir.path, 'track_cache')).create();
      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, isEmpty);
    });
  });

  // ── The key difference from getCachedTrackIds ──────────────────────────────
  group('getCachedTrackIdToPath — requires audio.mp3 to exist', () {
    test('excludes directory without audio.mp3 (in-progress .tmp download)',
        () async {
      final dir = await _makeTrackDir(42);
      await _writeTmpAudio(dir); // only .tmp, not final

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, isEmpty,
          reason: 'In-progress download (.tmp) must NOT appear in result');
    });

    test('excludes empty directory (download not even started)', () async {
      await _makeTrackDir(99);
      // no files at all

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, isEmpty,
          reason: 'Empty directory means no completed download');
    });

    test('includes directory WITH audio.mp3 (completed download)', () async {
      final dir = await _makeTrackDir(42);
      await _writeAudio(dir);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, hasLength(1));
      expect(result, contains(42));
    });

    test('both getCachedTrackIds and getCachedTrackIdToPath exclude orphan dirs',
        () async {
      // After the orphan-folder fix, getCachedTrackIds also validates that
      // audio.mp3 exists — so both methods agree on what "cached" means.
      // Before the fix the two methods disagreed: an orphan dir was a
      // false-positive "cached" for getCachedTrackIds → it ended up in the
      // mega-playlist and triggered redundant downloads on every play.
      await _makeTrackDir(7); // no audio.mp3

      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      final paths = await cache.getCachedTrackIdToPath(cacheDir: tempDir);

      expect(ids, isNot(contains(7)),
          reason: 'getCachedTrackIds must also exclude orphan dirs');
      expect(paths, isNot(contains(7)),
          reason: 'getCachedTrackIdToPath excludes entries without audio.mp3');
    });
  });

  // ── Path correctness ───────────────────────────────────────────────────────
  group('getCachedTrackIdToPath — path format', () {
    test('returned path points to audio.mp3 inside track directory', () async {
      final dir = await _makeTrackDir(123);
      await _writeAudio(dir);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result[123], endsWith('audio.mp3'));
      expect(result[123], contains('123'));

      // The file must actually exist at the returned path
      expect(await File(result[123]!).exists(), isTrue);
    });

    test('returned path is absolute (File can be opened directly)', () async {
      final dir = await _makeTrackDir(55);
      await _writeAudio(dir);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      final file = File(result[55]!);
      expect(await file.exists(), isTrue);
      expect(await file.length(), greaterThan(0));
    });
  });

  // ── Mix of complete and in-progress ───────────────────────────────────────
  group('getCachedTrackIdToPath — mixed states', () {
    test('returns only completed tracks when mix of done + in-progress',
        () async {
      // Track 1: completed
      final dir1 = await _makeTrackDir(1);
      await _writeAudio(dir1);

      // Track 2: in-progress (.tmp only)
      final dir2 = await _makeTrackDir(2);
      await _writeTmpAudio(dir2);

      // Track 3: empty directory (just started)
      await _makeTrackDir(3);

      // Track 4: completed
      final dir4 = await _makeTrackDir(4);
      await _writeAudio(dir4);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.keys.toSet(), equals({1, 4}),
          reason: 'Only tracks 1 and 4 have audio.mp3');
      expect(result, isNot(contains(2)));
      expect(result, isNot(contains(3)));
    });

    test('handles metadata.json and cover.jpg alongside audio.mp3', () async {
      final dir = await _makeTrackDir(10);
      await _writeAudio(dir);
      await File(p.join(dir.path, 'metadata.json')).writeAsString('{}');
      await File(p.join(dir.path, 'cover.jpg')).writeAsBytes([0xff, 0xd8]);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result, contains(10));
    });
  });

  // ── Filtering ──────────────────────────────────────────────────────────────
  group('getCachedTrackIdToPath — ignores non-numeric names', () {
    test('ignores non-numeric directory names', () async {
      final trackCacheDir =
          await Directory(p.join(tempDir.path, 'track_cache')).create();

      final validDir =
          await Directory(p.join(trackCacheDir.path, '77')).create();
      await _writeAudio(validDir);

      for (final name in ['temp', '.hidden', 'abc', 'v2', '12abc']) {
        final d =
            await Directory(p.join(trackCacheDir.path, name)).create();
        await _writeAudio(d); // even with audio.mp3, non-numeric is excluded
      }

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.keys.toSet(), equals({77}));
    });

    test('ignores plain files in track_cache root', () async {
      final trackCacheDir =
          await Directory(p.join(tempDir.path, 'track_cache')).create();

      final dir = await Directory(p.join(trackCacheDir.path, '5')).create();
      await _writeAudio(dir);

      // Stray file with numeric name at root level
      await File(p.join(trackCacheDir.path, '99')).writeAsString('not a dir');

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.keys.toSet(), equals({5}));
    });
  });

  // ── Scale ──────────────────────────────────────────────────────────────────
  group('getCachedTrackIdToPath — scale', () {
    test('40 completed tracks — all returned', () async {
      const base = 80000;
      for (int id = base; id < base + 40; id++) {
        final dir = await _makeTrackDir(id);
        await _writeAudio(dir);
      }

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.length, equals(40));
      for (int id = base; id < base + 40; id++) {
        expect(result, contains(id));
      }
    });

    test('20 completed + 20 in-progress — only 20 returned', () async {
      const base = 50000;
      for (int id = base; id < base + 20; id++) {
        final dir = await _makeTrackDir(id);
        await _writeAudio(dir); // complete
      }
      for (int id = base + 20; id < base + 40; id++) {
        final dir = await _makeTrackDir(id);
        await _writeTmpAudio(dir); // in-progress
      }

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.length, equals(20));
      for (int id = base; id < base + 20; id++) {
        expect(result, contains(id),
            reason: 'Completed track $id should be in result');
      }
      for (int id = base + 20; id < base + 40; id++) {
        expect(result, isNot(contains(id)),
            reason: 'In-progress track $id should NOT be in result');
      }
    });

    test('result is a Map — each ID appears at most once', () async {
      final dir = await _makeTrackDir(111);
      await _writeAudio(dir);

      final result = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(result.length, equals(1));
      expect(result, contains(111));
    });
  });
}
