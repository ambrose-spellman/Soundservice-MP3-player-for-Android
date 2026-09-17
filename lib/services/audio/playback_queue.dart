import 'dart:math';

import '../../models/playlist.dart';
import '../schedule_checker.dart';

/// Result of [PlaybackQueue.reconcile] — tells the integration layer what to do
/// after the source of truth (playlists / cache) changed.
class QueueReconcile {
  /// The forward buffer was modified (tracks dropped and/or added).
  final bool bufferChanged;

  /// There is no current track but the buffer now has something playable.
  /// The integration should call [PlaybackQueue.advance] and start playback —
  /// this is what auto-resumes after a playlist swap once the new playlist's
  /// first track finishes downloading (fixes "didn't auto-play after switch").
  final bool canAutoStart;

  const QueueReconcile({
    required this.bufferChanged,
    required this.canAutoStart,
  });
}

/// Pure, deterministic playback queue — "Variant B" (short rolling buffer).
///
/// Replaces the old frozen, fully-shuffled mega-playlist array (`_megaPlaylistTracks`
/// + a shared index re-found/reset on every rebuild). The desync / reinit bugs
/// came from reshuffling that live array and re-seeking the current track; this
/// design removes both by construction.
///
/// Invariants:
///  - Source of truth = [_playlists] + [_songIsRandom], fed by data sync.
///    Updating them NEVER mutates the currently playing [current] track.
///  - Only a SHORT forward buffer is materialized (lookahead), not the whole
///    library. Refilling regenerates only the FUTURE part.
///  - [current] changes ONLY via [advance]; [reconcile]/[refill] never re-pick,
///    re-seek or drop the current track. This is the invariant that prevents
///    "progress jumps to 0 + 1s noise while paused" — nothing reloads current.
///  - [reconcile] preserves the imminent [next] (buffer head) when it stays
///    valid, so an in-flight crossfade preload is not invalidated.
///  - Selection is schedule-aware (evaluated against `now` at pick time) and
///    balanced across active playlists (fair round-robin over playlists,
///    independent of how many tracks each one has), so schedule transitions and
///    server playlist edits apply at the next track boundary without rebuilding
///    a live array.
///
/// No I/O, no timers, no Flutter. The integration layer wires real events
/// (download-complete, data sync, a one-shot schedule alarm) to these methods.
class PlaybackQueue {
  PlaybackQueue({
    this.targetBufferSize = 12,
    int noRepeatWindow = 25,
    Random? random,
  })  : _noRepeatWindow = noRepeatWindow,
        _random = random ?? Random();

  /// How many tracks to keep queued ahead of [current].
  final int targetBufferSize;

  /// Avoid repeating any of the last N queued tracks while a larger pool exists.
  final int _noRepeatWindow;

  final Random _random;

  // ── Source of truth ──
  List<Playlist> _playlists = const [];
  bool _songIsRandom = true;

  // ── Queue state ──
  Track? _current;
  final List<Track> _buffer = [];

  /// Recently queued track ids (most-recent last), capped to [_noRepeatWindow].
  final List<int> _recent = [];

  /// Round-robin cursor over the active playlists (fair airtime per playlist,
  /// regardless of playlist size).
  int _playlistCursor = 0;

  /// Per-playlist sequential cursor for round-robin (non-random) mode.
  final Map<int, int> _trackCursor = {};

  /// Per-playlist last random pick, for immediate-repeat avoidance in tiny pools.
  final Map<int, int> _lastRandom = {};

  /// Sorted available (active ∩ downloaded) track ids the buffer was built from.
  /// Used to detect schedule transitions / server edits / new downloads.
  List<int> _builtPool = const [];

  /// Track ids banned by the user (client-side, immediate). A ban doesn't
  /// delete the locally cached audio file nor immediately update
  /// [_playlists] (that only happens on the next full server sync) — without
  /// this exclusion set, [_pick]/[refill] would happily re-select or
  /// re-buffer a track the instant after it was banned (observed live: a
  /// crossfade straight back into the just-banned track).
  final Set<int> _bannedIds = {};

  /// Played-track history for user "previous" navigation (oldest → newest).
  /// Distinct from [_recent] (which is only for repeat-avoidance on pick).
  final List<Track> _history = [];
  static const int _historyLimit = 300;

  /// Position within [_history] currently being revisited after `previous()`.
  /// null = at the live edge (playing freshly-picked tracks).
  int? _historyPos;

  // ── Read state ──
  Track? get current => _current;
  List<Track> get upcoming => List.unmodifiable(_buffer);

  /// Whether [trackId] is currently excluded via [banTrack]. Lets integration
  /// layers that rebuild their own UI-facing track lists from server/cache
  /// data (e.g. ScheduleService's mega-playlist) filter out banned tracks
  /// too — otherwise a banned track (server still lists it, file still
  /// cached) reappears in the UI on the next rebuild even though this queue
  /// will never select it again, showing a "loading" state that never
  /// resolves instead of the correct empty state.
  bool isBanned(int trackId) => _bannedIds.contains(trackId);

