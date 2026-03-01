import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../models/loading_stage.dart';
import '../../services/schedule_service.dart' hide debugPrint;

/// Manages all loading/onboarding state for the app.
///
/// Extracted from AppProvider to isolate loading stage logic.
class LoadingStateManager {
  final ScheduleService _scheduleService;
  final VoidCallback _notifyListeners;

  // ── Loading state fields ──
  bool isLoading = false;
  bool isInitialLoading = true;
  bool isApiLoading = false;
  bool isSkeletonLoading = false;
  bool isPlaylistSwitching = false;
  bool isLoadingFirstTracks = false;
  int firstTracksDownloaded = 0;
  int firstTracksTotal = 2;
  bool isWaitingForServerResponse = false;
  bool hasEmptyPlaylists = false;
  bool hasNoActivePlaylists = false;
  LoadingStage currentLoadingStage = LoadingStage.none;

  // ── Timing ──
  DateTime? splashStartTime;
  DateTime? skeletonStartTime;

  // ── Timers ──
  Timer? skeletonTimer;
  Timer? switchingTimer;
  Timer? trackLoadingTimer;

  // ── Error state ──
  String? errorMessage;

  LoadingStateManager(this._scheduleService, this._notifyListeners);

  /// Sets loading state and notifies listeners
  void setLoading(bool loading) {
    isLoading = loading;
    try {
      _notifyListeners();
    } catch (e) {
      debugPrint('[AppProvider] Error calling notifyListeners in setLoading: $e');
    }
  }

  /// Sets error message and notifies listeners
  void setError(String error) {
    errorMessage = error;
    try {
      _notifyListeners();
    } catch (e) {
      debugPrint('[AppProvider] Error calling notifyListeners in setError: $e');
    }
  }

  /// Clears error message and notifies listeners
  void clearError() {
    errorMessage = null;
    try {
      _notifyListeners();
    } catch (e) {
      debugPrint(
          '[AppProvider] Error calling notifyListeners in clearError: $e');
    }
  }

  /// Hides downloading tracks stage if player is ready
  bool hideDownloadingTracksStageIfReady(String reason) {
    final bool stageActive =
        currentLoadingStage == LoadingStage.downloadingTracks ||
            isLoadingFirstTracks;

    if (!stageActive) {
      return false;
    }

    final bool playerReady = _scheduleService.audioService.playing;
    final bool tracksReady =
        firstTracksDownloaded >= firstTracksTotal && firstTracksTotal > 0;
    final bool megaPlaylistReady =
        _scheduleService.megaPlaylistTracks.length >= 2;

    if (playerReady || tracksReady || megaPlaylistReady) {
      debugPrint(
        '[AppProvider] Hiding "Downloading first tracks" stage ($reason). playerReady=$playerReady, tracksReady=$tracksReady, megaPlaylistReady=$megaPlaylistReady',
      );
      currentLoadingStage = LoadingStage.none;
      isLoadingFirstTracks = false;
      if (firstTracksDownloaded < firstTracksTotal && firstTracksTotal > 0) {
        firstTracksDownloaded = firstTracksTotal;
      }
      _notifyListeners();
      return true;
    }

    return false;
  }

  /// Cancels all timers
  void cancelTimers() {
    skeletonTimer?.cancel();
    switchingTimer?.cancel();
    trackLoadingTimer?.cancel();
  }

  void dispose() {
    cancelTimers();
  }
}
