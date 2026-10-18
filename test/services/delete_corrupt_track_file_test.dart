// Regression tests for CacheService.deleteCorruptTrackFile() — removes a
// track's cached audio (and metadata) once AudioPlayerService detects its
// decoded duration is suspiciously short (see truncated_download_detection_test.dart).
// After deletion, isTrackCached()/getCachedTrackIdToPath() must see the
// track as not-cached so the normal download loops naturally re-fetch it.
//
// Pure local-filesystem logic (no network) — real temp directories, no
// mocking needed, following this repo's established CacheService test
// convention (see cached_track_id_to_path_test.dart).

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

void main() {
  late Directory tempDir;
  late CacheService cache;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('delete_corrupt_track_');
    cache = CacheService();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<Directory> makeTrackDir(int id) =>
      Directory(p.join(tempDir.path, 'track_cache', '$id'))
          .create(recursive: true);

  group('deleteCorruptTrackFile', () {
    test('deletes audio.mp3 and metadata.json, leaves the track directory itself',
        () async {
      final dir = await makeTrackDir(42);
      final audioPath = p.join(dir.path, 'audio.mp3');
      final metadataPath = p.join(dir.path, 'metadata.json');
      await File(audioPath).writeAsBytes(List.filled(50000, 0));
      await File(metadataPath).writeAsString('{"id":42}');

      await cache.deleteCorruptTrackFile(42, cacheDir: tempDir);

      expect(await File(audioPath).exists(), isFalse);
      expect(await File(metadataPath).exists(), isFalse);
      expect(await dir.exists(), isTrue,
          reason: 'only the files are removed, not the whole track directory');
    });

    test('leaves cover.jpg untouched (does not force a cover re-download)', () async {
      final dir = await makeTrackDir(7);
      await File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0, 1, 2]);
      final coverPath = p.join(dir.path, 'cover.jpg');
      await File(coverPath).writeAsBytes([0xff, 0xd8]);

      await cache.deleteCorruptTrackFile(7, cacheDir: tempDir);

      expect(await File(coverPath).exists(), isTrue);
    });

    test('is a no-op (does not throw) when the track directory does not exist', () async {
      await cache.deleteCorruptTrackFile(999, cacheDir: tempDir);
      // No exception — that's the assertion.
    });

    test('after deletion, getCachedTrackIdToPath no longer reports the track as cached',
        () async {
      final dir = await makeTrackDir(123);
      await File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0, 1, 2, 3]);

      final before = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(before, contains(123));

      await cache.deleteCorruptTrackFile(123, cacheDir: tempDir);

      final after = await cache.getCachedTrackIdToPath(cacheDir: tempDir);
      expect(after, isNot(contains(123)),
          reason: 'natural re-download loops key off this — a deleted track must look uncached');
    });
  });
}
