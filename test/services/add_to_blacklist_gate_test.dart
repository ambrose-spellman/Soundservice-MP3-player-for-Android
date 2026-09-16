// Regression tests for the addCurrentTrackToBlacklist() eligibility gates.
//
// History: this used to require >15 tracks downloaded in the mega-playlist
// (so that after removal at least 15 remained). That threshold blocked
// legitimate single-track bans in smaller libraries and, separately, had a
// bug where it silently fell back to the 1-2 element queue-driven mirror
// instead of the real pool count whenever currentPlaylist.id != -1 (i.e.
// almost always, once exactly one playlist was active).
//
// Replaced with an anti-abuse rate limit instead: no more than
// _blacklistMaxPerHour (10) bans per rolling hour, tracked via
// AudioServiceState.recentBlacklistTimestamps. This lets a user always
// remove a track they dislike, while still preventing a playlist from being
// wiped out by a burst of repeated taps.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/blacklist_service.dart';

Track _track(int id) =>
    Track(id: id, title: 't$id', artist: 'a', url: 'u$id', duration: 100);

Playlist _playlist(int id, List<Track> tracks) => Playlist(
      id: id,
      name: 'p$id',
      startTime: '00:00',
      endTime: '23:59',
      days: const [1, 2, 3, 4, 5, 6, 7],
      startDate: '',
      endDate: '',
      tracks: tracks,
    );

void main() {
  late AudioPlayerService service;

  setUp(() {
    service = AudioPlayerService();
  });

  group('addCurrentTrackToBlacklist — early guards', () {
    test('no-ops (no throw) when already adding to blacklist', () async {
      service.state.isAddingToBlacklist = true;
      service.state.currentShuffledTracks = List.generate(20, (i) => _track(i));

      await service.addCurrentTrackToBlacklist();
      // Guard returns before touching anything else — flag stays as caller left it.
      expect(service.state.isAddingToBlacklist, isTrue);
    });

    test('no-ops (no throw) when there are no tracks at all', () async {
      service.state.currentShuffledTracks = [];

      await service.addCurrentTrackToBlacklist();
    });
  });

  group('AudioPlayerService — blacklist rate limit', () {
    test('isBlacklistRateLimited is false with no recent bans', () {
      expect(service.isBlacklistRateLimited, isFalse);
      expect(service.blacklistRateLimitResetAt, isNull);
    });

    test('isBlacklistRateLimited is true once 10 bans happened in the last hour', () {
      service.state.recentBlacklistTimestamps.addAll(
        List.generate(10, (_) => DateTime.now().subtract(const Duration(minutes: 5))),
      );

      expect(service.isBlacklistRateLimited, isTrue);
      expect(service.blacklistRateLimitResetAt, isNotNull);
    });

    test('timestamps older than an hour are purged and do not count', () {
      service.state.recentBlacklistTimestamps.addAll(
        List.generate(10, (_) => DateTime.now().subtract(const Duration(hours: 2))),
      );

      expect(service.isBlacklistRateLimited, isFalse);
      expect(service.state.recentBlacklistTimestamps, isEmpty);
    });

    test(
      'addCurrentTrackToBlacklist throws BlacklistLimitExceededException '
      'when the rate limit is already hit',
      () async {
        service.state.currentPlaylist = _playlist(5, []);
        service.state.currentShuffledTracks = List.generate(20, (i) => _track(i));
        service.state.recentBlacklistTimestamps.addAll(
          List.generate(10, (_) => DateTime.now().subtract(const Duration(minutes: 5))),
        );

        expect(
          () => service.addCurrentTrackToBlacklist(),
          throwsA(isA<BlacklistLimitExceededException>()),
        );
      },
    );

    test(
      'addCurrentTrackToBlacklist proceeds past the rate-limit check when '
      'under the limit (fails later on the unconfigured ApiService instead)',
      () async {
        service.state.currentPlaylist = _playlist(5, []);
        service.state.currentShuffledTracks = List.generate(20, (i) => _track(i));
        service.state.recentBlacklistTimestamps.addAll(
          List.generate(9, (_) => DateTime.now().subtract(const Duration(minutes: 5))),
        );

        await expectLater(
          service.addCurrentTrackToBlacklist(),
          throwsA(isNot(isA<BlacklistLimitExceededException>())),
        );
      },
    );
  });
}
