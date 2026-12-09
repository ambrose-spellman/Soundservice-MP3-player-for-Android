// Regression tests for the bucket-traffic complaint (Dec 2026): new points
// kept generating download traffic for days, and points whose library is
// bigger than the cache limit (Тоймарт: ~800 tracks ≈ 8 GB vs 6 GB limit)
// never stopped.
//
// Root causes, each locked in by a group below:
//  1. Duplicate downloads: CacheService's "already downloading" flag was set
//     only after several awaits, so two of the five parallel download entry
//     points could both pass the check and fetch the same file. Now a
//     single-flight map (CacheService.singleFlight) is filled synchronously.
//  2. Endless evict → re-download: when the cache hit its limit, the gate
//     LRU-evicted tracks of the CURRENT schedule, while onTrackStarted kept
//     downloading 2 new tracks per played track. Now schedule tracks are
//     never evicted automatically; the limit is split between playlists by
//     share (CacheService.hasRoomForDownload) and a playlist that filled its
//     share simply stops downloading.
//  3. Endless re-download of complete files: a file whose decoded duration
//     was <90% of the API duration was deleted after every play. When the
//     download size matched the server's Content-Length the file is complete
//     and the DB duration is wrong — the file is kept now
//     (AudioPlayerService.shouldDeleteForShortDuration).
//  4. 15 GB option replaced by 16 GB without silently dropping existing
//     15 GB points back to the 6 GB default.
//
// Not covered here: real HTTP downloads and native decoding — verify on a
// device log: no "REPEAT DOWNLOAD" lines, a single "Cache limit: no room for
// new downloads" line once the cache is full, and "Content-Length present".

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/models/cached_track.dart';
import 'package:sound_service/providers/app_provider.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/cache_service.dart';

