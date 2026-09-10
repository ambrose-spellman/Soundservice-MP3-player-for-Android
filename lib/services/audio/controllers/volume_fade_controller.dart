import 'dart:async';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:flutter/foundation.dart';
import '../audio_service_state.dart';

/// Controls volume fade-in/fade-out effects for audio playback.
///
/// Extracted from AudioPlayerService to isolate volume transition logic.
class VolumeFadeController {
  final AudioServiceState _state;

  Timer? _fadeOutTimer;
  Timer? _fadeInTimer;

  VolumeFadeController(this._state);

  /// Плавное уменьшение громкости (fade out)
  Future<void> fadeOut(Duration duration) async {
    // Отменяем предыдущий fade-out, если он еще идет
    _fadeOutTimer?.cancel();
    _state.isFadingOut = true;

    debugPrint('[AudioService] Fading out over ${duration.inSeconds} seconds');

    final steps = 60;
    final stepDuration = duration.inMilliseconds ~/ steps;

    try {
      for (int i = steps; i >= 0; i--) {
        if (!_state.isFadingOut) {
          debugPrint('[AudioService] Fade-out cancelled');
          return;
        }

        final volume = _state.normalVolume * (i / steps);

        _state.audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade-out: $e');
        });

        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        _fadeOutTimer = timer;
        await completer.future;
      }

      debugPrint(
        '[AudioService] Fade out complete, final volume: ${_state.audioPlayer.volume}',
      );
    } finally {
      _state.isFadingOut = false;
      _fadeOutTimer = null;
    }
  }

  /// Отмена fade-out (если он активен)
  void cancelFadeOut() {
    if (_state.isFadingOut) {
      debugPrint('[AudioService] Cancelling fade-out');
      _state.isFadingOut = false;
      _fadeOutTimer?.cancel();
      _fadeOutTimer = null;
      _restoreNormalVolume();
    }
  }

  /// Плавное увеличение громкости (fade in)
  Future<void> fadeIn(Duration duration) async {
    _fadeInTimer?.cancel();
    _state.isFadingIn = true;

    debugPrint('[AudioService] Fading in over ${duration.inSeconds} seconds');

    final steps = 60;
    final stepDuration = duration.inMilliseconds ~/ steps;

    try {
      for (int i = 0; i <= steps; i++) {
        if (!_state.isFadingIn) {
          debugPrint('[AudioService] Fade-in cancelled');
          return;
        }

        final volume = _state.normalVolume * (i / steps);

        if (_state.audioPlayer.playerState.processingState ==
                ProcessingState.loading ||
            _state.audioPlayer.playerState.processingState ==
                ProcessingState.buffering) {
          debugPrint(
            '[AudioService] Skipping fade-in volume change: player is loading/buffering',
          );
          await Future.delayed(Duration(milliseconds: stepDuration));
          continue;
        }

        _state.audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade-in: $e');
        });

        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        _fadeInTimer = timer;
        await completer.future;
      }

      await _state.audioPlayer.setVolume(_state.normalVolume);
      debugPrint(
        '[AudioService] Fade in complete, final volume: ${_state.audioPlayer.volume}',
      );
    } finally {
      _state.isFadingIn = false;
      _fadeInTimer = null;
    }
  }

  /// Отмена fade-in (если он активен)
  void cancelFadeIn() {
    if (_state.isFadingIn) {
      debugPrint('[AudioService] Cancelling fade-in');
      _state.isFadingIn = false;
      _fadeInTimer?.cancel();
      _fadeInTimer = null;
      _restoreNormalVolume();
    }
  }

  /// Возвращает громкость к нормальному уровню при отмене fade на середине.
  /// Без этого трек мог навсегда остаться на промежуточной громкости
  /// fade-а (например тихим/беззвучным) до тех пор, пока пользователь
  /// вручную не тронет ползунок громкости (баг 64 — трек без звука после
  /// возврата из рекламы во время восстановления сети).
  void _restoreNormalVolume() {
    _state.audioPlayer.setVolume(_state.normalVolume).catchError((e) {
      debugPrint('[AudioService] Error restoring volume after fade cancel: $e');
    });
  }

  /// Плавный переход к определенной громкости
  Future<void> fadeToVolume(double targetVolume, Duration duration) async {
    _fadeOutTimer?.cancel();
    _fadeInTimer?.cancel();

    final currentVolume = _state.audioPlayer.volume;
    final isIncreasing = targetVolume > currentVolume;

    _state.isFadingOut = !isIncreasing;
    _state.isFadingIn = isIncreasing;

    debugPrint(
      '[AudioService] Fading from $currentVolume to $targetVolume over ${duration.inSeconds} seconds',
    );

    final steps = 60;
    final stepDuration = duration.inMilliseconds ~/ steps;
    final volumeDifference = targetVolume - currentVolume;

    try {
      for (int i = 0; i <= steps; i++) {
        if ((isIncreasing && !_state.isFadingIn) ||
            (!isIncreasing && !_state.isFadingOut)) {
          debugPrint('[AudioService] Fade cancelled');
          return;
        }

        final volume = currentVolume + (volumeDifference * (i / steps));

        if (_state.audioPlayer.playerState.processingState ==
                ProcessingState.loading ||
            _state.audioPlayer.playerState.processingState ==
                ProcessingState.buffering) {
          debugPrint(
            '[AudioService] Skipping volume change: player is loading/buffering',
          );
          await Future.delayed(Duration(milliseconds: stepDuration));
          continue;
        }

        _state.audioPlayer.setVolume(volume).catchError((e) {
          debugPrint('[AudioService] Error setting volume during fade: $e');
        });

        final completer = Completer<void>();
        final timer = Timer(Duration(milliseconds: stepDuration), () {
          completer.complete();
        });
        if (isIncreasing) {
          _fadeInTimer = timer;
        } else {
          _fadeOutTimer = timer;
        }
        await completer.future;
      }

      await _state.audioPlayer.setVolume(targetVolume);
      debugPrint(
        '[AudioService] Fade complete, final volume: ${_state.audioPlayer.volume}',
      );
    } finally {
      _state.isFadingOut = false;
      _state.isFadingIn = false;
      _fadeOutTimer = null;
      _fadeInTimer = null;
    }
  }

  void dispose() {
    _fadeOutTimer?.cancel();
    _fadeInTimer?.cancel();
  }
}
