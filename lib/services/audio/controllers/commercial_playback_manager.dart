import 'dart:io';
import 'dart:math' as math;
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

  /// Целевая громкость рекламы = громкость музыки на момент начала блока ×
  /// коэффициент из НАСТОЯЩИХ dB (10^(dB/20)) из Настроек. Считается заново
  /// при каждом обращении (а не один раз в начале блока), чтобы
  /// live-изменение слота громкости в Настройках подхватывалось без ожидания
  /// следующего рекламного блока.
  ///
  /// ВАЖНО: буст — это множитель НАД громкостью музыки, а не абсолютный
  /// минимум. Если пользователь замьютил плеер (volume=0), результат всё
  /// равно 0 — реклама должна уважать mute так же, как обычные треки.
  double get _currentCommercialTargetVolume {
    final savedVolume = _state.savedMusicVolume ?? _state.normalVolume;
    if (savedVolume <= 0.0) return 0.0;
    final gain = math.pow(10, _state.commercialVolumeBoostDb / 20).toDouble();
    return (savedVolume * gain).clamp(0.0, 3.0);
  }

  /// Разрешает локальный путь к рекламному ролику. Никогда не возвращает
  /// commercial.url: SoLoud.loadUrl() стримит с HTTP и даёт гул/шум, когда
  /// буфер обрывается на слабой сети (~30-55с в реальных отчётах). Если
  /// ролик ещё не докачан — вызывающий код должен пропустить его, а не
  /// проигрывать. Static — не использует состояние экземпляра, что даёт
  /// протестировать саму логику без поднятия native-аудио движка.
  static Future<String?> resolveLocalCommercialSource(
    CommercialTrack track,
  ) async {
    if (track.localPath == null) return null;
    final file = File(track.localPath!);
    if (await file.exists() && await file.length() > 0) {
      return track.localPath!;
    }
    return null;
  }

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

    try {
      // ===== CROSSFADE: Музыка → Первый рекламный ролик (2 сек) =====
      final firstCommercial = commercialTracks[0];
      final firstCommercialSource =
          await resolveLocalCommercialSource(firstCommercial);

      bool crossfadeIntoCommercial = false;
      if (firstCommercialSource != null) {
        try {
          debugPrint(
              '[AudioService] ===== CROSSFADE: Music → Commercial =====');
          await _state.audioPlayer.prepareNextTrack(firstCommercialSource);
          await _state.audioPlayer.executeCrossfade(
            duration: const Duration(seconds: 2),
            normalVolume: _currentCommercialTargetVolume,
          );
          crossfadeIntoCommercial = true;
          debugPrint('[AudioService] Crossfade into commercial completed');

          _state.onTrackChanged?.call();
        } catch (e) {
          debugPrint(
              '[AudioService] Crossfade into commercial failed: $e, falling back');
          crossfadeIntoCommercial = false;
        }
      } else {
        debugPrint(
            '[AudioService] First commercial not cached locally — skipping crossfade-in, per-track loop below will skip it too');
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
            final audioSource = await resolveLocalCommercialSource(commercial);
            if (audioSource == null) {
              debugPrint(
                  '[AudioService] Commercial not cached locally, skipping (never streaming from URL)');
              continue;
            }

            await _state.audioPlayer.setSource(audioSource);
            // Считаем громкость заново на старте каждого ролика (а не
            // единожды до цикла) — если пользователь поменял слот громкости
            // рекламы во время многороликового блока, следующий ролик уже
            // подхватит новое значение.
            await _state.audioPlayer.setVolume(_currentCommercialTargetVolume);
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
      // ВАЖНО: сбрасываем БЕЗУСЛОВНО, до ветвления ниже. Раньше это стояло
      // только в ветке "есть куда возвращаться" (currentShuffledTracks
      // непустой и currentTrackIndex в диапазоне) — в ветке else (список
      // треков опустел или индекс уехал за границу, пока играла реклама,
      // например мега-плейлист успел пересобраться) флаг оставался true
      // НАВСЕГДА. Дальше это тихо ломает две независимые вещи: (1)
      // audio_service.dart — обработчик естественного завершения трека
      // игнорирует ProcessingState.completed, пока isPlayingCommercial;
      // (2) schedule_service.dart._updateMegaPlaylist() каждый раз
      // откладывает плановую смену плейлиста "до конца рекламы", которая
      // уже никогда не закончится — баг "реклама прозвучала, трек как будто
      // начался и завис, время работы плейлиста не обновилось".
      _state.isPlayingCommercial = false;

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
