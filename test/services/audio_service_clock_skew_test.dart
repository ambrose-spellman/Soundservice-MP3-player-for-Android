// Regression test for AudioPlayerService.isWithinRecentWindow() — the
// shared guard behind isRecentlySeeking, isResumingRecently, and the
// silent-freeze recovery timer in the position-update loop.
//
// Same bug class as ScheduleService.shouldSkipPlaylistRefresh() /
// isSongRandomStale() and CommercialService.shouldFetchCommercials() (see
// schedule_service_clock_skew_test.dart / commercial_service_clock_skew_test.dart):
// DateTime.now().difference(eventTime) goes NEGATIVE when the system clock
// jumps backward after eventTime was recorded. The old inline checks
// (`elapsed.inMilliseconds < 1000`, `elapsed.inSeconds < 2`) treated any
// negative value as "still within the window" — so isRecentlySeeking /
// isResumingRecently would get stuck `true` indefinitely after a seek or a
// commercial resume coincided with a backward clock jump, which disables
// track-completion detection and makes the player look permanently frozen
// on one track. The silent-freeze detector used the inverted comparison
// (`elapsed.inSeconds >= 30`), which a negative elapsed never satisfies —
// so freeze recovery would stop firing under the same conditions.

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/audio_service.dart';

void main() {
  group('AudioPlayerService.isWithinRecentWindow', () {
    test('null eventTime — never within window', () {
      final now = DateTime(2026, 8, 11, 12, 0, 0);
      expect(
        AudioPlayerService.isWithinRecentWindow(
          null,
          now,
          const Duration(seconds: 2),
        ),
        isFalse,
      );
    });

    test('event 500ms ago, 1000ms window — within window', () {
      final event = DateTime(2026, 8, 11, 12, 0, 0);
      final now = event.add(const Duration(milliseconds: 500));
      expect(
        AudioPlayerService.isWithinRecentWindow(
          event,
          now,
          const Duration(milliseconds: 1000),
        ),
        isTrue,
      );
    });

    test('event exactly at window boundary — not within (exclusive)', () {
      final event = DateTime(2026, 8, 11, 12, 0, 0);
      final now = event.add(const Duration(seconds: 2));
      expect(
        AudioPlayerService.isWithinRecentWindow(
          event,
          now,
          const Duration(seconds: 2),
        ),
        isFalse,
      );
    });

    test('event well outside window — not within', () {
      final event = DateTime(2026, 8, 11, 12, 0, 0);
      final now = event.add(const Duration(seconds: 30));
      expect(
        AudioPlayerService.isWithinRecentWindow(
          event,
          now,
          const Duration(seconds: 2),
        ),
        isFalse,
      );
    });

    test(
      'clock jumped backward (negative gap) — not within window, matches '
      'real device symptom where isResumingRecently/isRecentlySeeking got '
      'stuck true forever',
      () {
        // eventTime recorded when the (wrong) clock read 14:00; the user
        // then corrected the clock back 2h to 12:00.
        final event = DateTime(2026, 8, 11, 14, 0, 0);
        final now = DateTime(2026, 8, 11, 12, 0, 0);
        expect(now.difference(event).isNegative, isTrue);

        expect(
          AudioPlayerService.isWithinRecentWindow(
            event,
            now,
            const Duration(seconds: 2),
          ),
          isFalse,
        );
      },
    );

    test(
      'silent-freeze detector: inverted usage (!isWithinRecentWindow) '
      'still triggers recovery after a backward clock jump',
      () {
        final freezeStart = DateTime(2026, 8, 11, 14, 0, 0);
        final now = DateTime(2026, 8, 11, 12, 0, 0); // clock moved back 2h
        final shouldRecover = !AudioPlayerService.isWithinRecentWindow(
          freezeStart,
          now,
          const Duration(seconds: 30),
        );
        expect(shouldRecover, isTrue);
      },
    );
  });
}
