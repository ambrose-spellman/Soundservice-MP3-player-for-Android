// Tests for three fixes applied after the mega-playlist session:
//
// Fix A — Cache-first initialization: if cache exists, skip blocking API call
//          and start immediately; getSongIsRandomSetting uses 5-second timeout.
// Fix B — Watchdog timer cancelled in recoverAfterSystemResume(): stale watchdog
//          from a previous navigation must not fire after PC wakes.
// Fix C — setShuffledTracks skips entirely when _isNavigating=true, preventing
//          list/index mismatch that accumulates over days of operation.

import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

// ===========================================================================
// Fix A — Cache-first initialization
// ===========================================================================

class _FakeApiService {
  int getPlaylistsCalls = 0;
  int getSettingsCalls = 0;
  final int? playlistsResponseMs; // null = throw
  final int? settingsResponseMs;  // null = throw

  _FakeApiService({this.playlistsResponseMs, this.settingsResponseMs});

  Future<List<String>> getPlaylists() async {
    getPlaylistsCalls++;
    if (playlistsResponseMs == null) throw Exception('network error');
    await Future.delayed(Duration(milliseconds: playlistsResponseMs!));
    return ['playlist_1', 'playlist_2'];
  }

  Future<bool?> getSongIsRandomSetting() async {
    getSettingsCalls++;
    if (settingsResponseMs == null) throw Exception('network error');
    await Future.delayed(Duration(milliseconds: settingsResponseMs!));
    return true;
  }
}

/// Replica of the cache-first initialize() logic from schedule_service.dart.
Future<bool> cacheFirstInitialize({
  required List<String> cachedPlaylists,
  required _FakeApiService api,
  Duration apiTimeout = const Duration(milliseconds: 200),
  Duration settingsTimeout = const Duration(milliseconds: 100),
}) async {
  // Step 1: load cache immediately
  final hasCache = cachedPlaylists.isNotEmpty;

  List<String> playlists = List.from(cachedPlaylists);

  // Step 2: API strategy depends on cache
  if (hasCache) {
    // Use cache — don't block startup with API call
    // (API refreshes via periodic timer)
  } else {
    // No cache — must wait for API with shorter timeout
    try {
      final fresh = await api.getPlaylists().timeout(apiTimeout);
      playlists = fresh;
    } catch (_) {
      return false; // no cache + no network = fail
    }
  }

  // Step 3: load settings with short timeout (non-critical)
  try {
    await api.getSongIsRandomSetting().timeout(
      settingsTimeout,
      onTimeout: () => null,
    );
  } catch (_) {
    // ignore — use default
  }

  return playlists.isNotEmpty;
}

// ===========================================================================
// Fix B — Watchdog timer cancelled in recoverAfterSystemResume()
// ===========================================================================

class _NavigationState {
  bool isNavigating = false;
  Timer? watchdogTimer;
  int watchdogFiredCount = 0;

  void startNavWatchdog([Duration timeout = const Duration(milliseconds: 100)]) {
    watchdogTimer?.cancel();
    watchdogTimer = Timer(timeout, () {
      if (isNavigating) {
        isNavigating = false;
        watchdogFiredCount++;
      }
    });
  }

  /// Replica of recoverAfterSystemResume() — WITH the watchdog-cancel fix.
  void recoverAfterSystemResume() {
    watchdogTimer?.cancel(); // FIX: cancel before resetting flag
    watchdogTimer = null;
    isNavigating = false;
  }

  /// Old version WITHOUT the fix (for contrast).
  void recoverAfterSystemResumeOld() {
    isNavigating = false;
    // watchdog NOT cancelled — can fire after recovery
  }
}

// ===========================================================================
// Fix C — setShuffledTracks skips entirely during navigation
// ===========================================================================

class _AudioState {
  List<int> shuffledTrackIds = [];
  int currentTrackIndex = 0;
  bool isNavigating = false;
  int skippedUpdates = 0;

