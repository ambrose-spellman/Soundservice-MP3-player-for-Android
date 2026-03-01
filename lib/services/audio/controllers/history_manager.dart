import 'dart:io';
import 'package:flutter/foundation.dart';
import '../../../models/playlist.dart';
import '../audio_service_state.dart';
import 'track_source_resolver.dart';

/// Manages playback history — stores snapshots of played tracks,
/// resolves history entries, and handles navigation through history.
///
/// Extracted from AudioPlayerService to isolate history logic.
class PlaybackHistoryManager {
  final AudioServiceState _state;
  final TrackSourceResolver _trackResolver;

  PlaybackHistoryManager(this._state, this._trackResolver);

  /// Сохраняет снимок трека в историю
  void storeHistorySnapshot(Track track) {
    final resolvedLocalPath =
        _trackResolver.getLocalPathForTrack(track) ?? track.localPath;
    final snapshot = track.copyWith(
      localPath: resolvedLocalPath,
      localCoverPath: track.localCoverPath,
    );
    _state.historyTrackSnapshots[track.id] = snapshot;
    pruneHistorySnapshots();
  }

  /// Удаляет лишние снимки, оставляя не более historySnapshotLimit
  void pruneHistorySnapshots() {
    if (_state.historyTrackSnapshots.length <=
        AudioServiceState.historySnapshotLimit) {
      return;
    }

    final historySet = _state.playedTracksHistory.toSet();
    final removable = <int>[];

    for (final entryId in _state.historyTrackSnapshots.keys) {
      if (!historySet.contains(entryId)) {
        removable.add(entryId);
      }
    }

    for (final trackId in removable) {
      if (_state.historyTrackSnapshots.length <=
          AudioServiceState.historySnapshotLimit) {
        return;
      }
      _state.historyTrackSnapshots.remove(trackId);
    }

    if (_state.historyTrackSnapshots.length <=
        AudioServiceState.historySnapshotLimit) {
      return;
    }

    for (final trackId in _state.playedTracksHistory) {
      if (_state.historyTrackSnapshots.length <=
          AudioServiceState.historySnapshotLimit) {
        break;
      }
      _state.historyTrackSnapshots.remove(trackId);
    }
  }

  /// Разрешает трек из истории по ID — возвращает Track с актуальным localPath
  Future<Track?> resolveHistoryTrack(int trackId) async {
    Track? snapshot = _state.historyTrackSnapshots[trackId];
    String? localPath =
        snapshot?.localPath ?? _state.localPathsCache[trackId];

    if (localPath == null && _state.cacheService != null) {
      try {
        localPath =
            await _state.cacheService!.getTrackLocalPath(trackId);
        if (localPath != null) {
          _state.localPathsCache[trackId] = localPath;
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error resolving local path for history track $trackId: $e',
        );
      }
    }

    if (localPath != null) {
      final file = File(localPath);
      if (!await file.exists() || await file.length() == 0) {
        debugPrint(
          '[AudioService] Local file for history track $trackId is missing or empty: $localPath',
        );
        localPath = null;
      }
    }

    if (snapshot != null) {
      return snapshot.copyWith(localPath: localPath ?? snapshot.localPath);
    }

    if (localPath != null && _state.cacheService != null) {
      try {
        final cachedTrack =
            await _state.cacheService!.loadCachedTrack(trackId);
        if (cachedTrack != null) {
          return Track(
            id: cachedTrack.id,
            title: cachedTrack.title,
            artist: cachedTrack.artist,
            url: cachedTrack.url,
            coverUrl: cachedTrack.coverUrl,
            duration: cachedTrack.duration,
            localPath: localPath,
            localCoverPath: cachedTrack.coverPath,
          );
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error loading cached track for history $trackId: $e',
        );
      }
    }

    return null;
  }

  /// Устанавливает трек из истории как текущий
  Future<void> setHistoryTrack(int index, Track track) async {
    final trackPath = _trackResolver.getLocalPathForTrack(track);
    if (trackPath == null) {
      throw Exception('History track ${track.id} has no local path');
    }

    await _state.audioPlayer.stop();
    await _state.audioPlayer.setSource(trackPath);
    await _state.audioPlayer.setVolume(_state.normalVolume);
    _state.currentTrackIndex = index;

    if (index < _state.currentShuffledTracks.length) {
      _state.currentShuffledTracks[index] = track;
    }

    _state.shouldNotifyTrackStarted = true;
    _state.pendingTrackId = track.id;
    _state.isHistoryNavigation = true;
    debugPrint(
      '[AudioService] History track set, will notify when ready: ${track.id}',
    );
  }
}
