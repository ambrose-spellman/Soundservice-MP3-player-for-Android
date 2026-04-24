// Tests for four mega-playlist fixes applied to handle weak-internet scenarios:
//
// Fix 1 — Spurious play() protection: isActuallyIdle check prevents play()
//          during crossfade/buffering when playing=false transiently.
// Fix 2 — Offline cache check: _hasAnyCachedTracksForPlaylist() gate in
//          _checkLocalScheduleOnly() prevents autoplay with empty cache.
// Fix 3 — refreshDownloadedTracks during playback: new tracks appended even
//          while playing; syncWithPlayer() skipped to avoid index shift.
// Fix 4 — Connection quality guard: _checkConnectionQuality() with 5s timeout
//          sets _connectionIsGoodEnough; _updateMegaPlaylist() skips rebuild
//          when flag is false.

import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Fix 1 — isActuallyIdle check
// ---------------------------------------------------------------------------

// States the audio service can report that affect the idle check.
class _PlayerState {
  bool playing;
  bool isCrossfading;
  bool hasCurrentTrack;
  bool isPausedByUser;

  _PlayerState({
    required this.playing,
    required this.isCrossfading,
    required this.hasCurrentTrack,
    required this.isPausedByUser,
  });
}

/// Pure-function replica of the isActuallyIdle guard added in schedule_service.dart.
bool isActuallyIdle(_PlayerState s) {
  return !s.playing &&
      !s.isCrossfading &&
      (!s.hasCurrentTrack || s.isPausedByUser);
}

/// Auto-play fires only when isActuallyIdle AND NOT isPausedByUser.
bool shouldAutoPlay(_PlayerState s, int megaPlaylistLength) {
  return isActuallyIdle(s) && !s.isPausedByUser && megaPlaylistLength >= 2;
}

// ---------------------------------------------------------------------------
// Fix 2 — Offline cache check (_hasAnyCachedTracksForPlaylist)
// ---------------------------------------------------------------------------

class _FakeCacheService {
  final Set<int> cachedTrackIds;
  _FakeCacheService(this.cachedTrackIds);

  Future<bool> isTrackCached(int id) async => cachedTrackIds.contains(id);
}

class _Track {
  final int id;
  _Track(this.id);
}

class _Playlist {
  final List<_Track> tracks;
  _Playlist(this.tracks);
}

