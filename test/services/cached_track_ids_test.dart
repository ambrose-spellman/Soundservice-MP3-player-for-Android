// Tests for CacheService.getCachedTrackIds()
//
// getCachedTrackIds() does ONE listdir() of track_cache/ + one File.exists()
// check per dir and returns a Set<int> of track IDs whose audio.mp3 actually
// exists on disk. This replaces N×isTrackCached() calls in
// _createMegaPlaylist(), cutting cold-start I/O from 72+ sequential file reads
// to a single directory scan (<300 ms on any disk).
//
// CRITICAL: the audio.mp3 existence check is what prevents the orphan-folder
// traffic bug — without it, an interrupted download leaves a directory that
// looks "cached" but isn't, causing repeated download retries on every
// playthrough until the file is present.
//
// Tests use real temp directories — no filesystem mocking needed.

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/cache_service.dart';

/// Creates track_cache/<id>/audio.mp3 with a tiny payload.
Future<void> _seedTrack(Directory base, int id) async {
  final dir = await Directory(p.join(base.path, 'track_cache', '$id'))
      .create(recursive: true);
  await File(p.join(dir.path, 'audio.mp3')).writeAsBytes([0, 1, 2, 3]);
}

/// Creates track_cache/<id>/ WITHOUT audio.mp3 — simulates orphan.
Future<void> _seedOrphan(Directory base, int id) async {
  await Directory(p.join(base.path, 'track_cache', '$id'))
      .create(recursive: true);
}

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

    test('returns ID for a single track with audio.mp3', () async {
      await _seedTrack(tempDir, 42);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({42}));
    });

    test('returns all IDs for multiple tracks with audio.mp3', () async {
      for (final id in [1, 100, 99999, 80676, 12345]) {
        await _seedTrack(tempDir, id);
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({1, 100, 99999, 80676, 12345}));
    });

    test('ignores plain files inside track_cache (only directories count)', () async {
      await _seedTrack(tempDir, 10);
      // Stray file with numeric name — must NOT be included.
      await File(p.join(tempDir.path, 'track_cache', '99'))
          .writeAsString('not a dir');
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({10}));
      expect(ids, isNot(contains(99)));
    });

    test('ignores directories with non-integer names', () async {
      await _seedTrack(tempDir, 7);
      final trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      for (final name in ['temp', '.hidden', '12abc', 'v2']) {
        final d = await Directory(p.join(trackCacheDir.path, name)).create();
        // Even with an audio.mp3, the dir name is not an int → must be ignored.
        await File(p.join(d.path, 'audio.mp3')).writeAsBytes([0]);
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({7}));
    });

    test('does not recurse into subdirectories of track folders', () async {
      await _seedTrack(tempDir, 5);
      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '5'));
      await Directory(p.join(trackDir.path, 'nested')).create();
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({5}));
    });

    test('THE FIX: orphan dir (no audio.mp3) is NOT returned as cached', () async {
      // This is the bug that triggered the Google Cloud traffic growth:
      // an interrupted download leaves track_cache/<id>/ with only audio.mp3.tmp.
      // Old behaviour returned this ID as "cached" → mega-playlist included it →
      // crossfade-preload triggered repeated downloads on every playthrough.
      await _seedOrphan(tempDir, 8);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, isEmpty);
    });

    test('orphan with only .tmp file is NOT counted as cached', () async {
      // The realistic crash scenario: dio.download was writing audio.mp3.tmp
      // and the device lost power before rename → final audio.mp3 was never
      // created.
      final dir = await Directory(p.join(tempDir.path, 'track_cache', '123'))
          .create(recursive: true);
      await File(p.join(dir.path, 'audio.mp3.tmp'))
          .writeAsBytes([0, 0, 0, 0, 0, 0]);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, isEmpty);
    });

    test('mixed valid + orphan dirs — only valid IDs returned', () async {
      await _seedTrack(tempDir, 11);
      await _seedOrphan(tempDir, 22); // half-downloaded
      await _seedTrack(tempDir, 33);
      await _seedOrphan(tempDir, 44); // half-downloaded
      await _seedTrack(tempDir, 55);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({11, 33, 55}));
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

    test('50 valid track directories — returns all IDs', () async {
      const base = 80000;
      for (int id = base; id < base + 50; id++) {
        await _seedTrack(tempDir, id);
      }
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids.length, equals(50));
      for (int id = base; id < base + 50; id++) {
        expect(ids, contains(id));
      }
    });

    test('result is a Set — each ID appears at most once', () async {
      await _seedTrack(tempDir, 77);
      final ids = await cache.getCachedTrackIds(cacheDir: tempDir);
      expect(ids, equals({77}));
      expect(ids.length, equals(1));
    });
  });
}
