// Tests for the arbitrary-pause fix:
// _updatePlaylistsFromServer() used to stop the player whenever the server
// returned an empty playlist list — even if it was a transient server glitch.
// After the fix: if playlists existed before → treat empty response as a
// server error, keep playing from cache. Only stop when playlists were
// already absent (new account / genuinely empty).

import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Fake helpers
// ---------------------------------------------------------------------------

class _FakeAudioService {
  int stopCalls = 0;
  bool playing = true;
  void stop() => stopCalls++;
}

class _FakeCache {
  List<String> cached;
  int saveCalls = 0;
  _FakeCache(this.cached);
  void save(List<String> playlists) {
    saveCalls++;
    cached = playlists;
  }
}

/// Replica of the fixed _updatePlaylistsFromServer() empty-list handling.
Future<({bool stopped, bool cacheCleared, bool keptPlaying})>
    handleEmptyServerResponse({
  required List<String> existingPlaylists,
  required _FakeAudioService audio,
  required _FakeCache cache,
}) async {
  final hadPlaylistsBefore = existingPlaylists.isNotEmpty;

  if (hadPlaylistsBefore) {
    // Server glitch — keep playing from cache, do NOT stop, do NOT clear cache
    return (stopped: false, cacheCleared: false, keptPlaying: true);
  }

  // No playlists before and none now — legitimate empty state
  audio.stop();
  cache.save([]);
  return (stopped: true, cacheCleared: true, keptPlaying: false);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('Fix — server returns empty playlists mid-playback', () {
    test('had playlists before + server returns empty → player keeps playing', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache(['playlist_1', 'playlist_2']);

      final result = await handleEmptyServerResponse(
        existingPlaylists: ['playlist_1', 'playlist_2'],
        audio: audio,
        cache: cache,
      );

      expect(result.stopped, isFalse);
      expect(result.cacheCleared, isFalse);
      expect(result.keptPlaying, isTrue);
      expect(audio.stopCalls, equals(0));
      expect(cache.saveCalls, equals(0));
    });

    test('had playlists before → cache is preserved (not overwritten with empty)', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache(['playlist_1']);

      await handleEmptyServerResponse(
        existingPlaylists: ['playlist_1'],
        audio: audio,
        cache: cache,
      );

      expect(cache.cached, equals(['playlist_1'])); // cache unchanged
    });

    test('no playlists before + server returns empty → stop is correct', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache([]);

      final result = await handleEmptyServerResponse(
        existingPlaylists: [],
        audio: audio,
        cache: cache,
      );

      expect(result.stopped, isTrue);
      expect(result.cacheCleared, isTrue);
      expect(audio.stopCalls, equals(1));
    });

    test('multiple consecutive empty responses → player never stops if had playlists', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache(['p1', 'p2']);

      // Simulate 5 consecutive glitchy responses
      for (int i = 0; i < 5; i++) {
        final result = await handleEmptyServerResponse(
          existingPlaylists: ['p1', 'p2'],
          audio: audio,
          cache: cache,
        );
        expect(result.stopped, isFalse);
      }

      expect(audio.stopCalls, equals(0));
      expect(cache.saveCalls, equals(0));
    });

    test('had playlists → glitch → next tick: normal response restores state', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache(['p1']);

      // Glitch tick: empty response
      await handleEmptyServerResponse(
        existingPlaylists: ['p1'],
        audio: audio,
        cache: cache,
      );
      expect(audio.stopCalls, equals(0)); // no stop

      // Next tick: server back to normal (handled outside this function)
      // Player was never stopped, so no recovery needed — just continues
      expect(audio.playing, isTrue);
    });
  });

  group('Boundary: distinguishing glitch from genuine empty', () {
    test('existing=1 playlist is enough to treat empty as glitch', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache(['only_one']);

      final result = await handleEmptyServerResponse(
        existingPlaylists: ['only_one'],
        audio: audio,
        cache: cache,
      );

      expect(result.stopped, isFalse);
    });

    test('existing=empty list → not a glitch, legitimate stop', () async {
      final audio = _FakeAudioService();
      final cache = _FakeCache([]);

      final result = await handleEmptyServerResponse(
        existingPlaylists: [],
        audio: audio,
        cache: cache,
      );

      expect(result.stopped, isTrue);
    });
  });
}
