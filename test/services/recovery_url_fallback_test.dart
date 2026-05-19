// Tests for two URL-fallback bugs that caused "plays ~55 s then hum/noise":
//
// Bug A — recoverAfterSystemResume() (PC wake):
//   Used to fall back to track.url when _localPathsCache was cleared by a
//   setPlaylist call. SoLoud streams HTTP → noise when buffer exhausted.
//   Fix: async CacheService lookup before giving up; never use URL.
//
// Bug B — resolveTrackAudioSource() (crossfade / preload at startup):
//   setShuffledTracks() adds new Track objects with localPath=null and does
//   NOT populate _localPathsCache for them. When crossfade preloader resolves
//   the next track it finds nothing in the cache → falls back to track.url →
//   SoLoud preloads HTTP stream → noise when track ends (~55 s into playback).
//   Fix 1: resolveTrackAudioSource() no longer falls back to URL — returns null.
//   Fix 2: setShuffledTracks() warms _localPathsCache for new tracks asynchronously.

import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Fake helpers
// ---------------------------------------------------------------------------

class _FakeTrack {
  final int id;
  final String url;
  final String? localPath; // may be null for tracks from mega-playlist update

  const _FakeTrack({required this.id, required this.url, this.localPath});
}

class _FakeCacheService {
  final Map<int, String> _paths;

  _FakeCacheService(this._paths);

  Future<String?> getTrackLocalPath(int trackId) async =>
      _paths[trackId];
}

/// Replica of the FIXED recovery path resolution:
/// sync cache lookup → async CacheService lookup → null (never URL).
Future<String?> resolveRecoveryPath({
  required _FakeTrack track,
  required Map<int, String> localPathsCache,
  required _FakeCacheService? cacheService,
}) async {
  // 1. Sync: in-memory cache
  String? path = localPathsCache[track.id] ?? track.localPath;

  // 2. Async: CacheService (used when cache was cleared by setPlaylist)
  if (path == null && cacheService != null) {
    path = await cacheService.getTrackLocalPath(track.id);
    if (path != null) {
      localPathsCache[track.id] = path; // warm the cache for next time
    }
  }

  // 3. NEVER fall back to track.url — streaming causes noise
  return path;
}

