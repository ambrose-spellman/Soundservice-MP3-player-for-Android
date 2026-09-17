import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/audio/playback_queue.dart';

// ─────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────

Track tk(int id) => Track(
      id: id,
      title: 'T$id',
      artist: 'A',
      url: 'https://x/$id',
      duration: 100,
      localPath: '/cache/$id.mp3',
    );

Playlist pl({
  required int id,
  required List<int> trackIds,
  String start = '00:00',
  String end = '23:59',
  List<int>? days,
}) =>
    Playlist(
      id: id,
      name: 'P$id',
      startTime: start,
      endTime: end,
      days: days ?? const [0, 1, 2, 3, 4, 5, 6],
      startDate: '01.01.2020',
      endDate: '31.12.2099',
      tracks: trackIds.map(tk).toList(),
    );

/// Monday 16.03.2026
DateTime mon(int h, int m) => DateTime(2026, 3, 16, h, m);

Set<int> ids(Iterable<int> xs) => xs.toSet();

void main() {
  // ═══════════════════════════════════════════
  // Balancing (round-robin mode is deterministic)
  // ═══════════════════════════════════════════
  group('PlaybackQueue — balancing across playlists', () {
    test('round-robin alternates playlists fairly (2 playlists)', () {
      final q = PlaybackQueue(targetBufferSize: 6, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2, 3]),
          pl(id: 2, trackIds: [4, 5, 6]),
        ]);

      final picks = <int>[];
      for (var i = 0; i < 6; i++) {
        picks.add(q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]))!.id);
      }
      // Fair rotation p1,p2,p1,p2... + sequential within each playlist.
      expect(picks, [1, 4, 2, 5, 3, 6]);
    });

    test('small playlist is not drowned by a large one (equal airtime)', () {
      final q = PlaybackQueue(targetBufferSize: 20, random: Random(2))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2]), // small
          pl(id: 2, trackIds: [10, 11, 12, 13, 14, 15]), // large
        ]);

      final fromSmall = <int>[];
      final fromLarge = <int>[];
      for (var i = 0; i < 12; i++) {
        final id = q.advance(mon(12, 0), ids([1, 2, 10, 11, 12, 13, 14, 15]))!.id;
        (id < 10 ? fromSmall : fromLarge).add(id);
      }
      // Round-robin over playlists → roughly equal counts despite size gap.
      expect((fromSmall.length - fromLarge.length).abs(), lessThanOrEqualTo(1));
    });
  });

  // ═══════════════════════════════════════════
  // Schedule / cache awareness
  // ═══════════════════════════════════════════
  group('PlaybackQueue — only active + downloaded tracks', () {
    test('inactive playlist is never picked', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2], start: '08:00', end: '12:00'),
          pl(id: 2, trackIds: [9], start: '18:00', end: '22:00'),
        ]);
      for (var i = 0; i < 6; i++) {
        final t = q.advance(mon(10, 0), ids([1, 2, 9]));
        expect(t!.id, isNot(9)); // playlist 2 inactive at 10:00
      }
    });

    test('undownloaded tracks are never picked', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2, 3]),
        ]);
      // Only track 2 is in cache.
      for (var i = 0; i < 4; i++) {
        expect(q.advance(mon(12, 0), ids([2]))!.id, 2);
      }
    });

    test('starved when nothing downloaded for active playlists', () {
      final q = PlaybackQueue(random: Random(1))
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2])]);
      expect(q.advance(mon(12, 0), ids([])), isNull);
      expect(q.isStarved, isTrue);
      expect(q.current, isNull);
    });

    test('fills next/upcoming for crossfade lookahead', () {
      final q = PlaybackQueue(targetBufferSize: 5, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6])]);
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      expect(q.next, isNotNull); // next track ready to preload
      expect(q.bufferLength, 5);
    });
  });

  // ═══════════════════════════════════════════
  // Banned tracks — client-side ban must take effect immediately, without
  // waiting for a server re-sync or for the local file to be deleted.
  //
  // Regression: live device log showed a ban immediately followed by
  // "TRUE CROSSFADE (blacklist): <same track>" — the queue had no concept
  // of a ban and just re-picked/re-buffered the same id right back, since
  // the track was still "downloaded" (local file untouched by a ban) and
  // still present in the playlist (client's _playlists copy isn't
  // re-synced from the server until the next periodic fetch).
  // ═══════════════════════════════════════════
  group('PlaybackQueue — banned tracks', () {
    test('a banned track is purged from the buffer immediately', () {
      final q = PlaybackQueue(targetBufferSize: 5, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6])]);
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      expect(q.upcoming.map((t) => t.id), contains(2));

      q.banTrack(2);

      expect(q.upcoming.map((t) => t.id), isNot(contains(2)));
    });

    test('a banned track is never picked again by refill/advance', () {
      final q = PlaybackQueue(targetBufferSize: 3, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2])]);
      final first = q.advance(mon(12, 0), ids([1, 2]))!;

      q.banTrack(first.id);

      // Only the other track is left in a 2-track pool — every subsequent
      // pick must be it, never the banned one, however many times we ask.
      final other = first.id == 1 ? 2 : 1;
      for (var i = 0; i < 6; i++) {
        expect(q.advance(mon(12, 0), ids([1, 2]))!.id, other);
      }
    });

    test('banning the currently-playing track does not touch current — '
        'the caller must call advance() to move off it', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3])]);
      final current = q.advance(mon(12, 0), ids([1, 2, 3]))!;

      q.banTrack(current.id);

      expect(q.current?.id, current.id);
    });

    test('banning empties a 1-track pool — starves cleanly, no crash', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1])]);
      q.advance(mon(12, 0), ids([1]));

      q.banTrack(1);

      expect(q.advance(mon(12, 0), ids([1])), isNull);
      expect(q.isStarved, isTrue);
    });

    test('reconcile() also respects bans (pool-change detection)', () {
      final q = PlaybackQueue(targetBufferSize: 5, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6])]);
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));

      q.banTrack(3);
      q.reconcile(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));

      expect(q.upcoming.map((t) => t.id), isNot(contains(3)));
    });

    test('isBanned() reflects banned state — lets integrations (e.g. '
        "ScheduleService's UI-facing mega-playlist rebuild) filter banned "
        'tracks out of their own lists too', () {
      final q = PlaybackQueue(random: Random(1))
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2])]);

      expect(q.isBanned(1), isFalse);

      q.banTrack(1);

      expect(q.isBanned(1), isTrue);
      expect(q.isBanned(2), isFalse);
    });
  });

  // ═══════════════════════════════════════════
  // Repeat avoidance
  // ═══════════════════════════════════════════
  group('PlaybackQueue — repeat avoidance', () {
    test('no immediate repeats while the pool is large enough (random mode)', () {
      final q = PlaybackQueue(targetBufferSize: 8, random: Random(7))
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
        ]);
      final picks = <int>[];
      for (var i = 0; i < 10; i++) {
        picks.add(q.advance(mon(12, 0), ids(List.generate(10, (i) => i + 1)))!.id);
      }
      for (var i = 1; i < picks.length; i++) {
        expect(picks[i], isNot(picks[i - 1]), reason: 'adjacent repeat at $i');
      }
    });
  });

  // ═══════════════════════════════════════════
  // BUG 1 — playlist swap must auto-resume after download
  // ═══════════════════════════════════════════
  group('PlaybackQueue — playlist swap (Bug 1: auto-resume)', () {
    test('swap to a not-yet-downloaded playlist starves, then auto-starts', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2])]); // mix A, downloaded

      // Playing mix A.
      expect(q.advance(mon(12, 0), ids([1, 2]))!.id, anyOf(1, 2));

      // Server swaps A → B; B not downloaded yet (cache still has A only).
      q.updatePlaylists([pl(id: 2, trackIds: [10, 11])]);
      final r1 = q.reconcile(mon(12, 0), ids([1, 2]));
      expect(r1.canAutoStart, isFalse); // nothing playable yet

      // Mix A finishes → nothing to play from B → idle (no manual fiddling).
      expect(q.advance(mon(12, 0), ids([1, 2])), isNull);
      expect(q.isStarved, isTrue);

      // B's first track finishes downloading → download-complete event.
      final r2 = q.reconcile(mon(12, 0), ids([10, 11]));
      expect(r2.canAutoStart, isTrue); // <-- integration auto-plays here

      final started = q.advance(mon(12, 0), ids([10, 11]));
      expect(started, isNotNull);
      expect([10, 11], contains(started!.id)); // playing the NEW mix
    });
  });

  // ═══════════════════════════════════════════
  // BUG 2 — reconcile/refill must never touch current
  // ═══════════════════════════════════════════
  group('PlaybackQueue — current is immutable except via advance (Bug 2)', () {
    test('repeated reconcile while "paused" never changes current', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5])]);

      final cur = q.advance(mon(12, 0), ids([1, 2, 3, 4, 5]));
      expect(cur, isNotNull);

      // Simulate periodic data-sync ticks while the user paused.
      for (var i = 0; i < 5; i++) {
        q.reconcile(mon(12, 0), ids([1, 2, 3, 4, 5]));
        expect(identical(q.current, cur), isTrue,
            reason: 'current reloaded on reconcile tick $i');
      }
    });

    test('refill never changes current even when buffer rebuilds', () {
      final q = PlaybackQueue(targetBufferSize: 4, random: Random(3))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6])]);
      final cur = q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      q.refill(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      expect(identical(q.current, cur), isTrue);
    });
  });

  // ═══════════════════════════════════════════
  // Schedule transition (time-based playlist change)
  // ═══════════════════════════════════════════
  group('PlaybackQueue — schedule transition', () {
    test('next track comes from the new active playlist after the boundary', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2], start: '08:00', end: '12:00'),
          pl(id: 2, trackIds: [10, 11], start: '12:00', end: '18:00'),
        ]);

      // Morning → playlist 1.
      expect([1, 2], contains(q.advance(mon(9, 0), ids([1, 2, 10, 11]))!.id));

      // Afternoon → current finished, advance pulls from playlist 2.
      expect([10, 11], contains(q.advance(mon(13, 0), ids([1, 2, 10, 11]))!.id));
    });

    test('current keeps playing through a boundary (reconcile does not switch)', () {
      final q = PlaybackQueue(random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([
          pl(id: 1, trackIds: [1, 2], start: '08:00', end: '12:00'),
          pl(id: 2, trackIds: [10, 11], start: '12:00', end: '18:00'),
        ]);
      final cur = q.advance(mon(11, 50), ids([1, 2, 10, 11]));
      // Boundary passes while the long mix is still playing.
      q.reconcile(mon(12, 5), ids([1, 2, 10, 11]));
      expect(identical(q.current, cur), isTrue); // not interrupted
    });
  });

  // ═══════════════════════════════════════════
  // Server playlist edits (composition changes)
  // ═══════════════════════════════════════════
  group('PlaybackQueue — server edits playlist composition', () {
    test('track removed from playlist is dropped from the future buffer', () {
      final q = PlaybackQueue(targetBufferSize: 6, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3])]);
      q.advance(mon(12, 0), ids([1, 2, 3]));
      expect(q.upcoming.any((t) => t.id == 3), isTrue);

      // Server removes track 3 (and it's evicted from cache).
      q.updatePlaylists([pl(id: 1, trackIds: [1, 2])]);
      q.reconcile(mon(12, 0), ids([1, 2]));
      expect(q.upcoming.any((t) => t.id == 3), isFalse);
    });

    test('track added to playlist becomes available after reconcile', () {
      final q = PlaybackQueue(targetBufferSize: 10, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2])]);
      q.advance(mon(12, 0), ids([1, 2]));

      // Server adds track 3; it downloads.
      q.updatePlaylists([pl(id: 1, trackIds: [1, 2, 3])]);
      q.reconcile(mon(12, 0), ids([1, 2, 3]));

      final seen = <int>{};
      for (var i = 0; i < 9; i++) {
        seen.add(q.advance(mon(12, 0), ids([1, 2, 3]))!.id);
      }
      expect(seen, contains(3));
    });
  });

  // ═══════════════════════════════════════════
  // Mode switch
  // ═══════════════════════════════════════════
  group('PlaybackQueue — song_is_random toggle', () {
    test('switching mode rebuilds the future buffer but keeps current', () {
      final q = PlaybackQueue(targetBufferSize: 5, random: Random(1))
        ..setSongIsRandom(false)
        ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6])]);
      final cur = q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      q.setSongIsRandom(true);
      expect(q.upcoming, isEmpty); // future cleared, re-picked lazily
      q.refill(mon(12, 0), ids([1, 2, 3, 4, 5, 6]));
      expect(identical(q.current, cur), isTrue);
      expect(q.bufferLength, greaterThan(0));
    });
  });

  // ═══════════════════════════════════════════
  // History / previous navigation (needed for full AudioService migration)
  // ═══════════════════════════════════════════
  group('PlaybackQueue — history & previous()', () {
    PlaybackQueue freshSeq() => PlaybackQueue(targetBufferSize: 4, random: Random(1))
      ..setSongIsRandom(false)
      ..updatePlaylists([pl(id: 1, trackIds: [1, 2, 3, 4, 5, 6, 7, 8])]);

    test('no previous before two tracks have played', () {
      final q = freshSeq();
      expect(q.canGoPrevious, isFalse);
      expect(q.previous(), isNull);
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      expect(q.canGoPrevious, isFalse); // only one played
      expect(q.previous(), isNull);
    });

    test('previous() steps back through played history', () {
      final q = freshSeq();
      final played = <Track>[];
      for (var i = 0; i < 4; i++) {
        played.add(q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]))!);
      }
      // Now at played[3]; previous → played[2], then played[1].
      expect(q.canGoPrevious, isTrue);
      expect(identical(q.previous(), played[2]), isTrue);
      expect(identical(q.previous(), played[1]), isTrue);
      expect(identical(q.previous(), played[0]), isTrue);
      expect(q.previous(), isNull); // nothing before the first
    });

    test('advance after previous replays forward through history, then resumes', () {
      final q = freshSeq();
      final played = <Track>[];
      for (var i = 0; i < 4; i++) {
        played.add(q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]))!);
      }
      q.previous(); // → played[2]
      q.previous(); // → played[1]
      // Forward replay through the already-played tracks.
      expect(identical(q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8])), played[2]), isTrue);
      expect(identical(q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8])), played[3]), isTrue);
      // Caught up to the live edge → next advance is a fresh pick (new track).
      final fresh = q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]))!;
      expect(played.contains(fresh), isFalse);
    });

    test('reconcile/refill never disturb history navigation (current stays)', () {
      final q = freshSeq();
      for (var i = 0; i < 3; i++) {
        q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      }
      final back = q.previous();
      q.reconcile(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      q.refill(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      expect(identical(q.current, back), isTrue);
    });

    test('clear() wipes history', () {
      final q = freshSeq();
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      q.advance(mon(12, 0), ids([1, 2, 3, 4, 5, 6, 7, 8]));
      q.clear();
      expect(q.history, isEmpty);
      expect(q.canGoPrevious, isFalse);
    });
  });
}