  /// The next track that will play — what the integration preloads for crossfade.
  /// During history replay (after `previous()`), the next track is the forward
  /// history entry, not the buffer head — keep peek consistent with [advance].
  Track? get next {
    if (_historyPos != null && _historyPos! + 1 < _history.length) {
      return _history[_historyPos! + 1];
    }
    return _buffer.isEmpty ? null : _buffer.first;
  }

  /// No current track and nothing buffered — the player should be idle.
  bool get isStarved => _current == null && _buffer.isEmpty;
  int get bufferLength => _buffer.length;
  bool get songIsRandom => _songIsRandom;

  /// Played history (oldest → newest), for "previous" navigation / UI.
  List<Track> get history => List.unmodifiable(_history);

  /// Whether there is an earlier track to step back to.
  bool get canGoPrevious =>
      _historyPos != null ? _historyPos! > 0 : _history.length >= 2;

  // ── Source-of-truth updates (never touch [_current]) ──

  void updatePlaylists(List<Playlist> playlists) {
    _playlists = List.unmodifiable(playlists);
  }

  void setSongIsRandom(bool value) {
    if (_songIsRandom == value) return;
    _songIsRandom = value;
    // Re-pick the FUTURE buffer under the new policy; current keeps playing.
    _buffer.clear();
    _builtPool = const [];
  }

  /// Excludes [trackId] from selection immediately — purges it from the
  /// forward buffer and blocks it from being picked/re-buffered again until
  /// the next full playlists sync removes it server-side. Does NOT touch
  /// [current]: if the banned track is currently playing, the caller is
  /// responsible for calling [advance] afterward to move off it (same as
  /// any other track-completion transition).
  void banTrack(int trackId) {
    _bannedIds.add(trackId);
    _buffer.removeWhere((t) => t.id == trackId);
  }

  /// Full reset (e.g. on logout). Clears everything including [current].
  void clear() {
    _current = null;
    _buffer.clear();
    _recent.clear();
    _trackCursor.clear();
    _lastRandom.clear();
    _playlistCursor = 0;
    _builtPool = const [];
    _history.clear();
    _historyPos = null;
    _bannedIds.clear();
  }

  // ── Core operations ──

  /// Advance to the next track: drops now-invalid future tracks, pops the buffer
  /// head into [current], then tops the buffer back up. Returns the new current,
  /// or null if nothing is playable now — the previous track has already
  /// finished, so [current] becomes null and the caller idles/stops.
  ///
  /// Also serves as "start": when [current] is null this picks the first track.
  Track? advance(
    DateTime now,
    Set<int> downloadedTrackIds, {
    Map<int, String>? downloadedPaths,
  }) {
    // If the user stepped back ("previous"), replay forward through history
    // before resuming fresh selection at the live edge.
    if (_historyPos != null) {
      final forward = _historyPos! + 1;
      if (forward < _history.length) {
        _historyPos = forward;
        _current = _history[forward];
        return _current;
      }
      _historyPos = null; // caught up to the live edge
    }

    _dropInvalid(now, downloadedTrackIds);
    if (_buffer.isEmpty) {
      refill(now, downloadedTrackIds, downloadedPaths: downloadedPaths);
    }
    if (_buffer.isEmpty) {
      _current = null; // previous track finished, nothing playable → idle
      return null;
    }
    _current = _buffer.removeAt(0);
    _pushHistory(_current!);
    refill(now, downloadedTrackIds, downloadedPaths: downloadedPaths);
    return _current;
  }

  /// Step back to the previously played track (user "previous"). Returns it, or
  /// null if there is nothing earlier. Does not touch the forward buffer.
  Track? previous() {
    final target = _historyPos != null
        ? _historyPos! - 1
        : _history.length - 2; // live edge: current is the last entry
    if (target < 0 || target >= _history.length) return null;
    _historyPos = target;
    _current = _history[target];
    return _current;
  }

  /// Tops the forward buffer up to [targetBufferSize] from the current active
  /// set. Returns true if the buffer changed. NEVER touches [current].
  bool refill(
    DateTime now,
    Set<int> downloadedTrackIds, {
    Map<int, String>? downloadedPaths,
  }) {
    var changed = false;
    var guard = 0;
    while (_buffer.length < targetBufferSize) {
      if (guard++ > targetBufferSize * 4) break; // safety net
      final picked = _pick(now, downloadedTrackIds, downloadedPaths);
      if (picked == null) break; // nothing playable
      _buffer.add(picked);
      changed = true;
    }
    _builtPool = _poolSignature(now, downloadedTrackIds);
    return changed;
  }

