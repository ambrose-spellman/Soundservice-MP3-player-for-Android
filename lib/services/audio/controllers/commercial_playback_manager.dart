import 'dart:io';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:flutter/foundation.dart';
import '../../../models/commercial.dart';
import '../audio_service_state.dart';
import 'track_source_resolver.dart';
import 'volume_fade_controller.dart';

/// Manages commercial (ad) playback — crossfades into/out of commercials,
/// plays a sequence of ad tracks, and resumes music afterward.
///
/// Extracted from AudioPlayerService to isolate commercial logic.
class CommercialPlaybackManager {
  final AudioServiceState _state;
  final TrackSourceResolver _trackResolver;
  final VolumeFadeController _volumeFade;

  CommercialPlaybackManager(this._state, this._trackResolver, this._volumeFade);

  /// Проигрывает блок рекламных роликов с crossfade переходами.
  /// Возвращает true если реклама реально проигралась (или начала проигрываться
  /// до точки невозврата — resume-after-commercial). false если skipped по
  /// гарду (паузе, navigation, пустой список, уже играет другая реклама).
  /// Caller должен сохранять lastPlayTime только при true.
  Future<bool> playCommercials(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) async {
    if (_state.isPlayingCommercial) {
      debugPrint('[AudioService] Already playing commercial, skipping');
      return false;
    }

    if (commercialTracks.isEmpty) {
      debugPrint('[AudioService] No commercial tracks to play');
      return false;
    }

    if (_state.isNavigating) {
      debugPrint('[AudioService] Player is navigating, skipping commercial');
      return false;
    }

    if (!_state.audioPlayer.playing) {
      debugPrint('[AudioService] Player is not playing, skipping commercial');
      return false;
    }

    _state.isPlayingCommercial = true;
    debugPrint('[AudioService] Starting commercial block: $commercialName');

    final currentPosition = _state.audioPlayer.position;
    final currentTrackSaved =
        _state.currentShuffledTracks[_state.currentTrackIndex];
    debugPrint(
      '[AudioService] Saved current position: $currentPosition for track: ${currentTrackSaved.title}',
    );

    _state.savedMusicVolume = _state.audioPlayer.volume;
    debugPrint('[AudioService] Saved music volume: ${_state.savedMusicVolume}');

    // ВАЖНО: +0.2 — это буст громкости рекламы НАД текущей громкостью музыки,
    // а не абсолютный минимум. Если пользователь замьютил плеер (volume=0),
    // буст всё равно даёт 0.2 — слышимый звук на замьюченном плеере. Реклама
    // должна уважать mute так же, как обычные треки.
    final savedVolume = _state.savedMusicVolume ?? _state.normalVolume;
    final targetCommercialVolume =
        savedVolume <= 0.0 ? 0.0 : (savedVolume + 0.2).clamp(0.0, 2.0);

    try {
      // ===== CROSSFADE: Музыка → Первый рекламный ролик (2 сек) =====
      final firstCommercial = commercialTracks[0];
      String? firstCommercialSource;
      if (firstCommercial.localPath != null) {
        final file = File(firstCommercial.localPath!);
        if (await file.exists() && await file.length() > 0) {
          firstCommercialSource = firstCommercial.localPath!;
        }
      }
      firstCommercialSource ??= firstCommercial.url;

      bool crossfadeIntoCommercial = false;
      try {
        debugPrint(
            '[AudioService] ===== CROSSFADE: Music → Commercial =====');
        await _state.audioPlayer.prepareNextTrack(firstCommercialSource);
        await _state.audioPlayer.executeCrossfade(
          duration: const Duration(seconds: 2),
          normalVolume: targetCommercialVolume,
        );
        crossfadeIntoCommercial = true;
        debugPrint('[AudioService] Crossfade into commercial completed');

        _state.onTrackChanged?.call();
      } catch (e) {
        debugPrint(
            '[AudioService] Crossfade into commercial failed: $e, falling back');
        crossfadeIntoCommercial = false;
      }

      // Проигрываем рекламные ролики
      for (int i = 0; i < commercialTracks.length; i++) {
        final commercial = commercialTracks[i];
        debugPrint(
          '[AudioService] Playing commercial ${i + 1}/${commercialTracks.length}: ${commercial.url}',
        );

        try {
          if (i == 0 && crossfadeIntoCommercial) {
            debugPrint(
                '[AudioService] First commercial already playing via crossfade');
          } else {
            String audioSource;
            if (commercial.localPath != null) {
              audioSource = commercial.localPath!;
              final file = File(audioSource);
              if (!await file.exists() || await file.length() == 0) {
                debugPrint(
                    '[AudioService] Commercial file not found/empty, skipping');
                continue;
              }
            } else {
              audioSource = commercial.url;
            }

            await _state.audioPlayer.setSource(audioSource);
            await _state.audioPlayer.setVolume(targetCommercialVolume);
            await _state.audioPlayer.play();
            debugPrint(
                '[AudioService] Commercial ${i + 1} playback started');
          }

          _state.onTrackChanged?.call();

          // POST /schedule/current_commercial — для сервера это impression
          // конкретного ролика. Fire-and-forget; сетевой сбой не должен
          // прерывать рекламный блок.
          final apiService = _state.apiService;
          final authCode = _state.authCode;
          if (apiService != null && authCode != null && authCode.isNotEmpty) {
            apiService
                .sendCurrentCommercial(commercial.id, authCode)
                .catchError((e) {
              debugPrint('[AudioService] sendCurrentCommercial error: $e');
            });
          }

          int attempts = 0;
          while (_state.audioPlayer.duration == null && attempts < 50) {
            await Future.delayed(const Duration(milliseconds: 100));
            attempts++;
          }

          final duration = _state.audioPlayer.duration;
          debugPrint('[AudioService] Commercial ${i + 1} duration: $duration');

          final timeoutDuration = duration != null
              ? duration + const Duration(seconds: 10)
              : const Duration(minutes: 5);

          try {
            await _state.audioPlayer.playerStateStream
                .firstWhere(
                  (state) =>
                      state.processingState == ProcessingState.completed,
                )
                .timeout(timeoutDuration);
            debugPrint(
                '[AudioService] Commercial ${i + 1} completed naturally');
          } catch (e) {
            debugPrint(
                '[AudioService] Commercial ${i + 1} timeout or error: $e');
            try {
              await _state.audioPlayer.stop();
            } catch (_) {}
          }

          debugPrint('[AudioService] Commercial ${i + 1} completed');
        } catch (e) {
          debugPrint('[AudioService] Error playing commercial ${i + 1}: $e');
        }
      }

      debugPrint(
          '[AudioService] All commercials completed, returning to music');
    } catch (e) {
      debugPrint('[AudioService] Error playing commercials: $e');
    } finally {
      // ===== CROSSFADE: Последний ролик → Музыка (2 сек) =====
      if (_state.currentShuffledTracks.isNotEmpty &&
          _state.currentTrackIndex < _state.currentShuffledTracks.length) {
        final trackToResume =
            _state.currentShuffledTracks[_state.currentTrackIndex];
        debugPrint(
          '[AudioService] Resuming track: ${trackToResume.title} from position: $currentPosition',
        );

        _state.isResumingAfterCommercial = true;
        _state.resumeStartTime = DateTime.now();
        _state.isPlayingCommercial = false;

        _state.shouldNotifyTrackStarted = false;
        _state.pendingTrackId = null;

        try {
          String? audioSource;
          final localPath = _trackResolver.getLocalPathForTrack(trackToResume);
          if (localPath != null) {
            audioSource = localPath;
          } else if (trackToResume.localPath != null) {
            audioSource = trackToResume.localPath!;
          } else {
            // In-memory cache miss — check disk cache before falling back.
            // Never stream from track.url: SoLoud loadUrl causes hum when the
            // HTTP buffer underruns (dropped connection, slow network).
            final cachedPath = await _state.cacheService
                ?.getTrackLocalPath(trackToResume.id);
            if (cachedPath != null) {
              audioSource = cachedPath;
              _state.localPathsCache[trackToResume.id] = cachedPath;
            }
          }
          if (audioSource == null) {
            debugPrint('[AudioService] Cannot resume after commercial — track not cached, skipping URL fallback');
            _state.isResumingAfterCommercial = false;
            _state.resumeStartTime = null;
            _state.savedMusicVolume = null;
            return true; // реклама уже проиграла, не смогли только вернуться к музыке
          }
          debugPrint('[AudioService] Resuming with: $audioSource');

          if (_state.isPausedByUser) {
            debugPrint(
                '[AudioService] User paused during commercial - NOT resuming');
            await _state.audioPlayer.setSource(audioSource);
            await _state.audioPlayer
                .seek(currentPosition ?? Duration.zero);
            if (_state.savedMusicVolume != null) {
              await _state.audioPlayer
                  .setVolume(_state.savedMusicVolume!);
            }
          } else {
            try {
              debugPrint(
                  '[AudioService] ===== CROSSFADE: Commercial → Music =====');
              await _state.audioPlayer.prepareNextTrack(audioSource);
              await _state.audioPlayer.executeCrossfade(
                duration: const Duration(seconds: 2),
                normalVolume:
                    _state.savedMusicVolume ?? _state.normalVolume,
                startPosition: currentPosition ?? Duration.zero,
              );
              debugPrint(
                  '[AudioService] Crossfade back to music completed');
            } catch (e) {
              debugPrint(
                  '[AudioService] Crossfade back to music failed: $e, falling back');
              await _state.audioPlayer.setSource(audioSource);
              await _state.audioPlayer
                  .seek(currentPosition ?? Duration.zero);
              await _state.audioPlayer.play();
              if (_state.savedMusicVolume != null) {
                await _volumeFade.fadeToVolume(
                    _state.savedMusicVolume!,
                    const Duration(milliseconds: 3000));
              } else {
                await _volumeFade
                    .fadeIn(const Duration(milliseconds: 3000));
              }
            }
          }

          debugPrint(
              '[AudioService] Successfully resumed track after commercial');

          await Future.delayed(const Duration(milliseconds: 500));
          _state.isResumingAfterCommercial = false;
          _state.resumeStartTime = null;
          _state.savedMusicVolume = null;

          _state.onMusicResumedAfterCommercial?.call();
          _state.onTrackChanged?.call();
        } catch (e) {
          debugPrint('[AudioService] Error resuming track: $e');
          try {
            await _state.audioPlayer.play();
            if (_state.savedMusicVolume != null) {
              await _volumeFade.fadeToVolume(
                  _state.savedMusicVolume!,
                  const Duration(milliseconds: 3000));
            } else {
              await _volumeFade
                  .fadeIn(const Duration(milliseconds: 3000));
            }
            debugPrint(
              '[AudioService] Resumed track from beginning due to error with volume fade',
            );

            await Future.delayed(const Duration(milliseconds: 500));
            _state.isResumingAfterCommercial = false;
            _state.resumeStartTime = null;
            _state.savedMusicVolume = null;
            debugPrint(
              '[AudioService] Resuming flag cleared after error restoration',
            );

            _state.onMusicResumedAfterCommercial?.call();
            _state.onTrackChanged?.call();
          } catch (e2) {
            debugPrint(
                '[AudioService] Failed to resume track completely: $e2');
            _state.isResumingAfterCommercial = false;
            _state.resumeStartTime = null;
          }
        }
      } else {
        _state.isResumingAfterCommercial = false;
        _state.resumeStartTime = null;
      }
    }
    return true;
  }
}
