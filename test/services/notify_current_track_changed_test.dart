// Tests for ScheduleService.shouldNotifyCurrentTrackChanged() — the pure
// decision behind notifyCurrentTrackChanged(), which pings current_song +
// channel status=active on every track change (see app_provider.dart
// onTrackChanged). This is the self-healing resend that was missing after
// 8e03cb3 only restored a single playerStateStream-based channel-status
// send with no retries: if that one send is lost (cold-start race, blip),
// the "on air" dot stays stuck offline until a track naturally changes and
// this fires again.
//
// The real send path (ApiService.sendCurrentSong/sendChannelStatus) is
// covered separately in api_service_test.dart. This file only covers the
// guard/de-dup decision, kept pure and testable without instantiating
// ScheduleService/AudioPlayerService (native audio engine dependency).

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/schedule_service.dart';

void main() {
  group('shouldNotifyCurrentTrackChanged', () {
    test('true for a fresh track with a valid authCode', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 42,
          authCode: 'ORG-CODE',
          lastSentTrackId: null,
        ),
        isTrue,
      );
    });

    test('true when the track differs from the last one sent', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 42,
          authCode: 'ORG-CODE',
          lastSentTrackId: 41,
        ),
        isTrue,
      );
    });

    test('false when trackId is null (no current track yet)', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: null,
          authCode: 'ORG-CODE',
          lastSentTrackId: null,
        ),
        isFalse,
      );
    });

    test('false when authCode is null', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 42,
          authCode: null,
          lastSentTrackId: null,
        ),
        isFalse,
      );
    });

    test('false when authCode is empty', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 42,
          authCode: '',
          lastSentTrackId: null,
        ),
        isFalse,
      );
    });

    test('de-dup: false when this exact track was already the last one sent', () {
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 42,
          authCode: 'ORG-CODE',
          lastSentTrackId: 42,
        ),
        isFalse,
        reason: 'repeated onTrackChanged calls for the same track '
            '(e.g. duplicate callback firing) must not spam the server',
      );
    });

    test('true again once the track changes away and comes back', () {
      // Same track id repeated is deduped, but a genuinely different next
      // track always re-arms the send — this is what makes the ping
      // self-healing on every real track change.
      expect(
        ScheduleService.shouldNotifyCurrentTrackChanged(
          trackId: 43,
          authCode: 'ORG-CODE',
          lastSentTrackId: 42,
        ),
        isTrue,
      );
    });
  });
}