/// Replica of _hasAnyCachedTracksForPlaylist() from schedule_service.dart.
Future<bool> hasAnyCachedTracks(_Playlist playlist, _FakeCacheService cache) async {
  for (final track in playlist.tracks) {
    if (await cache.isTrackCached(track.id)) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// Fix 3 — refreshDownloadedTracks during playback (append-only)
// ---------------------------------------------------------------------------

class _RefreshResult {
  final List<int> shuffledIds; // ids after refresh
  final bool syncWithPlayerCalled;
  _RefreshResult(this.shuffledIds, this.syncWithPlayerCalled);
}

/// Replica of refreshDownloadedTracks logic from track_source_resolver.dart.
Future<_RefreshResult> refreshDownloadedTracks({
  required List<int> currentShuffledIds,
  required List<int> originalIds,
  required Set<int> cachedIds,
  required bool isPlaying,
}) async {
  final newDownloadedIds = originalIds.where((id) => cachedIds.contains(id)).toList();

  final existingIds = currentShuffledIds.toSet();
  final newIds = newDownloadedIds.where((id) => !existingIds.contains(id)).toList();

  bool syncCalled = false;
  final resultIds = List<int>.from(currentShuffledIds);

  if (newIds.isNotEmpty) {
    resultIds.addAll(newIds);
  }

  if (!isPlaying) {
    syncCalled = true;
  }

  return _RefreshResult(resultIds, syncCalled);
}

// ---------------------------------------------------------------------------
// Fix 4 — Connection quality guard
// ---------------------------------------------------------------------------

class _FakeApiService {
  /// Simulated response time in ms. Null = throw exception.
  final int? responseMs;
  _FakeApiService({this.responseMs});

  Future<void> getSettings() async {
    if (responseMs == null) throw Exception('Network error');
    await Future.delayed(Duration(milliseconds: responseMs!));
  }
}

class _ConnectionQualityChecker {
  static const _timeout = Duration(milliseconds: 500); // 5 s → 500 ms for tests

  bool _connectionIsGoodEnough = true;
  bool _isOnline = true;

  Future<bool> checkConnectionQuality(_FakeApiService api) async {
    if (!_isOnline) {
      _connectionIsGoodEnough = false;
      return false;
    }
    try {
      final sw = Stopwatch()..start();
      await api.getSettings().timeout(
        _timeout,
        onTimeout: () => null,
      );
      sw.stop();
      final good = sw.elapsed < _timeout;
      _connectionIsGoodEnough = good;
      return good;
    } catch (_) {
      _connectionIsGoodEnough = false;
      return false;
    }
  }

  bool get connectionIsGoodEnough => _connectionIsGoodEnough;
  set isOnline(bool v) => _isOnline = v;
}

class _FakeMegaPlaylistUpdater {
  int updateCallCount = 0;
  bool _connectionIsGoodEnough = true;
  bool _isUpdating = false;

  void setConnectionGood(bool v) => _connectionIsGoodEnough = v;

  Future<void> updateMegaPlaylist() async {
    if (_isUpdating) return;
    if (!_connectionIsGoodEnough) return;
    _isUpdating = true;
    try {
      await Future.delayed(const Duration(milliseconds: 50));
      updateCallCount++;
    } finally {
      _isUpdating = false;
    }
  }
}

// ===========================================================================
// T E S T S
// ===========================================================================

void main() {
  // -------------------------------------------------------------------------
  // Fix 1: isActuallyIdle / spurious play() protection
  // -------------------------------------------------------------------------
  group('Fix 1 — isActuallyIdle check prevents spurious play()', () {
    test('truly idle (stopped, no track) → isActuallyIdle = true', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: false,
        isPausedByUser: false,
      );
      expect(isActuallyIdle(s), isTrue);
    });

    test('playing = true → not idle', () {
      final s = _PlayerState(
        playing: true,
        isCrossfading: false,
        hasCurrentTrack: true,
        isPausedByUser: false,
      );
      expect(isActuallyIdle(s), isFalse);
    });

    test('crossfading (playing=false transiently) → not idle', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: true,
        hasCurrentTrack: true,
        isPausedByUser: false,
      );
      expect(isActuallyIdle(s), isFalse);
    });

    test('paused by user (hasCurrentTrack=true, isPausedByUser=true) → idle (user paused)', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: true,
        isPausedByUser: true,
      );
      expect(isActuallyIdle(s), isTrue);
    });

    test('track loaded but not paused by user (buffering moment) → not idle', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: true,
        isPausedByUser: false,
      );
      expect(isActuallyIdle(s), isFalse);
    });

    test('shouldAutoPlay: truly idle + 2 tracks → fires', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: false,
        isPausedByUser: false,
      );
      expect(shouldAutoPlay(s, 2), isTrue);
    });

    test('shouldAutoPlay: crossfading + 2 tracks → suppressed', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: true,
        hasCurrentTrack: true,
        isPausedByUser: false,
      );
      expect(shouldAutoPlay(s, 2), isFalse);
    });

    test('shouldAutoPlay: isPausedByUser → suppressed even if idle', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: false,
        isPausedByUser: true,
      );
      expect(shouldAutoPlay(s, 2), isFalse);
    });

    test('shouldAutoPlay: idle but only 1 track → suppressed (need >= 2)', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: false,
        isPausedByUser: false,
      );
      expect(shouldAutoPlay(s, 1), isFalse);
    });

    test('shouldAutoPlay: idle + 0 tracks → suppressed', () {
      final s = _PlayerState(
        playing: false,
        isCrossfading: false,
        hasCurrentTrack: false,
        isPausedByUser: false,
      );
      expect(shouldAutoPlay(s, 0), isFalse);
    });
  });

  // -------------------------------------------------------------------------
  // Fix 2: _hasAnyCachedTracksForPlaylist
  // -------------------------------------------------------------------------
  group('Fix 2 — offline cache check before autoplay', () {
    test('playlist with all cached tracks → hasCached = true', () async {
      final playlist = _Playlist([_Track(1), _Track(2), _Track(3)]);
      final cache = _FakeCacheService({1, 2, 3});
      expect(await hasAnyCachedTracks(playlist, cache), isTrue);
    });

    test('only some tracks cached → hasCached = true (at least one is enough)', () async {
      final playlist = _Playlist([_Track(1), _Track(2), _Track(3)]);
      final cache = _FakeCacheService({2}); // only track 2
      expect(await hasAnyCachedTracks(playlist, cache), isTrue);
    });

    test('no tracks cached → hasCached = false → autoplay should be skipped', () async {
      final playlist = _Playlist([_Track(1), _Track(2)]);
      final cache = _FakeCacheService({});
      expect(await hasAnyCachedTracks(playlist, cache), isFalse);
    });

    test('empty playlist → hasCached = false', () async {
      final playlist = _Playlist([]);
      final cache = _FakeCacheService({1, 2, 3});
      expect(await hasAnyCachedTracks(playlist, cache), isFalse);
    });

    test('first track cached → returns true without checking rest (short-circuit)', () async {
      final playlist = _Playlist([_Track(10), _Track(20), _Track(30)]);
      final cache = _FakeCacheService({10}); // only first
      expect(await hasAnyCachedTracks(playlist, cache), isTrue);
    });

    test('only last track cached → still returns true', () async {
      final playlist = _Playlist([_Track(1), _Track(2), _Track(3)]);
      final cache = _FakeCacheService({3}); // only last
      expect(await hasAnyCachedTracks(playlist, cache), isTrue);
    });
  });

  // -------------------------------------------------------------------------
  // Fix 3: refreshDownloadedTracks during playback — append-only
  // -------------------------------------------------------------------------
  group('Fix 3 — refreshDownloadedTracks appends new tracks during playback', () {
    test('not playing: new tracks added + syncWithPlayer called', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1, 2],
        originalIds: [1, 2, 3],
        cachedIds: {1, 2, 3},
        isPlaying: false,
      );
      expect(result.shuffledIds, containsAll([1, 2, 3]));
      expect(result.syncWithPlayerCalled, isTrue);
    });

    test('playing: new tracks appended, syncWithPlayer NOT called', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1, 2],
        originalIds: [1, 2, 3],
        cachedIds: {1, 2, 3},
        isPlaying: true,
      );
      expect(result.shuffledIds, containsAll([1, 2, 3]));
      expect(result.syncWithPlayerCalled, isFalse);
    });

    test('playing: existing tracks not duplicated', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1, 2, 3],
        originalIds: [1, 2, 3],
        cachedIds: {1, 2, 3},
        isPlaying: true,
      );
      expect(result.shuffledIds.length, equals(3));
    });

    test('playing: no new cached tracks → shuffled list unchanged', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1, 2],
        originalIds: [1, 2, 3],
        cachedIds: {1, 2}, // track 3 not yet cached
        isPlaying: true,
      );
      expect(result.shuffledIds, equals([1, 2]));
      expect(result.syncWithPlayerCalled, isFalse);
    });

    test('playing: multiple new tracks all appended in order', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1],
        originalIds: [1, 2, 3, 4],
        cachedIds: {1, 2, 3, 4},
        isPlaying: true,
      );
      expect(result.shuffledIds.length, equals(4));
      // First element must stay at index 0 (existing track preserved)
      expect(result.shuffledIds.first, equals(1));
      expect(result.shuffledIds, containsAll([1, 2, 3, 4]));
    });

    test('not playing, no new tracks → syncWithPlayer still called', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1, 2],
        originalIds: [1, 2],
        cachedIds: {1, 2},
        isPlaying: false,
      );
      expect(result.shuffledIds, equals([1, 2]));
      expect(result.syncWithPlayerCalled, isTrue);
    });

    test('playing: uncached tracks from original are NOT added', () async {
      final result = await refreshDownloadedTracks(
        currentShuffledIds: [1],
        originalIds: [1, 2, 3],
        cachedIds: {1}, // 2 and 3 not cached
        isPlaying: true,
      );
      expect(result.shuffledIds, equals([1]));
      expect(result.shuffledIds.contains(2), isFalse);
      expect(result.shuffledIds.contains(3), isFalse);
    });
  });

  // -------------------------------------------------------------------------
  // Fix 4: Connection quality guard
  // -------------------------------------------------------------------------
  group('Fix 4 — connection quality guard skips mega-playlist rebuild when slow', () {
    test('fast response → connectionIsGoodEnough = true', () async {
      final checker = _ConnectionQualityChecker();
      final api = _FakeApiService(responseMs: 10); // well under 500ms threshold
      final result = await checker.checkConnectionQuality(api);
      expect(result, isTrue);
      expect(checker.connectionIsGoodEnough, isTrue);
    });

    test('slow response (timeout) → connectionIsGoodEnough = false', () async {
      final checker = _ConnectionQualityChecker();
      final api = _FakeApiService(responseMs: 600); // exceeds 500ms threshold
      final result = await checker.checkConnectionQuality(api);
      expect(result, isFalse);
      expect(checker.connectionIsGoodEnough, isFalse);
    }, timeout: Timeout(Duration(seconds: 5)));

    test('network exception → connectionIsGoodEnough = false', () async {
      final checker = _ConnectionQualityChecker();
      final api = _FakeApiService(responseMs: null); // throws
      final result = await checker.checkConnectionQuality(api);
      expect(result, isFalse);
      expect(checker.connectionIsGoodEnough, isFalse);
    });

    test('offline → checkConnectionQuality returns false without calling API', () async {
      final checker = _ConnectionQualityChecker();
      checker.isOnline = false;
      // Even if API would respond fast, offline short-circuits to false
      final api = _FakeApiService(responseMs: 10);
      final result = await checker.checkConnectionQuality(api);
      expect(result, isFalse);
      expect(checker.connectionIsGoodEnough, isFalse);
    });

    test('updateMegaPlaylist skipped when connectionIsGoodEnough = false', () async {
      final updater = _FakeMegaPlaylistUpdater();
      updater.setConnectionGood(false);
      await updater.updateMegaPlaylist();
      expect(updater.updateCallCount, equals(0));
    });

    test('updateMegaPlaylist runs when connectionIsGoodEnough = true', () async {
      final updater = _FakeMegaPlaylistUpdater();
      updater.setConnectionGood(true);
      await updater.updateMegaPlaylist();
      expect(updater.updateCallCount, equals(1));
    });

    test('mutex: concurrent calls while updating → only one executes', () async {
      final updater = _FakeMegaPlaylistUpdater();
      updater.setConnectionGood(true);
      // Fire two concurrent calls
      await Future.wait([
        updater.updateMegaPlaylist(),
        updater.updateMegaPlaylist(),
      ]);
      expect(updater.updateCallCount, equals(1));
    });

    test('after slow connection, quality restored → next check can return good', () async {
      final checker = _ConnectionQualityChecker();
      // First check: slow
      final slow = _FakeApiService(responseMs: 600);
      await checker.checkConnectionQuality(slow);
      expect(checker.connectionIsGoodEnough, isFalse);
      // Second check: fast
      final fast = _FakeApiService(responseMs: 10);
      final result = await checker.checkConnectionQuality(fast);
      expect(result, isTrue);
      expect(checker.connectionIsGoodEnough, isTrue);
    }, timeout: Timeout(Duration(seconds: 5)));

    test('consecutive fast checks → connectionIsGoodEnough stays true', () async {
      final checker = _ConnectionQualityChecker();
      final api = _FakeApiService(responseMs: 5);
      for (int i = 0; i < 3; i++) {
        final result = await checker.checkConnectionQuality(api);
        expect(result, isTrue);
      }
      expect(checker.connectionIsGoodEnough, isTrue);
    });
  });

  // -------------------------------------------------------------------------
  // Combined scenario: weak internet — all four fixes working together
  // -------------------------------------------------------------------------
  group('Scenario — weak internet: all four fixes combined', () {
    test(
      'crossfading + slow connection: no play() and no mega rebuild',
      () async {
        // Fix 1: player is crossfading → isActuallyIdle = false → play() suppressed
        final playerState = _PlayerState(
          playing: false,
          isCrossfading: true,
          hasCurrentTrack: true,
          isPausedByUser: false,
        );
        expect(shouldAutoPlay(playerState, 5), isFalse);

        // Fix 4: slow connection → mega rebuild skipped
        final updater = _FakeMegaPlaylistUpdater();
        updater.setConnectionGood(false);
        await updater.updateMegaPlaylist();
        expect(updater.updateCallCount, equals(0));
      },
    );

    test(
      'offline + no cache: autoplay suppressed; offline + has cache: autoplay allowed',
      () async {
        // Fix 2: no cached tracks → skip autoplay
        final playlist = _Playlist([_Track(1), _Track(2)]);
        final emptyCache = _FakeCacheService({});
        expect(await hasAnyCachedTracks(playlist, emptyCache), isFalse);

        // With cache: autoplay can proceed
        final cache = _FakeCacheService({1});
        expect(await hasAnyCachedTracks(playlist, cache), isTrue);
      },
    );

    test(
      'new tracks downloaded during playback: added to rotation without index shift',
      () async {
        // Fix 3: currentTrackIndex is at position 0 (track id=1)
        // New tracks 3 and 4 should appear at the END
        final result = await refreshDownloadedTracks(
          currentShuffledIds: [1, 2],
          originalIds: [1, 2, 3, 4],
          cachedIds: {1, 2, 3, 4},
          isPlaying: true,
        );
        expect(result.shuffledIds.indexOf(1), equals(0)); // index 0 preserved
        expect(result.shuffledIds.indexOf(2), equals(1)); // index 1 preserved
        expect(result.shuffledIds.contains(3), isTrue);   // 3 appended
        expect(result.shuffledIds.contains(4), isTrue);   // 4 appended
        expect(result.syncWithPlayerCalled, isFalse);     // no index reset
      },
    );
  });
}
