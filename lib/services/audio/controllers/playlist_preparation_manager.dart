import 'package:flutter/foundation.dart';
import '../../../models/playlist.dart';
import '../audio_service_state.dart';

/// Manages smooth playlist switching — prepares the next playlist in advance,
/// checks timing for preparation, and executes smooth transitions.
///
/// Extracted from AudioPlayerService to isolate playlist preparation logic.
class PlaylistPreparationManager {
  final AudioServiceState _state;

  // Callbacks to facade methods (avoid circular dependency)
  final Future<void> Function(int index, int skipAttempts, bool isInit,
      bool allowDownload, bool isQuickMode) setCurrentTrack;
  final Future<void> Function(bool quickMode) play;
  final void Function() generateRandomTrackCount;
  final void Function() finishPreviousNavigation;

  PlaylistPreparationManager(
    this._state, {
    required this.setCurrentTrack,
    required this.play,
    required this.generateRandomTrackCount,
    required this.finishPreviousNavigation,
  });

  /// Начало предварительной подготовки к переключению плейлиста
  void startPlaylistPreparation() {
    if (_state.isPreparingNextPlaylist) {
      debugPrint('[AudioService] Playlist preparation already in progress');
      finishPreviousNavigation();
      return;
    }

    _state.isPreparingNextPlaylist = true;
    debugPrint('[AudioService] Starting smooth playlist preparation...');

    _state.onSwitchToNextPlaylist?.call();
  }

  /// Установка подготовленного плейлиста для плавного переключения
  void setPreparedPlaylist(Playlist playlist, List<Track> shuffledTracks) {
    _state.preparedNextPlaylist = playlist;
    _state.preparedShuffledTracks = shuffledTracks;
    debugPrint(
      '[AudioService] Prepared playlist: ${playlist.name} with ${shuffledTracks.length} tracks',
    );
  }

  /// Плавное переключение на подготовленный плейлист
  Future<void> switchToPreparedPlaylist([bool wasPlaying = true]) async {
    if (_state.preparedNextPlaylist == null ||
        _state.preparedShuffledTracks == null) {
      debugPrint(
        '[AudioService] No prepared playlist available for smooth switch',
      );
      return;
    }

    debugPrint(
      '[AudioService] SMOOTH SWITCHING to prepared playlist: ${_state.preparedNextPlaylist!.name}',
    );

    try {
      await _state.audioPlayer.stop();
      _state.wasPlaying = false;
      debugPrint('[AudioService] Stopped current track for smooth switch');
    } catch (e) {
      debugPrint('[AudioService] Error stopping track for smooth switch: $e');
    }

    _state.currentPlaylist = _state.preparedNextPlaylist!;
    _state.currentShuffledTracks = _state.preparedShuffledTracks!;
    _state.currentTrackIndex = 0;
    _state.tracksPlayedFromCurrentPlaylist = 0;

    debugPrint(
      '[AudioService] Notifying ScheduleService about playlist change to: ${_state.currentPlaylist!.name}',
    );
    _state.onPlaylistChanged?.call();

    debugPrint(
      '[AudioService] Notifying ScheduleService about playlist readiness',
    );
    _state.onPlaylistReady?.call();

    generateRandomTrackCount();

    if (_state.currentShuffledTracks.isNotEmpty) {
      await setCurrentTrack(0, 0, false, true, false);
      debugPrint(
        '[AudioService] Smooth switch completed to: ${_state.currentPlaylist!.name}',
      );
      debugPrint(
        '[AudioService] Current track index: ${_state.currentTrackIndex}, total tracks: ${_state.currentShuffledTracks.length}',
      );

      _state.onTrackSwitched?.call();
      debugPrint(
        '[AudioService] Notified UI about playlist switch to: ${_state.currentPlaylist!.name}',
      );

      if (wasPlaying) {
        debugPrint(
          '[AudioService] Was playing before switch, starting playback...',
        );
        await play(true);
        debugPrint('[AudioService] Auto-started playing after smooth switch');
      } else {
        debugPrint(
          '[AudioService] Was not playing before switch, skipping auto-play',
        );
      }
    } else {
      debugPrint('[AudioService] No tracks available in prepared playlist');
    }

    _state.preparedNextPlaylist = null;
    _state.preparedShuffledTracks = null;
    _state.isPreparingNextPlaylist = false;
  }

  /// Проверка необходимости предварительной подготовки плейлиста
  void checkForPlaylistPreparation(Duration position) {
    if (_state.isPlayingCommercial || _state.currentShuffledTracks.isEmpty) {
      return;
    }

    if (_state.tracksPlayedFromCurrentPlaylist >=
        _state.maxTracksPerPlaylist - 1) {
      final currentTrack =
          _state.currentShuffledTracks[_state.currentTrackIndex];
      final playerDuration = _state.audioPlayer.duration;
      final trackDuration =
          playerDuration != null && playerDuration > Duration.zero
              ? playerDuration
              : Duration(seconds: currentTrack.duration);
      final remainingTime = trackDuration - position;

      if (remainingTime.inSeconds <= 15 && !_state.isPreparingNextPlaylist) {
        debugPrint(
          '[AudioService] Starting playlist preparation: ${remainingTime.inSeconds}s remaining',
        );
        startPlaylistPreparation();
      }
    }
  }
}