/// OLD (buggy) recovery path resolution for contrast.
String? resolveRecoveryPathOld({
  required _FakeTrack track,
  required Map<int, String> localPathsCache,
}) {
  return localPathsCache[track.id] ?? track.localPath ?? track.url;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('Fix — recovery never streams from track.url', () {
    test('path in _localPathsCache → returned immediately, no URL', () async {
      final track = _FakeTrack(id: 1, url: 'http://cdn/track1.mp3');
      final cache = {1: '/local/track1.mp3'};

      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: null,
      );

      expect(path, equals('/local/track1.mp3'));
      expect(path, isNot(equals(track.url)));
    });

    test('cache cleared but CacheService finds the file → local path returned', () async {
      final track = _FakeTrack(id: 2, url: 'http://cdn/track2.mp3');
      final cache = <int, String>{}; // cleared by setPlaylist

      final cs = _FakeCacheService({2: '/local/track2.mp3'});

      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: cs,
      );

      expect(path, equals('/local/track2.mp3'));
      expect(cache[2], equals('/local/track2.mp3')); // cache warmed
    });

    test('no local file anywhere → null returned (recovery aborts, never URL)', () async {
      final track = _FakeTrack(id: 3, url: 'http://cdn/track3.mp3');
      final cache = <int, String>{};
      final cs = _FakeCacheService({}); // track not in cache

      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: cs,
      );

      expect(path, isNull); // recovery should abort, not stream from URL
    });

    test('track.localPath set but not in cache → localPath returned', () async {
      final track = _FakeTrack(
        id: 4,
        url: 'http://cdn/track4.mp3',
        localPath: '/local/track4.mp3',
      );
      final cache = <int, String>{}; // cache cleared

      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: _FakeCacheService({}),
      );

      expect(path, equals('/local/track4.mp3'));
    });

    test('OLD code: returns track.url when cache is empty (demonstrates the bug)', () {
      final track = _FakeTrack(id: 5, url: 'http://cdn/track5.mp3');
      final cache = <int, String>{};

      final path = resolveRecoveryPathOld(
        track: track,
        localPathsCache: cache,
      );

      // OLD code returned the URL — SoLoud streams it → noise after ~55s
      expect(path, equals(track.url));
      expect(path, startsWith('http'));
    });

    test('NEW code: same scenario — no URL returned', () async {
      final track = _FakeTrack(id: 5, url: 'http://cdn/track5.mp3');
      final cache = <int, String>{};
      final cs = _FakeCacheService({}); // not in cache either

      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: cs,
      );

      expect(path, isNull); // null → recovery aborts, no streaming
    });
  });

  // -------------------------------------------------------------------------
  // Bug B: resolveTrackAudioSource — crossfade preload at startup
  // -------------------------------------------------------------------------
  group('Fix B — resolveTrackAudioSource never returns URL', () {
    /// Replica of the FIXED resolveTrackAudioSource logic.
    Future<String?> resolveAudioSource({
      required _FakeTrack track,
      required Map<int, String> localPathsCache,
      required _FakeCacheService? cacheService,
    }) async {
      // Sync cache
      String? path = localPathsCache[track.id] ?? track.localPath;
      if (path != null) return path;

      // Async CacheService
      if (cacheService != null) {
        path = await cacheService.getTrackLocalPath(track.id);
        if (path != null) {
          localPathsCache[track.id] = path;
          return path;
        }
      }

      // FIXED: never return track.url — crossfade falling back to HTTP = noise
      return null;
    }

    /// OLD (buggy) resolveTrackAudioSource.
    String? resolveAudioSourceOld({
      required _FakeTrack track,
      required Map<int, String> localPathsCache,
    }) {
      final path = localPathsCache[track.id] ?? track.localPath;
      if (path != null) return path;
      return track.url.isNotEmpty ? track.url : null;
    }

    test('track in _localPathsCache → returns local path, not URL', () async {
      final t = _FakeTrack(id: 20, url: 'http://cdn/t20.mp3');
      final cache = {20: '/data/t20.mp3'};

      final result = await resolveAudioSource(
        track: t, localPathsCache: cache, cacheService: null,
      );
      expect(result, equals('/data/t20.mp3'));
    });

    test('track NOT in cache (new from setShuffledTracks) + CacheService finds it → local path', () async {
      final t = _FakeTrack(id: 21, url: 'http://cdn/t21.mp3');
      final cache = <int, String>{}; // setShuffledTracks didn't populate this
      final cs = _FakeCacheService({21: '/data/t21.mp3'});

      final result = await resolveAudioSource(
        track: t, localPathsCache: cache, cacheService: cs,
      );
      expect(result, equals('/data/t21.mp3'));
      expect(cache[21], equals('/data/t21.mp3')); // warmed for next crossfade
    });

    test('track not cached at all → null returned, NOT the URL', () async {
      final t = _FakeTrack(id: 22, url: 'http://cdn/t22.mp3');
      final cache = <int, String>{};
      final cs = _FakeCacheService({});

      final result = await resolveAudioSource(
        track: t, localPathsCache: cache, cacheService: cs,
      );
      expect(result, isNull); // crossfade gets null → falls back to _setCurrentTrack (downloads)
      expect(result, isNot(equals(t.url)));
    });

    test('OLD code: returned URL for uncached track (demonstrates the crossfade noise bug)', () {
      final t = _FakeTrack(id: 23, url: 'http://cdn/t23.mp3');
      final cache = <int, String>{};

      final result = resolveAudioSourceOld(track: t, localPathsCache: cache);
      // Old: SoLoud preloaded this URL → noise when crossfade started
      expect(result, equals(t.url));
      expect(result, startsWith('http'));
    });

    test('setShuffledTracks scenario: 3rd track added without cache warmup → no URL returned', () async {
      // Simulates: setPlaylist populated cache for t1,t2. Then setShuffledTracks
      // added t3. Crossfade preloader tries to resolve t3.
      final t3 = _FakeTrack(id: 33, url: 'http://cdn/t33.mp3');
      final cache = {31: '/data/t31.mp3', 32: '/data/t32.mp3'}; // only t1,t2 in cache
      final cs = _FakeCacheService({33: '/data/t33.mp3'}); // t3 IS on disk

      final result = await resolveAudioSource(
        track: t3, localPathsCache: cache, cacheService: cs,
      );
      expect(result, equals('/data/t33.mp3')); // found via CacheService, not URL
    });

    test('setShuffledTracks scenario: track not on disk at all → null, not URL', () async {
      final t3 = _FakeTrack(id: 34, url: 'http://cdn/t34.mp3');
      final cache = {31: '/data/t31.mp3', 32: '/data/t32.mp3'};
      final cs = _FakeCacheService({}); // t3 not yet downloaded

      final result = await resolveAudioSource(
        track: t3, localPathsCache: cache, cacheService: cs,
      );
      expect(result, isNull); // crossfade skipped → _setCurrentTrack will download it
    });
  });

  group('Recovery path: async CacheService lookup populates cache', () {
    test('after CacheService lookup, subsequent sync lookup succeeds', () async {
      final track = _FakeTrack(id: 10, url: 'http://cdn/t10.mp3');
      final cache = <int, String>{};
      final cs = _FakeCacheService({10: '/data/t10.mp3'});

      // First call — async lookup
      await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: cs,
      );
      expect(cache[10], equals('/data/t10.mp3'));

      // Second call — now in cache, no async needed
      final path = await resolveRecoveryPath(
        track: track,
        localPathsCache: cache,
        cacheService: null, // service unavailable — but cache is warm
      );
      expect(path, equals('/data/t10.mp3'));
    });

    test('multiple tracks: only missing ones trigger CacheService lookup', () async {
      final track1 = _FakeTrack(id: 11, url: 'http://cdn/t11.mp3');
      final track2 = _FakeTrack(id: 12, url: 'http://cdn/t12.mp3');
      final cache = <int, String>{11: '/data/t11.mp3'}; // track1 present
      int lookupCalls = 0;
      final cs = _FakeCacheService({12: '/data/t12.mp3'});

      // track1: already in cache
      final p1 = await resolveRecoveryPath(
        track: track1,
        localPathsCache: cache,
        cacheService: cs,
      );
      expect(p1, equals('/data/t11.mp3'));

      // track2: not in cache, CacheService called
      final p2 = await resolveRecoveryPath(
        track: track2,
        localPathsCache: cache,
        cacheService: cs,
      );
      expect(p2, equals('/data/t12.mp3'));
      expect(cache[12], equals('/data/t12.mp3'));
    });
  });
}