  /// Reconcile the FUTURE buffer with the current source of truth. Call after a
  /// data sync, a download-complete event, or a schedule boundary. NEVER
  /// touches [current].
  ///  - Drops buffered tracks no longer downloaded or no longer in any active
  ///    playlist (handles schedule transitions and server removals).
  ///  - If the available pool changed (tracks added/removed, new downloads),
  ///    refreshes the future buffer so new tracks enter rotation promptly —
  ///    while preserving the imminent [next] (head) so a crossfade preload
  ///    already in flight is not invalidated.
  QueueReconcile reconcile(
    DateTime now,
    Set<int> downloadedTrackIds, {
    Map<int, String>? downloadedPaths,
  }) {
    final before = _buffer.map((t) => t.id).toList();

    _dropInvalid(now, downloadedTrackIds);

    final pool = _poolSignature(now, downloadedTrackIds);
    if (!_listEquals(pool, _builtPool)) {
      // Pool changed: keep only the imminent next, re-pick the rest.
      if (_buffer.length > 1) {
        final head = _buffer.first;
        _buffer
          ..clear()
          ..add(head);
      }
    }

    refill(now, downloadedTrackIds, downloadedPaths: downloadedPaths);

    final after = _buffer.map((t) => t.id).toList();
    return QueueReconcile(
      bufferChanged: !_listEquals(before, after),
      canAutoStart: _current == null && _buffer.isNotEmpty,
    );
  }

  // ── Internals ──

  /// Drops buffered tracks that are no longer downloaded or no longer in any
  /// active playlist. Does not touch [current].
  void _dropInvalid(DateTime now, Set<int> downloadedTrackIds) {
    final activeIds = _activeTrackIds(now);
    _buffer.removeWhere(
      (t) =>
          !downloadedTrackIds.contains(t.id) ||
          !activeIds.contains(t.id) ||
          _bannedIds.contains(t.id),
    );
  }

  /// Picks the next track, or null if nothing is playable. Fair across active
  /// playlists via a round-robin playlist cursor (independent of pool sizes);
  /// the chosen track avoids the recent window when possible.
  Track? _pick(
    DateTime now,
    Set<int> downloadedTrackIds,
    Map<int, String>? paths,
  ) {
    final active = _activePlaylists(now);
    final pools = <int, List<Track>>{};
    final order = <int>[];
    for (final p in active) {
      final avail = _available(p, downloadedTrackIds, paths);
      if (avail.isNotEmpty) {
        pools[p.id] = avail;
        order.add(p.id);
      }
    }
    if (order.isEmpty) return null;

    final idx = _playlistCursor % order.length;
    _playlistCursor = (idx + 1) % order.length;
    final chosen = _chooseFromPool(order[idx], pools[order[idx]]!);
    _pushRecent(chosen.id);
    return chosen;
  }

  Track _chooseFromPool(int pid, List<Track> pool) {
    if (!_songIsRandom) {
      // Round-robin within the playlist: strict sequential rotation.
      final start = _trackCursor[pid] ?? 0;
      final t = pool[start % pool.length];
      _trackCursor[pid] = (start + 1) % pool.length;
      return t;
    }
    // Random: prefer tracks outside the recent window; if all are recent
    // (small pool), avoid only the immediate last from this playlist.
    var candidates = pool.where((t) => !_recent.contains(t.id)).toList();
    if (candidates.isEmpty) {
      final last = _lastRandom[pid];
      candidates = pool.where((t) => t.id != last).toList();
      if (candidates.isEmpty) candidates = pool;
    }
    final chosen = candidates[_random.nextInt(candidates.length)];
    _lastRandom[pid] = chosen.id;
    return chosen;
  }

  /// Active playlists at [now], ordered deterministically by id.
  List<Playlist> _activePlaylists(DateTime now) {
    final active = ScheduleChecker.getActivePlaylists(_playlists, now);
    active.sort((a, b) => a.id.compareTo(b.id));
    return active;
  }

  /// All track ids that belong to any currently active playlist.
  Set<int> _activeTrackIds(DateTime now) {
    final ids = <int>{};
    for (final p in _activePlaylists(now)) {
      for (final t in p.tracks) {
        ids.add(t.id);
      }
    }
    return ids;
  }

  /// Sorted list of available (active ∩ downloaded ∩ not banned) track ids.
  List<int> _poolSignature(DateTime now, Set<int> downloadedTrackIds) {
    final ids = <int>{};
    for (final p in _activePlaylists(now)) {
      for (final t in p.tracks) {
        if (downloadedTrackIds.contains(t.id) && !_bannedIds.contains(t.id)) {
          ids.add(t.id);
        }
      }
    }
    final list = ids.toList()..sort();
    return list;
  }

  /// Downloaded tracks of [p] in playlist order, with localPath filled in.
  List<Track> _available(
    Playlist p,
    Set<int> downloadedTrackIds,
    Map<int, String>? paths,
  ) {
    final out = <Track>[];
    for (final t in p.tracks) {
      if (!downloadedTrackIds.contains(t.id)) continue;
      if (_bannedIds.contains(t.id)) continue;
      final path = paths?[t.id];
      out.add(
        (path != null && (t.localPath == null || t.localPath!.isEmpty))
            ? t.copyWith(localPath: path)
            : t,
      );
    }
    return out;
  }

  void _pushRecent(int id) {
    _recent.add(id);
    while (_recent.length > _noRepeatWindow) {
      _recent.removeAt(0);
    }
  }

  void _pushHistory(Track t) {
    _history.add(t);
    while (_history.length > _historyLimit) {
      _history.removeAt(0);
      if (_historyPos != null && _historyPos! > 0) _historyPos = _historyPos! - 1;
    }
  }

  static bool _listEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
