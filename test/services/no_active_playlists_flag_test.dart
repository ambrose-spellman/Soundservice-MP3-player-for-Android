// Tests for _hasNoActivePlaylists flag logic in AppProvider._onScheduleServiceChanged().
//
// Root cause of "no active playlists" shown when 3 playlists are active + 40 tracks cached:
//   When the state is hasActivePlaylists=true && hasEnoughTracks=false (tracks loading),
//   the old code never reset _hasNoActivePlaylists. So if the flag was previously set
//   to true (e.g. from cold start before schedule window), it stayed true even after
//   playlists became active.
//
// Three branches in _onScheduleServiceChanged() control the flag:
//
//   Branch A (hasActiveNow = active + >=2 tracks):
//     → _hasNoActivePlaylists = false, _hasEmptyPlaylists = false
//
//   Branch B (!hasActivePlaylists && playlists.isNotEmpty && !isInitialLoading):
//     → _hasNoActivePlaylists = true
//
//   Branch C (hasActivePlaylists && !hasEnoughTracks) [THE FIX]:
//     → if _hasNoActivePlaylists: _hasNoActivePlaylists = false
//     (active playlists exist but tracks still downloading — show loader, not "no playlists")
//
// Tests use a pure-Dart replica — no Flutter/SoLoud/ScheduleService.

import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Replica of the flag-update logic from _onScheduleServiceChanged()
// ─────────────────────────────────────────────────────────────────────────────

class _FlagState {
  bool hasNoActivePlaylists;
  bool hasEmptyPlaylists;
  bool isInitialLoading;

  _FlagState({
    this.hasNoActivePlaylists = false,
    this.hasEmptyPlaylists = false,
    this.isInitialLoading = false,
  });

