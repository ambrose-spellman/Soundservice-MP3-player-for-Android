// Regression tests for /code-review findings on the mobile-redesign branch.
//
// 2. Banning every track of the active playlist showed "no internet": the
//    server keeps returning banned tracks in playlist.tracks, so a check of
//    tracks.isEmpty never saw the playlist as empty
//    (ScheduleService.hasNoPlayableTracks).
// 5. Banning a track while the player was not playing always started
//    playback — also when it had been stopped outside the schedule, and when
//    the ban came from the song list while the user had paused on purpose
//    (AudioPlayerService.shouldResumeAfterBan).
//
// Findings 1 and 4 (the auto-retry from the empty-playlist screen racing a
// login, and retryPlayerSetup not holding suppressAutoStartOnInit) live in
// AppProvider flows that need a live ScheduleService/network — verified by
// reading the flows; on a device the log must not show two "SETUP A:" runs
// overlapping after logout → login.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio_service.dart';
import 'package:sound_service/services/schedule_service.dart';

Playlist _playlist(int id, List<int> trackIds) => Playlist(
      id: id,
      name: 'p$id',
      startTime: '00:00',
      endTime: '23:59',
      days: const [1, 2, 3, 4, 5, 6, 7],
      startDate: '',
      endDate: '',
      tracks: [
        for (final t in trackIds)
          Track(id: t, title: 't$t', artist: 'a', url: 'u', duration: 100),
      ],
    );

void main() {
  group('ScheduleService.hasNoPlayableTracks', () {
    bool none(int _) => false;

    test('every track banned → nothing to play (not "offline")', () {
      final banned = {1, 2, 3};
      expect(
        ScheduleService.hasNoPlayableTracks(
          [_playlist(1, [1, 2, 3])],
          banned.contains,
        ),
        isTrue,
      );
    });

    test('empty playlist → nothing to play', () {
      expect(ScheduleService.hasNoPlayableTracks([_playlist(1, [])], none),
          isTrue);
    });

    test('one unbanned track left → playable', () {
      final banned = {1, 2};
      expect(
        ScheduleService.hasNoPlayableTracks(
          [_playlist(1, [1, 2, 3])],
          banned.contains,
        ),
        isFalse,
      );
    });

    test('no active playlists at all is a different state', () {
      expect(ScheduleService.hasNoPlayableTracks([], none), isFalse);
    });
  });

  group('AudioPlayerService.shouldResumeAfterBan', () {
    test('user paused + ban from "now playing" → keep playing', () {
      expect(
        AudioPlayerService.shouldResumeAfterBan(
          wasPlaying: false,
          isPausedByUser: true,
          fromNowPlaying: true,
        ),
        isTrue,
      );
    });

    test('stopped outside the schedule (not a user pause) → stay silent', () {
      expect(
        AudioPlayerService.shouldResumeAfterBan(
          wasPlaying: false,
          isPausedByUser: false,
          fromNowPlaying: true,
        ),
        isFalse,
      );
    });

    test('ban from the song list keeps a deliberate pause', () {
      expect(
        AudioPlayerService.shouldResumeAfterBan(
          wasPlaying: false,
          isPausedByUser: true,
          fromNowPlaying: false,
        ),
        isFalse,
      );
    });

    test('was playing → handled by the crossfade path, not here', () {
      expect(
        AudioPlayerService.shouldResumeAfterBan(
          wasPlaying: true,
          isPausedByUser: false,
          fromNowPlaying: true,
        ),
        isFalse,
      );
    });
  });
}
