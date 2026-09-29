// Tests for CachedTrack.hasCover().
//
// hasCover() used to only check File.exists() — but downloadAndCacheTrackWithCover()
// (before an earlier fix in this codebase) could leave a 0-byte cover.jpg on disk
// if the connection dropped mid-download, without ever validating the size before
// treating it as final. exists() considers such a file valid forever, so
// needsCoverDownload() (in cache_service.dart) would never retry it — tracks whose
// cover download failed once, before that fix shipped, would stay coverless forever
// even though their audio was fully cached (bug 66).
//
// hasCover() now also requires the file to be non-empty.

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/models/cached_track.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('cached_track_has_cover_');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  CachedTrack makeTrack({String? coverPath}) {
    return CachedTrack(
      id: 1,
      title: 't',
      artist: 'a',
      url: 'https://example.com/audio.mp3',
      duration: 100,
      audioPath: p.join(tempDir.path, 'audio.mp3'),
      coverPath: coverPath,
      cachedAt: DateTime.now(),
    );
  }

  group('hasCover', () {
    test('false when coverPath is null', () async {
      final track = makeTrack(coverPath: null);
      expect(await track.hasCover(), isFalse);
    });

    test('false when cover file does not exist', () async {
      final track = makeTrack(coverPath: p.join(tempDir.path, 'missing.jpg'));
      expect(await track.hasCover(), isFalse);
    });

    test('false when cover file exists but is empty (0 bytes) — the legacy corrupt-download case',
        () async {
      final coverPath = p.join(tempDir.path, 'cover.jpg');
      await File(coverPath).writeAsBytes([]);
      final track = makeTrack(coverPath: coverPath);
      expect(await track.hasCover(), isFalse);
    });

    test('true when cover file exists and has content', () async {
      final coverPath = p.join(tempDir.path, 'cover.jpg');
      await File(coverPath).writeAsBytes([0xff, 0xd8, 0xff]);
      final track = makeTrack(coverPath: coverPath);
      expect(await track.hasCover(), isTrue);
    });
  });
}
