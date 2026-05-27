// Tests for the contained Bug 2 fix in ScheduleService._updateMegaPlaylist:
// during playback the live list is updated APPEND-ONLY / IN-PLACE — it is never
// replaced with a freshly-reshuffled `rebuilt`, so the playing index is never
// disturbed ("scroll jumps to 0 + 1s noise" no longer happens on periodic
// updates). These are pure-function replicas of the patched branches.

import 'package:flutter_test/flutter_test.dart';

/// Replica of the "count grew" branch: add only genuinely-new ids to the tail,
/// preserving the existing order (no reshuffle).
List<int> appendOnlyOnGrow(List<int> current, List<int> rebuilt) {
  final existing = current.toSet();
  final toAdd = rebuilt.where((id) => !existing.contains(id)).toList();
  return [...current, ...toAdd];
}

/// Replica of the "localPath changed" branch: update paths of existing tracks
/// in place by id, preserving order (no reshuffle).
List<({int id, String? path})> updatePathsInPlace(
  List<({int id, String? path})> current,
  Map<int, String> pathById,
) {
  return [
    for (final t in current)
      (pathById[t.id] != null && pathById[t.id] != t.path)
          ? (id: t.id, path: pathById[t.id])
          : t,
  ];
}

void main() {
  group('Bug 2 fix — append-only on track count growth', () {
    test('existing order is preserved, new tracks appended to the tail', () {
      final current = [5, 2, 9, 1]; // shuffled order already playing
      final rebuilt = [9, 1, 5, 2, 7, 8]; // reshuffled + 2 new (7, 8)
      final result = appendOnlyOnGrow(current, rebuilt);
      // Prefix == current (NOT reshuffled), new ones at the end.
      expect(result.sublist(0, 4), [5, 2, 9, 1]);
      expect(result.sublist(4).toSet(), {7, 8});
    });

    test('no duplicates when rebuilt overlaps current', () {
      final result = appendOnlyOnGrow([1, 2, 3], [1, 2, 3, 4]);
      expect(result, [1, 2, 3, 4]);
    });

    test('nothing to add → list unchanged', () {
      final result = appendOnlyOnGrow([1, 2, 3], [3, 1, 2]);
      expect(result, [1, 2, 3]); // reshuffled rebuilt ignored, order kept
    });

    test('the current/playing prefix is never reordered', () {
      final current = [10, 20, 30];
      final rebuilt = [30, 20, 10, 40, 50];
      final result = appendOnlyOnGrow(current, rebuilt);
      expect(result.indexOf(10), 0);
      expect(result.indexOf(20), 1);
      expect(result.indexOf(30), 2);
    });
  });

  group('Bug 2 fix — localPath updated in place', () {
    test('paths applied by id, order preserved, no reshuffle', () {
      final current = [
        (id: 5, path: null),
        (id: 2, path: null),
        (id: 9, path: '/old/9.mp3'),
      ];
      final pathById = {5: '/c/5.mp3', 2: '/c/2.mp3', 9: '/old/9.mp3'};
      final result = updatePathsInPlace(current, pathById);
      expect(result.map((t) => t.id), [5, 2, 9]); // order kept
      expect(result[0].path, '/c/5.mp3'); // updated
      expect(result[1].path, '/c/2.mp3'); // updated
      expect(result[2].path, '/old/9.mp3'); // unchanged
    });

    test('tracks without a new path keep their value', () {
      final current = [(id: 1, path: '/c/1.mp3'), (id: 2, path: null)];
      final result = updatePathsInPlace(current, {1: '/c/1.mp3'});
      expect(result[0].path, '/c/1.mp3');
      expect(result[1].path, isNull); // no path provided → left as-is
    });
  });
}