void main() {
  group('CacheService.singleFlight — one download per track', () {
    test('five concurrent calls start the download once and share the result',
        () async {
      final inFlight = <int, Future<String>>{};
      final gate = Completer<String>();
      var starts = 0;
      Future<String> start() {
        starts++;
        return gate.future;
      }

      final calls = [
        for (var i = 0; i < 5; i++) CacheService.singleFlight(inFlight, 42, start),
      ];
      expect(starts, 1);
      gate.complete('file');
      expect(await Future.wait(calls), everyElement('file'));
    });

    test('entry is released after completion, so a later call starts anew',
        () async {
      final inFlight = <int, Future<int>>{};
      var starts = 0;
      await CacheService.singleFlight(inFlight, 1, () async => ++starts);
      await Future<void>.delayed(Duration.zero);
      expect(inFlight, isEmpty);
      await CacheService.singleFlight(inFlight, 1, () async => ++starts);
      expect(starts, 2);
    });

    test('a failed download releases its entry too', () async {
      final inFlight = <int, Future<int>>{};
      await expectLater(
        CacheService.singleFlight<int>(inFlight, 7, () async => throw 'net'),
        throwsA('net'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(inFlight, isEmpty);
    });

    test('a newer entry is not removed when an old cleared one completes',
        () async {
      final inFlight = <int, Future<int>>{};
      final old = Completer<int>();
      CacheService.singleFlight(inFlight, 5, () => old.future);
      inFlight.clear(); // logout: cancelAllDownloads()
      final fresh = Completer<int>();
      CacheService.singleFlight(inFlight, 5, () => fresh.future);
      old.complete(0);
      await Future<void>.delayed(Duration.zero);
      expect(inFlight.containsKey(5), isTrue);
      fresh.complete(1);
    });

    test('different tracks download independently', () {
      final inFlight = <int, Future<int>>{};
      var starts = 0;
      CacheService.singleFlight(inFlight, 1, () => Completer<int>().future..ignore());
      CacheService.singleFlight(inFlight, 2, () {
        starts++;
        return Completer<int>().future;
      });
      expect(starts, 1);
      expect(inFlight.keys, unorderedEquals([1, 2]));
    });
  });

  group('CacheService.hasRoomForDownload — no evict/re-download loop', () {
    Map<int, int> sized(Iterable<int> ids, int bytes) =>
        {for (final id in ids) id: bytes};
    Set<int> range(int from, int count) =>
        {for (var i = from; i < from + count; i++) i};

    test('full cache → no new downloads (nothing gets evicted instead)', () {
      expect(
        CacheService.hasRoomForDownload(
          trackId: 999,
          trackBytes: sized(range(1, 600), 10),
          totalBytes: 6000,
          limitBytes: 6000,
          playlistTrackIds: {1: range(1, 800)},
        ),
        isFalse,
      );
    });

    test('single big playlist keeps downloading until the cache is full', () {
      expect(
        CacheService.hasRoomForDownload(
          trackId: 700,
          trackBytes: sized(range(1, 590), 10),
          totalBytes: 5900,
          limitBytes: 6000,
          playlistTrackIds: {1: range(1, 800)},
        ),
        isTrue,
      );
    });

    test('morning playlist below its share can still download '
        '(bug: "player did not start in the morning")', () {
      // Evening playlist (ids 101..200) filled 1500 of 2000; morning (1..100) has nothing.
      expect(
        CacheService.hasRoomForDownload(
          trackId: 5,
          trackBytes: sized(range(101, 100), 15),
          totalBytes: 1500,
          limitBytes: 2000,
          playlistTrackIds: {1: range(1, 100), 2: range(101, 100)},
        ),
        isTrue,
      );
    });

    test('playlist over its share cannot take space reserved for another', () {
      expect(
        CacheService.hasRoomForDownload(
          trackId: 150,
          trackBytes: sized(range(101, 99), 15),
          totalBytes: 1485,
          limitBytes: 2000,
          playlistTrackIds: {1: range(1, 100), 2: range(101, 100)},
        ),
        isFalse,
      );
    });

    test('a fully downloaded small playlist gives its unused share away', () {
      // A: 10 tracks, all cached (50 B of its 100 B share). B: 90 tracks at its 900 B share.
      expect(
        CacheService.hasRoomForDownload(
          trackId: 95,
          trackBytes: {...sized(range(1, 10), 5), ...sized(range(11, 80), 11)},
          totalBytes: 50 + 880,
          limitBytes: 1000,
          playlistTrackIds: {1: range(1, 10), 2: range(11, 90)},
        ),
        isTrue,
      );
    });

    test('no playlist info yet → only the total limit decides', () {
      expect(
        CacheService.hasRoomForDownload(
          trackId: 1,
          trackBytes: const {},
          totalBytes: 10,
          limitBytes: 100,
        ),
        isTrue,
      );
    });
  });

  group('AudioPlayerService.shouldDeleteForShortDuration', () {
    const short = Duration(seconds: 60);

    test('complete file (size confirmed by server) is kept even if short', () {
      expect(
        AudioPlayerService.shouldDeleteForShortDuration(
          actual: short,
          expectedSeconds: 200,
          sizeConfirmedByServer: true,
        ),
        isFalse,
      );
    });

    test('unconfirmed short file is still treated as truncated', () {
      for (final confirmed in [null, false]) {
        expect(
          AudioPlayerService.shouldDeleteForShortDuration(
            actual: short,
            expectedSeconds: 200,
            sizeConfirmedByServer: confirmed,
          ),
          isTrue,
        );
      }
    });

    test('normal-length file is never deleted', () {
      expect(
        AudioPlayerService.shouldDeleteForShortDuration(
          actual: const Duration(seconds: 195),
          expectedSeconds: 200,
          sizeConfirmedByServer: null,
        ),
        isFalse,
      );
    });
  });

  group('CachedTrack.audioSizeConfirmedByServer persistence', () {
    test('round-trips through metadata JSON', () {
      final t = CachedTrack(
        id: 1,
        title: 't',
        artist: 'a',
        url: 'u',
        duration: 10,
        audioPath: 'x',
        cachedAt: DateTime(2026),
        audioSizeConfirmedByServer: true,
      );
      final back = CachedTrack.fromJson(
        jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>,
      );
      expect(back.audioSizeConfirmedByServer, isTrue);
    });

    test('metadata written by older versions reads as unknown (null)', () {
      final back = CachedTrack.fromJson({
        'id': 1,
        'title': 't',
        'artist': 'a',
        'url': 'u',
        'duration': 10,
        'audio_path': 'x',
        'cached_at': DateTime(2026).toIso8601String(),
      });
      expect(back.audioSizeConfirmedByServer, isNull);
    });
  });

  group('AppProvider.normalizeSavedCacheLimitGb', () {
    test('15 GB points move to 16 GB, not back to the 6 GB default', () {
      expect(AppProvider.normalizeSavedCacheLimitGb(15), 16);
    });

    test('valid values are kept, unknown/missing fall back to default', () {
      expect(AppProvider.normalizeSavedCacheLimitGb(0), 0);
      expect(AppProvider.normalizeSavedCacheLimitGb(16), 16);
      expect(AppProvider.normalizeSavedCacheLimitGb(2), 2);
      expect(AppProvider.normalizeSavedCacheLimitGb(null),
          AppProvider.defaultCacheLimitGb);
      expect(AppProvider.normalizeSavedCacheLimitGb(99),
          AppProvider.defaultCacheLimitGb);
    });

    test('16 GB is offered in settings', () {
      expect(AppProvider.cacheLimitGbOptions, contains(16));
      expect(AppProvider.cacheLimitGbOptions, isNot(contains(15)));
    });
  });

  group('evictLruUntilUnderLimit (manual limit decrease) — unscheduled first',
      () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('traffic_guards_');
    });

    tearDown(() async {
      CacheService.playlistTrackIdsProvider = null;
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    Future<void> makeTrack(int id, DateTime lastPlayedAt) async {
      final dir = Directory(p.join(tempDir.path, 'track_cache', '$id'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'audio.mp3')).writeAsBytes(List.filled(1024, 0));
      await File(p.join(dir.path, 'metadata.json')).writeAsString(jsonEncode({
        'id': id,
        'title': 't',
        'artist': 'a',
        'url': 'u',
        'duration': 1,
        'audio_path': p.join(dir.path, 'audio.mp3'),
        'cached_at': lastPlayedAt.toIso8601String(),
        'last_played_at': lastPlayedAt.toIso8601String(),
      }));
    }

    test('a track removed from all playlists goes before an older scheduled one',
        () async {
      await makeTrack(1, DateTime(2026, 1, 1)); // scheduled, oldest
      await makeTrack(2, DateTime(2026, 6, 1)); // not in any playlist, newest
      CacheService.playlistTrackIdsProvider = () => {10: {1}};

      // Total counts metadata.json files too (~2 × 250 B): a 1800 B limit
      // fits exactly one track, so exactly one must go.
      await CacheService().evictLruUntilUnderLimit(1800, cacheDir: tempDir);

      expect(
        File(p.join(tempDir.path, 'track_cache', '1', 'audio.mp3')).existsSync(),
        isTrue,
      );
      expect(Directory(p.join(tempDir.path, 'track_cache', '2')).existsSync(),
          isFalse);
    });
  });
}