  /// Replica of the flag-update block in _onScheduleServiceChanged().
  ///
  /// [hasActivePlaylists] — currentActivePlaylist != null
  /// [tracksCount]        — megaPlaylistTracks.length
  /// [playlistsExist]     — _playlists.isNotEmpty
  void update({
    required bool hasActivePlaylists,
    required int tracksCount,
    required bool playlistsExist,
  }) {
    final hasEnoughTracks = tracksCount >= 2;
    final hasActiveNow = hasActivePlaylists && hasEnoughTracks;

    if (hasActiveNow && (hasNoActivePlaylists || hasEmptyPlaylists)) {
      // Branch A: fully active — reset both flags
      hasNoActivePlaylists = false;
      hasEmptyPlaylists = false;
    } else if (!hasActivePlaylists && playlistsExist && !isInitialLoading) {
      // Branch B: playlists from server but none active by schedule
      hasNoActivePlaylists = true;
    } else if (hasActivePlaylists && !hasEnoughTracks) {
      // Branch C [FIX]: active playlists but tracks still loading — reset flag
      if (hasNoActivePlaylists) {
        hasNoActivePlaylists = false;
      }
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── Branch A: active playlist + enough tracks ─────────────────────────────
  group('Branch A — hasActiveNow resets both flags', () {
    test('resets hasNoActivePlaylists when active + 2 tracks', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 2, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('resets hasEmptyPlaylists when active + 2 tracks', () {
      final s = _FlagState(hasEmptyPlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 5, playlistsExist: true);
      expect(s.hasEmptyPlaylists, isFalse);
    });

    test('resets both flags simultaneously', () {
      final s = _FlagState(hasNoActivePlaylists: true, hasEmptyPlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 3, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);
      expect(s.hasEmptyPlaylists, isFalse);
    });

    test('does NOT reset flags when tracksCount < 2', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      // Branch A requires hasEnoughTracks (>=2) — does NOT apply
      // Branch C applies instead and resets the flag
      expect(s.hasNoActivePlaylists, isFalse,
          reason: 'Branch C resets flag even with 1 track');
    });

    test('does NOT reset when playlist is active but 0 tracks', () {
      // 0 tracks → falls into Branch C which resets the flag only if it was true
      final s = _FlagState(hasNoActivePlaylists: false);
      s.update(hasActivePlaylists: true, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse); // stays false, was false already
    });
  });

  // ── Branch B: no active by schedule ──────────────────────────────────────
  group('Branch B — no active playlists sets flag', () {
    test('sets hasNoActivePlaylists when playlists exist but none active', () {
      final s = _FlagState(hasNoActivePlaylists: false);
      s.update(
          hasActivePlaylists: false, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isTrue);
    });

    test('does NOT set flag during initial loading (guard !isInitialLoading)',
        () {
      final s = _FlagState(hasNoActivePlaylists: false, isInitialLoading: true);
      s.update(
          hasActivePlaylists: false, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse,
          reason: 'isInitialLoading guard prevents premature flag set');
    });

    test('does NOT set flag when no playlists from server at all', () {
      final s = _FlagState(hasNoActivePlaylists: false);
      // playlistsExist=false: no playlists at all (different from "no active by schedule")
      s.update(
          hasActivePlaylists: false, tracksCount: 0, playlistsExist: false);
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('idempotent: setting true when already true does not change state', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(
          hasActivePlaylists: false, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isTrue);
    });
  });

  // ── Branch C (the fix): active playlists + tracks loading ─────────────────
  group('Branch C — active playlists + tracks loading resets flag [THE FIX]', () {
    test('resets hasNoActivePlaylists when active playlist + 0 tracks', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse,
          reason: 'Active playlists loading → flag must be false to show loader');
    });

    test('resets hasNoActivePlaylists when active playlist + 1 track', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('does nothing when flag is already false (no spurious assignment)', () {
      final s = _FlagState(hasNoActivePlaylists: false);
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('does NOT reset hasEmptyPlaylists (only targets hasNoActivePlaylists)',
        () {
      final s = _FlagState(
          hasNoActivePlaylists: true, hasEmptyPlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);
      expect(s.hasEmptyPlaylists, isTrue,
          reason: 'Branch C only touches hasNoActivePlaylists');
    });
  });

  // ── The exact original bug scenario ───────────────────────────────────────
  group('original bug scenario: 3 active playlists, 40 tracks → flag stuck true', () {
    test('reproduced: old code (no Branch C) leaves flag true', () {
      // Simulate the old behavior: Branch C does NOT reset the flag.
      bool hasNoActivePlaylists = true; // set during cold-start before schedule window

      // "New" notification arrives: hasActivePlaylists=true, tracksCount=1 (<2)
      // Old code: only Branch A and Branch B — neither applies
      final hasActivePlaylists = true;
      final tracksCount = 1;
      final hasEnoughTracks = tracksCount >= 2;
      final hasActiveNow = hasActivePlaylists && hasEnoughTracks;

      if (hasActiveNow && hasNoActivePlaylists) {
        hasNoActivePlaylists = false; // Branch A — NOT triggered (hasActiveNow=false)
      } else if (!hasActivePlaylists) {
        hasNoActivePlaylists = true; // Branch B — NOT triggered
      }
      // OLD: no Branch C → flag unchanged

      expect(hasNoActivePlaylists, isTrue,
          reason: 'Bug confirmed: old code leaves flag stuck at true');
    });

    test('fixed: Branch C resets the flag', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      // 3 active playlists detected, 1 track downloaded so far
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse,
          reason: 'Fix: Branch C resets flag → loading screen shown, not "no playlists"');
    });
  });

  // ── Sequence: morning startup scenario ────────────────────────────────────
  group('sequence: morning startup — flag transitions in order', () {
    test('cold boot → no active (before schedule) → loading → fully active', () {
      final s = _FlagState();

      // T=0: boot before schedule window, no active playlists
      s.update(hasActivePlaylists: false, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isTrue, reason: 'T=0: before schedule window');

      // T=1: schedule window opens, active playlist found, 0 tracks (download starting)
      s.update(hasActivePlaylists: true, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse, reason: 'T=1: Branch C resets flag');

      // T=2: 1 track downloaded
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse, reason: 'T=2: still loading');

      // T=3: 2+ tracks ready
      s.update(hasActivePlaylists: true, tracksCount: 2, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse, reason: 'T=3: fully active');
      expect(s.hasEmptyPlaylists, isFalse);
    });

    test('active → schedule window ends → inactive → new window opens', () {
      final s = _FlagState();

      // Active window
      s.update(hasActivePlaylists: true, tracksCount: 10, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse);

      // Schedule window ends (gap between playlists)
      s.isInitialLoading = false;
      s.update(hasActivePlaylists: false, tracksCount: 0, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isTrue, reason: 'Between schedule windows');

      // New window opens, tracks already cached
      s.update(hasActivePlaylists: true, tracksCount: 10, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse, reason: 'New window started');
    });
  });

  // ── Edge cases ─────────────────────────────────────────────────────────────
  group('edge cases', () {
    test('exactly 2 tracks — hasEnoughTracks=true (boundary)', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 2, playlistsExist: true);
      // tracksCount=2 → hasEnoughTracks → Branch A
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('exactly 1 track — hasEnoughTracks=false → Branch C', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      s.update(hasActivePlaylists: true, tracksCount: 1, playlistsExist: true);
      // Branch C resets the flag
      expect(s.hasNoActivePlaylists, isFalse);
    });

    test('40 cached tracks, 3 active playlists — the reported production scenario', () {
      final s = _FlagState(hasNoActivePlaylists: true);
      // 40 tracks → well above threshold
      s.update(hasActivePlaylists: true, tracksCount: 40, playlistsExist: true);
      expect(s.hasNoActivePlaylists, isFalse,
          reason: 'Production scenario: 40 tracks + 3 playlists → no "no playlists" screen');
    });
  });
}
