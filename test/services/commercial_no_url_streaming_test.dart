// Regression tests for the commercial-noise bug: a client reported ~30s of
// hum/noise between tracks. Root cause: CommercialPlaybackManager fell back
// to commercial.url (streamed via SoLoud.loadUrl) whenever a commercial
// hadn't finished downloading yet — the exact HTTP-buffer-underrun bug
// already documented (and already avoided) for regular track playback in
// track_source_resolver.dart, but missed here.
//
// Two independent fixes, tested separately:
//  1. CommercialPlaybackManager.resolveLocalCommercialSource() — the
//     resolver used right before handing a source to SoLoud — must never
//     return anything but a real, non-empty local file path.
//  2. CommercialService.isCommercialLocallyAvailable() — the scheduling
//     gate — must keep a not-yet-downloaded commercial out of the play
//     queue entirely, so it isn't silently marked "played" without ever
//     being audible.

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/models/commercial.dart';
import 'package:sound_service/services/audio/controllers/commercial_playback_manager.dart';
import 'package:sound_service/services/commercial_service.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('commercial_no_url_streaming_');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('CommercialPlaybackManager.resolveLocalCommercialSource', () {
    test('returns the local path when the file exists and is non-empty', () async {
      final path = p.join(tempDir.path, '1900.mp3');
      await File(path).writeAsBytes([0, 1, 2, 3]);
      final track = CommercialTrack(id: 1900, url: 'https://x/1900.mp3', localPath: path);

      final resolved = await CommercialPlaybackManager.resolveLocalCommercialSource(track);

      expect(resolved, path);
    });

    test('returns null (never the URL) when localPath is null', () async {
      const track = CommercialTrack(id: 1900, url: 'https://x/1900.mp3', localPath: null);

      final resolved = await CommercialPlaybackManager.resolveLocalCommercialSource(track);

      expect(resolved, isNull);
    });

    test('returns null (never the URL) when the local file does not exist', () async {
      final missingPath = p.join(tempDir.path, 'missing.mp3');
      final track = CommercialTrack(id: 1900, url: 'https://x/1900.mp3', localPath: missingPath);

      final resolved = await CommercialPlaybackManager.resolveLocalCommercialSource(track);

      expect(resolved, isNull);
    });

    test('returns null (never the URL) when the local file is empty (0 bytes)', () async {
      final path = p.join(tempDir.path, 'empty.mp3');
      await File(path).create();
      final track = CommercialTrack(id: 1900, url: 'https://x/1900.mp3', localPath: path);

      final resolved = await CommercialPlaybackManager.resolveLocalCommercialSource(track);

      expect(resolved, isNull);
    });
  });

  group('CommercialService.isCommercialLocallyAvailable', () {
    Commercial commercialWith(List<CommercialTrack> tracks) => Commercial(
          name: 'Test ad',
          startDate: '',
          endDate: '',
          startTime: '',
          times: const [],
          days: const [1, 2, 3, 4, 5, 6, 7],
          period: 0,
          live: true,
          tracks: tracks,
        );

    test('true when every track has a real local file', () async {
      final path = p.join(tempDir.path, 'a.mp3');
      await File(path).writeAsBytes([0, 1, 2]);
      final commercial = commercialWith([
        CommercialTrack(id: 1, url: 'https://x/1.mp3', localPath: path),
      ]);

      expect(CommercialService.isCommercialLocallyAvailable(commercial), isTrue);
    });

    test('false when any track has no local file yet', () async {
      final path = p.join(tempDir.path, 'a.mp3');
      await File(path).writeAsBytes([0, 1, 2]);
      final commercial = commercialWith([
        CommercialTrack(id: 1, url: 'https://x/1.mp3', localPath: path),
        const CommercialTrack(id: 2, url: 'https://x/2.mp3', localPath: null),
      ]);

      expect(CommercialService.isCommercialLocallyAvailable(commercial), isFalse);
    });

    test('false when the recorded local file was deleted off disk', () async {
      final path = p.join(tempDir.path, 'deleted.mp3');
      final commercial = commercialWith([
        CommercialTrack(id: 1, url: 'https://x/1.mp3', localPath: path),
      ]);

      expect(CommercialService.isCommercialLocallyAvailable(commercial), isFalse);
    });

    test('true for a commercial with no tracks (vacuously available)', () {
      final commercial = commercialWith(const []);

      expect(CommercialService.isCommercialLocallyAvailable(commercial), isTrue);
    });
  });
}
