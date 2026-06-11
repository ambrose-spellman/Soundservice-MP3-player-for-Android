// Tests for CacheService.cleanupOrphanTrackDirectories().
//
// Orphan track dirs (track_cache/<id>/ with no audio.mp3) come from
// interrupted downloads: power cut, app crash, network drop after the
// dir was created but before tmp→final rename. They:
//   1. Take disk space (the .tmp can be MBs).
//   2. Inflate getCacheSizeBytes() — distorts the eviction trigger.
//   3. Could become false-positive "cached" again if any code path
//      regresses to a dir-only existence check.
//
// cleanupOrphanTrackDirectories() removes them at startup, before any new
// downloads run. Active downloads (tracked in _downloadingTracks) are
// skipped so we never delete a dir mid-write.

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

Future<void> _seedValid(Directory base, int id) async {
  final dir = await Directory(p.join(base.path, 'track_cache', '$id'))
      .create(recursive: true);
  await File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0, 1, 2, 3]);
}

Future<void> _seedOrphanEmpty(Directory base, int id) async {
  await Directory(p.join(base.path, 'track_cache', '$id'))
      .create(recursive: true);
}

Future<void> _seedOrphanWithTmp(Directory base, int id, {int size = 1024}) async {
  final dir = await Directory(p.join(base.path, 'track_cache', '$id'))
      .create(recursive: true);
  await File(p.join(dir.path, 'audio.mp3.tmp'))
      .writeAsBytes(List.filled(size, 0));
}

void main() {
  late Directory tempDir;
  late CacheService cache;

  setUp(() async {
    tempDir =
        await Directory.systemTemp.createTemp('cleanup_orphan_track_dirs_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('cleanupOrphanTrackDirectories', () {
    test('no track_cache dir → returns 0, does not crash', () async {
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 0);
    });

    test('empty track_cache dir → returns 0', () async {
      await Directory(p.join(tempDir.path, 'track_cache')).create();
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 0);
    });

    test('all valid tracks → nothing removed', () async {
      await _seedValid(tempDir, 1);
      await _seedValid(tempDir, 2);
      await _seedValid(tempDir, 3);
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 0);
      // Все папки на месте.
      for (final id in [1, 2, 3]) {
        expect(
          await Directory(p.join(tempDir.path, 'track_cache', '$id')).exists(),
          isTrue,
        );
      }
    });

    test('THE FIX: empty orphan dir removed', () async {
      await _seedOrphanEmpty(tempDir, 42);
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 1);
      expect(
        await Directory(p.join(tempDir.path, 'track_cache', '42')).exists(),
        isFalse,
      );
    });

    test('orphan with only .tmp file removed (typical crash leftover)', () async {
      await _seedOrphanWithTmp(tempDir, 99, size: 8192);
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 1);
      expect(
        await Directory(p.join(tempDir.path, 'track_cache', '99')).exists(),
        isFalse,
      );
    });

    test('mixed: 3 valid + 2 orphan → 2 removed, valid intact', () async {
      await _seedValid(tempDir, 1);
      await _seedOrphanEmpty(tempDir, 2);
      await _seedValid(tempDir, 3);
      await _seedOrphanWithTmp(tempDir, 4);
      await _seedValid(tempDir, 5);

      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 2);

      for (final id in [1, 3, 5]) {
        expect(
          await Directory(p.join(tempDir.path, 'track_cache', '$id')).exists(),
          isTrue,
          reason: 'valid track $id should remain',
        );
      }
      for (final id in [2, 4]) {
        expect(
          await Directory(p.join(tempDir.path, 'track_cache', '$id')).exists(),
          isFalse,
          reason: 'orphan track $id should be removed',
        );
      }
    });

    test('non-integer directory names are ignored (not removed)', () async {
      // Если у нас вдруг папка с не-числовым именем (не наш формат) —
      // не трогаем её, не наша зона ответственности.
      final trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      await trackCacheDir.create(recursive: true);
      await Directory(p.join(trackCacheDir.path, 'temp')).create();
      await Directory(p.join(trackCacheDir.path, '.metadata')).create();
      await Directory(p.join(trackCacheDir.path, 'commercials')).create();

      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 0);
      for (final name in ['temp', '.metadata', 'commercials']) {
        expect(
          await Directory(p.join(trackCacheDir.path, name)).exists(),
          isTrue,
        );
      }
    });

    test('plain files in track_cache are NOT treated as orphan dirs', () async {
      final trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      await trackCacheDir.create(recursive: true);
      await File(p.join(trackCacheDir.path, '777')).writeAsString('stray');

      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 0);
      expect(
        await File(p.join(trackCacheDir.path, '777')).exists(),
        isTrue,
      );
    });

    test('cleanup is idempotent — second run does nothing', () async {
      await _seedValid(tempDir, 1);
      await _seedOrphanEmpty(tempDir, 2);
      await _seedOrphanWithTmp(tempDir, 3);

      final firstRun =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(firstRun, 2);

      final secondRun =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(secondRun, 0);

      expect(
        await Directory(p.join(tempDir.path, 'track_cache', '1')).exists(),
        isTrue,
      );
    });

    test('50 orphan dirs all cleaned up in one pass', () async {
      const base = 90000;
      for (int id = base; id < base + 50; id++) {
        await _seedOrphanEmpty(tempDir, id);
      }
      final removed =
          await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);
      expect(removed, 50);
    });

    test('after cleanup, getCachedTrackIds returns same set as before '
        '(orphans were already excluded by audio.mp3 check)', () async {
      await _seedValid(tempDir, 1);
      await _seedValid(tempDir, 2);
      await _seedOrphanEmpty(tempDir, 3);
      await _seedOrphanWithTmp(tempDir, 4);

      // getCachedTrackIds already filters orphans (the fast-path defence).
      final idsBefore = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(idsBefore, equals({1, 2}));

      // Cleanup physically removes them from disk.
      await cache.cleanupOrphanTrackDirectories(cacheDir: tempDir);

      final idsAfter = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(idsAfter, equals({1, 2}));
    });
  });
}