  /// Replica of setShuffledTracks() AFTER the fix:
  /// skip the whole update (list + index sync) when _isNavigating=true.
  void setShuffledTracks(List<int> newIds) {
    if (newIds.isEmpty) {
      shuffledTrackIds = [];
      return;
    }

    if (isNavigating) {
      skippedUpdates++;
      return; // FIX: skip entirely, not just the index sync
    }

    shuffledTrackIds = List.from(newIds);
    // Sync index: find current playing track in new list
    if (currentTrackIndex >= shuffledTrackIds.length) {
      currentTrackIndex = 0;
    }
  }

  /// Old version: updates list but skips index sync during navigation.
  void setShuffledTracksOld(List<int> newIds, int currentlyPlayingId) {
    if (newIds.isEmpty) {
      shuffledTrackIds = [];
      return;
    }

    shuffledTrackIds = List.from(newIds); // list updated!

    if (isNavigating) {
      return; // index NOT synced — BUG: index may now be wrong for new list
    }

    // Sync index
    final idx = shuffledTrackIds.indexOf(currentlyPlayingId);
    if (idx >= 0) currentTrackIndex = idx;
  }
}

// ===========================================================================
// T E S T S
// ===========================================================================

void main() {
  // -------------------------------------------------------------------------
  // Fix A: Cache-first initialization
  // -------------------------------------------------------------------------
  group('Fix A — cache-first initialization', () {
    test('with cache: init succeeds without calling getPlaylists()', () async {
      final api = _FakeApiService(playlistsResponseMs: 50);
      final result = await cacheFirstInitialize(
        cachedPlaylists: ['playlist_A', 'playlist_B'],
        api: api,
      );
      expect(result, isTrue);
      expect(api.getPlaylistsCalls, equals(0)); // API NOT called
    });

    test('with cache + slow API: init still succeeds instantly (no wait)', () async {
      final api = _FakeApiService(playlistsResponseMs: 5000); // very slow
      final sw = Stopwatch()..start();
      final result = await cacheFirstInitialize(
        cachedPlaylists: ['playlist_A'],
        api: api,
        apiTimeout: const Duration(milliseconds: 200),
      );
      sw.stop();
      expect(result, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(150)); // didn't wait for API
    });

    test('without cache + fast API: init succeeds after API call', () async {
      final api = _FakeApiService(playlistsResponseMs: 50);
      final result = await cacheFirstInitialize(
        cachedPlaylists: [],
        api: api,
      );
      expect(result, isTrue);
      expect(api.getPlaylistsCalls, equals(1));
    });

    test('without cache + API timeout: init fails gracefully', () async {
      final api = _FakeApiService(playlistsResponseMs: 500); // slower than timeout
      final result = await cacheFirstInitialize(
        cachedPlaylists: [],
        api: api,
        apiTimeout: const Duration(milliseconds: 100),
      );
      expect(result, isFalse);
    }, timeout: Timeout(Duration(seconds: 5)));

    test('without cache + API exception: init fails gracefully', () async {
      final api = _FakeApiService(playlistsResponseMs: null); // throws
      final result = await cacheFirstInitialize(
        cachedPlaylists: [],
        api: api,
      );
      expect(result, isFalse);
    });

    test('getSongIsRandomSetting: slow response → timeout → returns null (uses default)', () async {
      final api = _FakeApiService(
        playlistsResponseMs: 10,
        settingsResponseMs: 500, // slower than 100ms timeout
      );
      // Should not throw — should just use default
      final result = await cacheFirstInitialize(
        cachedPlaylists: ['p1'],
        api: api,
        settingsTimeout: const Duration(milliseconds: 100),
      );
      expect(result, isTrue); // init succeeds despite slow settings
    }, timeout: Timeout(Duration(seconds: 5)));

    test('getSongIsRandomSetting: network error → init still succeeds', () async {
      final api = _FakeApiService(
        playlistsResponseMs: 10,
        settingsResponseMs: null, // throws
      );
      final result = await cacheFirstInitialize(
        cachedPlaylists: ['p1'],
        api: api,
      );
      expect(result, isTrue);
    });

    test('with cache: getSongIsRandomSetting still called (settings loaded from server)', () async {
      final api = _FakeApiService(
        playlistsResponseMs: 10,
        settingsResponseMs: 10,
      );
      await cacheFirstInitialize(
        cachedPlaylists: ['p1'],
        api: api,
      );
      expect(api.getSettingsCalls, equals(1)); // settings still fetched
    });
  });

  // -------------------------------------------------------------------------
  // Fix B: Watchdog cancelled in recoverAfterSystemResume
  // -------------------------------------------------------------------------
  group('Fix B — watchdog timer cancelled in recoverAfterSystemResume()', () {
    test('recovery cancels watchdog — stale watchdog does NOT fire after wake', () async {
      final nav = _NavigationState();
      nav.isNavigating = true;
      nav.startNavWatchdog(const Duration(milliseconds: 50));

      // PC "wakes" — recovery runs
      nav.recoverAfterSystemResume();

      // Wait longer than the watchdog timeout
      await Future.delayed(const Duration(milliseconds: 150));

      expect(nav.isNavigating, isFalse); // was already reset by recovery
      expect(nav.watchdogFiredCount, equals(0)); // watchdog was cancelled, never fired
      expect(nav.watchdogTimer, isNull);
    });

    test('OLD recovery: stale watchdog fires after wake (demonstrates the bug)', () async {
      final nav = _NavigationState();
      nav.isNavigating = true;
      nav.startNavWatchdog(const Duration(milliseconds: 50));

      // Old recovery: only resets isNavigating, does NOT cancel watchdog
      nav.recoverAfterSystemResumeOld();

      // Watchdog is still scheduled
      expect(nav.watchdogTimer, isNotNull);

      // After timeout, old watchdog fires — but isNavigating was already false,
      // so no side effect in this case. However in a race it could fire mid-navigation.
      await Future.delayed(const Duration(milliseconds: 150));
      expect(nav.watchdogFiredCount, equals(0)); // no effect since flag was false
    });

    test('recovery: new navigation after wake gets its own fresh watchdog', () async {
      final nav = _NavigationState();
      nav.isNavigating = true;
      nav.startNavWatchdog(const Duration(milliseconds: 50));

      nav.recoverAfterSystemResume(); // cancels old watchdog

      // Start new navigation
      nav.isNavigating = true;
      nav.startNavWatchdog(const Duration(milliseconds: 200));

      // Old watchdog timeout passes — must NOT fire and reset our new navigation
      await Future.delayed(const Duration(milliseconds: 100));
      expect(nav.isNavigating, isTrue); // new navigation still running

      // New watchdog fires correctly after its own timeout
      await Future.delayed(const Duration(milliseconds: 150));
      expect(nav.isNavigating, isFalse);
      expect(nav.watchdogFiredCount, equals(1));
    });

    test('recovery without prior watchdog: no error (null-safe)', () {
      final nav = _NavigationState();
      nav.isNavigating = true;
      // No watchdog started
      expect(() => nav.recoverAfterSystemResume(), returnsNormally);
      expect(nav.isNavigating, isFalse);
    });

    test('recovery called multiple times: idempotent', () {
      final nav = _NavigationState();
      nav.isNavigating = true;
      nav.startNavWatchdog(const Duration(milliseconds: 200));
      nav.recoverAfterSystemResume();
      nav.recoverAfterSystemResume(); // second call
      expect(nav.isNavigating, isFalse);
      expect(nav.watchdogTimer, isNull);
    });
  });

  // -------------------------------------------------------------------------
  // Fix C: setShuffledTracks skips entirely during navigation
  // -------------------------------------------------------------------------
  group('Fix C — setShuffledTracks skips entirely during navigation', () {
    test('not navigating: list updated normally', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3]
        ..currentTrackIndex = 1
        ..isNavigating = false;

      audio.setShuffledTracks([10, 20, 30, 40]);

      expect(audio.shuffledTrackIds, equals([10, 20, 30, 40]));
      expect(audio.skippedUpdates, equals(0));
    });

    test('navigating: entire update skipped — list stays unchanged', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3]
        ..currentTrackIndex = 1
        ..isNavigating = true;

      audio.setShuffledTracks([10, 20, 30, 40]);

      expect(audio.shuffledTrackIds, equals([1, 2, 3])); // unchanged
      expect(audio.currentTrackIndex, equals(1));        // unchanged
      expect(audio.skippedUpdates, equals(1));
    });

    test('navigating: index does NOT drift out of bounds when list shrinks', () {
      final audio = _AudioState()
        ..shuffledTrackIds = List.generate(100, (i) => i)
        ..currentTrackIndex = 85
        ..isNavigating = true;

      // New list is smaller — would have caused out-of-bounds index without fix
      audio.setShuffledTracks(List.generate(50, (i) => i + 200));

      // List NOT updated — index still valid for original list
      expect(audio.currentTrackIndex, equals(85));
      expect(audio.shuffledTrackIds.length, equals(100));
    });

    test('OLD setShuffledTracks: list updated but index not synced during navigation', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3, 4, 5]
        ..currentTrackIndex = 3
        ..isNavigating = true;

      // Old behavior: list changes, index stays stale
      audio.setShuffledTracksOld([10, 20], 1 /* currently playing id=1 */);

      // List WAS updated despite navigation — this was the bug
      expect(audio.shuffledTrackIds, equals([10, 20]));
      // Index was NOT synced — still points to old position 3
      // But new list has only 2 elements → index 3 is OUT OF BOUNDS
      expect(audio.currentTrackIndex, equals(3));
      expect(audio.currentTrackIndex >= audio.shuffledTrackIds.length, isTrue);
    });

    test('after navigation ends: queued update is applied on next call', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3]
        ..currentTrackIndex = 1
        ..isNavigating = true;

      audio.setShuffledTracks([10, 20, 30]); // skipped

      // Navigation completes
      audio.isNavigating = false;

      // Next timer tick applies the update
      audio.setShuffledTracks([10, 20, 30]);

      expect(audio.shuffledTrackIds, equals([10, 20, 30]));
    });

    test('multiple skipped updates during long navigation — no accumulation', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3]
        ..isNavigating = true;

      for (int i = 0; i < 10; i++) {
        audio.setShuffledTracks([i * 10, i * 10 + 1]);
      }

      expect(audio.shuffledTrackIds, equals([1, 2, 3])); // original preserved
      expect(audio.skippedUpdates, equals(10));
    });

    test('empty new list: always applied even during navigation (stops player)', () {
      final audio = _AudioState()
        ..shuffledTrackIds = [1, 2, 3]
        ..isNavigating = true;

      audio.setShuffledTracks([]);

      expect(audio.shuffledTrackIds, isEmpty); // empty list always applied
    });
  });

  // -------------------------------------------------------------------------
  // Combined scenario: PC wake with navigation in progress
  // -------------------------------------------------------------------------
  group('Scenario — PC wakes during navigation', () {
    test(
      'recovery clears nav state, subsequent mega-playlist update uses correct list',
      () async {
        final nav = _NavigationState();
        final audio = _AudioState()
          ..shuffledTrackIds = [1, 2, 3, 4, 5]
          ..currentTrackIndex = 3;

        // Navigation was in progress when PC slept
        nav.isNavigating = true;
        audio.isNavigating = true;
        nav.startNavWatchdog(const Duration(milliseconds: 50));

        // PC wakes — recovery runs
        nav.recoverAfterSystemResume();
        audio.isNavigating = nav.isNavigating; // sync state

        // Mega-playlist update fires (connectivity event after wake)
        audio.setShuffledTracks([10, 20, 30]); // isNavigating=false → applied

        expect(audio.shuffledTrackIds, equals([10, 20, 30]));
        expect(nav.watchdogFiredCount, equals(0)); // watchdog didn't interfere

        // Wait — stale watchdog must not fire
        await Future.delayed(const Duration(milliseconds: 100));
        expect(nav.watchdogFiredCount, equals(0));
      },
    );

    test(
      'cache-first startup + recovery: app starts fast, playlist update non-blocking',
      () async {
        final api = _FakeApiService(playlistsResponseMs: 2000); // very slow server
        final sw = Stopwatch()..start();

        // With cache, init is immediate regardless of API speed
        final result = await cacheFirstInitialize(
          cachedPlaylists: ['p1', 'p2', 'p3'],
          api: api,
          settingsTimeout: const Duration(milliseconds: 50),
        );

        sw.stop();
        expect(result, isTrue);
        expect(sw.elapsedMilliseconds, lessThan(200)); // nearly instant
        expect(api.getPlaylistsCalls, equals(0));       // API not called during init
      },
    );
  });
}
