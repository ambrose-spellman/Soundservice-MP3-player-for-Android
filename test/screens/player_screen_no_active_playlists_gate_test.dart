// Tests for PlayerScreen.shouldShowNoActivePlaylistsWidget().
//
// Bug: PlayerScreen used to show a full-screen "Нет активных плейлистов"
// (NoActivePlaylistsWidget) overlay any time AppProvider.hasNoActivePlaylists
// was true — but that flag flickers true on every background schedule
// refresh (observed several times per second in the client's logs), even
// while a track is already playing fine from the mega playlist. The
// full-screen overlay replaced the entire player body, so during those
// flickers the pause button became briefly unreachable — the same class of
// bug as the "Подготовка плейлиста" screen blocking playback.
//
// The fix: only show the fallback when there is genuinely no current track
// to control. If audio is already playing, a stale/flickering
// hasNoActivePlaylists flag must not hide the working player.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/screens/player_screen.dart';

void main() {
  group('shouldShowNoActivePlaylistsWidget', () {
    test('no active playlists and nothing playing → show fallback', () {
      expect(
        PlayerScreen.shouldShowNoActivePlaylistsWidget(
          hasNoActivePlaylists: true,
          hasCurrentTrack: false,
        ),
        isTrue,
      );
    });

    test(
        'flag flickers true while a track is already playing → do NOT show (bug fix)',
        () {
      expect(
        PlayerScreen.shouldShowNoActivePlaylistsWidget(
          hasNoActivePlaylists: true,
          hasCurrentTrack: true,
        ),
        isFalse,
      );
    });

    test('flag false, track playing → do not show', () {
      expect(
        PlayerScreen.shouldShowNoActivePlaylistsWidget(
          hasNoActivePlaylists: false,
          hasCurrentTrack: true,
        ),
        isFalse,
      );
    });

    test('flag false, nothing playing → do not show either', () {
      expect(
        PlayerScreen.shouldShowNoActivePlaylistsWidget(
          hasNoActivePlaylists: false,
          hasCurrentTrack: false,
        ),
        isFalse,
      );
    });
  });
}
