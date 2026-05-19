// Tests for two fixes added in commit "fix: same-file crossfade + silent freeze detector"
//
// Fix 1 — Same-file crossfade prevention (_triggerAutoCrossfade):
//   When the next track in the shuffled list resolves to the same local file as the
//   currently playing track, the player used to hand that identical file to SoLoud as
//   a crossfade target. SoLoud loaded it as a new handle starting at vol=0 / pos=0,
//   then the old handle (same file) stopped — leaving the new handle silent forever.
//   Fix: before starting crossfade, scan forward in the shuffled list to find the
//   first track with a different file. If every track is the same file → skip crossfade.
//
// Fix 2 — Silent freeze detector (positionStream listener):
//   After the broken crossfade the player was silent for 34 minutes with no recovery.
//   Fix: positionStream fires every 200 ms. If playing=false && !isPausedByUser &&
//   wasPlaying for ≥30 s, call _forceRecoverFromSilentFreeze().

import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Shared helpers
// ─────────────────────────────────────────────────────────────────────────────

class _FakeTrack {
  final int id;
  final String title;
  final String localPath; // resolved audio source path

  const _FakeTrack(this.id, this.title, this.localPath);
}

// ─────────────────────────────────────────────────────────────────────────────
// Fix 1 helper: replica of _triggerAutoCrossfade same-file search logic
// ─────────────────────────────────────────────────────────────────────────────

/// Returns (index, source) of the first track after [currentIndex] that
/// has a different [localPath] than [currentUri], wrapping around.
/// Returns null when all tracks share the same file (single-file playlist).
({int index, String source})? findNextDifferentTrack({
  required List<_FakeTrack> tracks,
  required int currentIndex,
  required String currentUri,
}) {
  if (tracks.isEmpty) return null;
  for (int offset = 1; offset <= tracks.length; offset++) {
    final candidate = tracks[(currentIndex + offset) % tracks.length];
    if (candidate.localPath != currentUri) {
      return (index: (currentIndex + offset) % tracks.length, source: candidate.localPath);
    }
  }
  return null;
}

/// Replica of the preload same-file skip guard added to _preloadNextTrackForCrossfade.
/// Returns true if preload should be skipped (next track == current file).
bool shouldSkipPreload({
  required List<_FakeTrack> tracks,
  required int currentIndex,
  required String currentUri,
}) {
  if (tracks.isEmpty) return false;
  final nextIndex = (currentIndex + 1) % tracks.length;
  return tracks[nextIndex].localPath == currentUri;
}

// ─────────────────────────────────────────────────────────────────────────────
// Fix 2 helper: replica of the silent freeze detector from positionStream
// ─────────────────────────────────────────────────────────────────────────────

class _FakeFreezeDetector {
  DateTime? _freezeStartTime;
  int recoveryCalls = 0;

  /// Call this every simulated positionStream tick.
  /// [now] lets tests control the clock.
  void tick({
    required bool isPlaying,
    required bool isPausedByUser,
    required bool wasPlaying,
    required bool hasActiveTracks,
    required bool isPlayingCommercial,
    required bool isNavigating,
    required bool crossfadeJustCompleted,
    required bool isCrossfading,
    required bool isCheckingCompletion,
    required DateTime now,
    int freezeThresholdSeconds = 30,
  }) {
    final shouldDetect = !isPlaying &&
        !isPausedByUser &&
        wasPlaying &&
        hasActiveTracks &&
        !isPlayingCommercial &&
        !isNavigating &&
        !crossfadeJustCompleted &&
        !isCrossfading &&
        !isCheckingCompletion;

    if (shouldDetect) {
      _freezeStartTime ??= now;
      if (now.difference(_freezeStartTime!).inSeconds >= freezeThresholdSeconds) {
        _freezeStartTime = null;
        recoveryCalls++;
      }
    } else {
      _freezeStartTime = null;
    }
  }

  bool get isMeasuringFreeze => _freezeStartTime != null;

  void reset() {
    _freezeStartTime = null;
    recoveryCalls = 0;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // FIX 1 — Same-file crossfade prevention
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 1 — _triggerAutoCrossfade: same-file detection', () {
    // Нормальный случай: следующий трек другой файл — поиск не нужен
    test('normal pool: different files → offset 1 returned immediately', () {
      final tracks = [
        const _FakeTrack(1, 'track-A', '/cache/a.mp3'),
        const _FakeTrack(2, 'track-B', '/cache/b.mp3'),
        const _FakeTrack(3, 'track-C', '/cache/c.mp3'),
      ];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 0,
        currentUri: '/cache/a.mp3',
      );
      expect(result, isNotNull);
      expect(result!.index, 1);
      expect(result.source, '/cache/b.mp3');
    });

    // Тот же файл сразу за текущим — ищем дальше
    test('same file at offset 1 → skips to offset 2', () {
      final tracks = [
        const _FakeTrack(1, 'surama', '/cache/surama.mp3'),
        const _FakeTrack(2, 'surama', '/cache/surama.mp3'), // тот же файл
        const _FakeTrack(3, 'other', '/cache/other.mp3'),
      ];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 0,
        currentUri: '/cache/surama.mp3',
      );
      expect(result, isNotNull);
      expect(result!.index, 2);
      expect(result.source, '/cache/other.mp3');
    });

    // Проблемный кейс Ак жол: маленький пул, surama на последнем месте цикла
    // и первом месте следующего — должны найти другой трек
    test('Ak-zhol scenario: small pool, same file at boundary of shuffle cycle → finds different', () {
      // Симулируем: 9 треков, surama встречается дважды подряд
      final tracks = [
        const _FakeTrack(10, 'track-A', '/cache/a.mp3'),
        const _FakeTrack(11, 'track-B', '/cache/b.mp3'),
        const _FakeTrack(12, 'track-C', '/cache/c.mp3'),
        const _FakeTrack(13, 'surama', '/cache/surama.mp3'), // текущий
        const _FakeTrack(14, 'surama', '/cache/surama.mp3'), // следующий — тот же!
        const _FakeTrack(15, 'track-D', '/cache/d.mp3'),
        const _FakeTrack(16, 'track-E', '/cache/e.mp3'),
        const _FakeTrack(17, 'track-F', '/cache/f.mp3'),
        const _FakeTrack(18, 'track-G', '/cache/g.mp3'),
      ];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 3, // surama at index 3
        currentUri: '/cache/surama.mp3',
      );
      expect(result, isNotNull);
      // Должен пропустить index 4 (surama) и найти index 5 (track-D)
      expect(result!.index, 5);
      expect(result.source, '/cache/d.mp3');
    });

    // Все треки — один файл (плейлист из одного трека)
    test('single-file playlist: all tracks same file → returns null, crossfade skipped', () {
      final tracks = List.generate(
        5,
        (i) => _FakeTrack(i, 'surama', '/cache/surama.mp3'),
      );
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 2,
        currentUri: '/cache/surama.mp3',
      );
      expect(result, isNull);
    });

    // Один трек в списке — тот же файл
    test('single track list → returns null', () {
      final tracks = [const _FakeTrack(1, 'solo', '/cache/solo.mp3')];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 0,
        currentUri: '/cache/solo.mp3',
      );
      expect(result, isNull);
    });

    // Пустой список
    test('empty tracks list → returns null', () {
      final result = findNextDifferentTrack(
        tracks: [],
        currentIndex: 0,
        currentUri: '/cache/any.mp3',
      );
      expect(result, isNull);
    });

    // Поиск с wrap-around: текущий — последний в списке
    test('current is last index → wraps around to find different track', () {
      final tracks = [
        const _FakeTrack(1, 'other', '/cache/other.mp3'), // index 0 — другой
        const _FakeTrack(2, 'same', '/cache/same.mp3'),   // index 1
        const _FakeTrack(3, 'same', '/cache/same.mp3'),   // index 2 — текущий (последний)
      ];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 2,
        currentUri: '/cache/same.mp3',
      );
      expect(result, isNotNull);
      // Wrap: offset 1 → index 0 (other)
      expect(result!.index, 0);
      expect(result.source, '/cache/other.mp3');
    });

    // Несколько повторяющихся файлов подряд — находит первый другой
    test('multiple consecutive same files → finds first different after them', () {
      final tracks = [
        const _FakeTrack(1, 'A', '/cache/a.mp3'), // current
        const _FakeTrack(2, 'A', '/cache/a.mp3'), // same
        const _FakeTrack(3, 'A', '/cache/a.mp3'), // same
        const _FakeTrack(4, 'B', '/cache/b.mp3'), // different ← should find this
        const _FakeTrack(5, 'C', '/cache/c.mp3'),
      ];
      final result = findNextDifferentTrack(
        tracks: tracks,
        currentIndex: 0,
        currentUri: '/cache/a.mp3',
      );
      expect(result!.index, 3);
      expect(result.source, '/cache/b.mp3');
    });
  });

  group('Fix 1 — _preloadNextTrackForCrossfade: same-file skip guard', () {
    test('next track is different file → preload should NOT be skipped', () {
      final tracks = [
        const _FakeTrack(1, 'A', '/cache/a.mp3'),
        const _FakeTrack(2, 'B', '/cache/b.mp3'),
      ];
      expect(
        shouldSkipPreload(tracks: tracks, currentIndex: 0, currentUri: '/cache/a.mp3'),
        isFalse,
      );
    });

    test('next track is same file → preload SHOULD be skipped', () {
      final tracks = [
        const _FakeTrack(1, 'surama', '/cache/surama.mp3'),
        const _FakeTrack(2, 'surama', '/cache/surama.mp3'),
      ];
      expect(
        shouldSkipPreload(tracks: tracks, currentIndex: 0, currentUri: '/cache/surama.mp3'),
        isTrue,
      );
    });

    test('single track list → preload skipped (same file loops to itself)', () {
      final tracks = [const _FakeTrack(1, 'only', '/cache/only.mp3')];
      expect(
        shouldSkipPreload(tracks: tracks, currentIndex: 0, currentUri: '/cache/only.mp3'),
        isTrue,
      );
    });

    test('wrap-around: current is last, next wraps to first — different file → no skip', () {
      final tracks = [
        const _FakeTrack(1, 'other', '/cache/other.mp3'), // wraps to this
        const _FakeTrack(2, 'same', '/cache/same.mp3'),   // current (last)
      ];
      expect(
        shouldSkipPreload(tracks: tracks, currentIndex: 1, currentUri: '/cache/same.mp3'),
        isFalse,
      );
    });

    test('wrap-around: current is last, wraps to same file → skip', () {
      final tracks = [
        const _FakeTrack(1, 'same', '/cache/same.mp3'), // wraps to this
        const _FakeTrack(2, 'same', '/cache/same.mp3'), // current (last)
      ];
      expect(
        shouldSkipPreload(tracks: tracks, currentIndex: 1, currentUri: '/cache/same.mp3'),
        isTrue,
      );
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // FIX 2 — Silent freeze detector
  // ═══════════════════════════════════════════════════════════════════════════

  group('Fix 2 — silent freeze detector: guards (no false positives)', () {
    final t0 = DateTime(2026, 4, 27, 10, 0, 0);

    _FakeFreezeDetector makeDetector() => _FakeFreezeDetector();

    // Плеер играет — тишины нет
    test('isPlaying=true → no freeze measured', () {
      final d = makeDetector();
      d.tick(
        isPlaying: true, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false, now: t0,
      );
      expect(d.isMeasuringFreeze, isFalse);
      expect(d.recoveryCalls, 0);
    });

    // Пользователь сам поставил паузу
    test('isPausedByUser=true → not treated as freeze', () {
      final d = makeDetector();
      final t31 = t0.add(const Duration(seconds: 31));
      // 200 тиков по 31 секунде (не реально, но тест синхронный — передаём t31)
      for (int i = 0; i < 200; i++) {
        d.tick(
          isPlaying: false, isPausedByUser: true, wasPlaying: true,
          hasActiveTracks: true, isPlayingCommercial: false,
          isNavigating: false, crossfadeJustCompleted: false,
          isCrossfading: false, isCheckingCompletion: false, now: t31,
        );
      }
      expect(d.recoveryCalls, 0, reason: 'user pause must never trigger recovery');
    });

    // wasPlaying=false — плеер никогда не играл (только что стартовал)
    test('wasPlaying=false → not a freeze', () {
      final d = makeDetector();
      for (int i = 0; i < 200; i++) {
        d.tick(
          isPlaying: false, isPausedByUser: false, wasPlaying: false,
          hasActiveTracks: true, isPlayingCommercial: false,
          isNavigating: false, crossfadeJustCompleted: false,
          isCrossfading: false, isCheckingCompletion: false,
          now: t0.add(Duration(seconds: i * 31)),
        );
      }
      expect(d.recoveryCalls, 0);
    });

    // Нет активных треков (расписание пустое)
    test('hasActiveTracks=false → not a freeze', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: false, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });

    // Идёт реклама
    test('isPlayingCommercial=true → not a freeze', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: true,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });

    // Идёт навигация (next/prev)
    test('isNavigating=true → not a freeze', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: true, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });

    // Grace period после crossfade
    test('crossfadeJustCompleted=true → not a freeze (grace period)', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: true,
        isCrossfading: false, isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });

    // Активный crossfade (два трека одновременно)
    test('isCrossfading=true → not a freeze', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: true, isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });

    // Идёт проверка завершения трека
    test('isCheckingCompletion=true → not a freeze', () {
      final d = makeDetector();
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: true,
        now: t0.add(const Duration(seconds: 31)),
      );
      expect(d.recoveryCalls, 0);
    });
  });

  group('Fix 2 — silent freeze detector: trigger timing', () {
    final t0 = DateTime(2026, 4, 27, 10, 5, 35); // время зависания Ак жол

    void tickSilent(_FakeFreezeDetector d, DateTime now) {
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: now,
      );
    }

    // Менее 30 секунд — ещё не пора
    test('freeze < 30s → no recovery yet', () {
      final d = _FakeFreezeDetector();
      tickSilent(d, t0);                                        // tick 1: clock starts
      tickSilent(d, t0.add(const Duration(seconds: 29)));       // tick 2: 29s elapsed
      expect(d.recoveryCalls, 0);
      expect(d.isMeasuringFreeze, isTrue);
    });

    // Ровно 30 секунд — recovery
    test('freeze = 30s → recovery triggered once', () {
      final d = _FakeFreezeDetector();
      tickSilent(d, t0);                                        // sets start time
      tickSilent(d, t0.add(const Duration(seconds: 30)));       // 30s → fire
      expect(d.recoveryCalls, 1);
      expect(d.isMeasuringFreeze, isFalse, reason: 'clock reset after firing');
    });

    // Более 30 секунд — всё равно один раз (clock сбрасывается после триггера)
    test('freeze > 30s → recovery triggered exactly once per detection cycle', () {
      final d = _FakeFreezeDetector();
      tickSilent(d, t0);
      tickSilent(d, t0.add(const Duration(seconds: 35)));
      expect(d.recoveryCalls, 1);
    });

    // После первого recovery отсчёт начинается заново — второй раз через 30с
    test('after first recovery, next 30s freeze triggers again', () {
      final d = _FakeFreezeDetector();
      // Первый цикл зависания
      tickSilent(d, t0);
      tickSilent(d, t0.add(const Duration(seconds: 30)));
      expect(d.recoveryCalls, 1);

      // Recovery не помогло — плеер всё ещё молчит, clock сброшен
      // Второй цикл — 30с спустя
      final t1 = t0.add(const Duration(seconds: 31));
      tickSilent(d, t1);                                        // новый старт
      tickSilent(d, t1.add(const Duration(seconds: 30)));       // второй триггер
      expect(d.recoveryCalls, 2);
    });

    // Симуляция реального сценария Ак жол: тишина 34 минуты
    test('Ak-zhol scenario: 34 minutes silent → first recovery fires at 30s, not at 34min', () {
      final d = _FakeFreezeDetector();
      // Симулируем тики каждые 200мс в течение 34 минут (всего ~10200 тиков)
      // Но для теста нам достаточно трёх ключевых моментов
      tickSilent(d, t0);                                        // зависание началось
      tickSilent(d, t0.add(const Duration(seconds: 15)));       // ещё нет
      tickSilent(d, t0.add(const Duration(seconds: 30)));       // ← recovery здесь!
      expect(d.recoveryCalls, 1,
          reason: 'should recover at 30s, not wait 34 minutes');
    });
  });

  group('Fix 2 — silent freeze detector: clock resets correctly', () {
    final t0 = DateTime(2026, 4, 27, 10, 0, 0);

    void tickSilent(_FakeFreezeDetector d, DateTime now) {
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: now,
      );
    }

    void tickPlaying(_FakeFreezeDetector d, DateTime now) {
      d.tick(
        isPlaying: true, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: false, crossfadeJustCompleted: false,
        isCrossfading: false, isCheckingCompletion: false,
        now: now,
      );
    }

    // Воспроизведение возобновилось до 30с → часы сбрасываются
    test('playback resumes at 20s → clock resets, no recovery fired', () {
      final d = _FakeFreezeDetector();
      tickSilent(d, t0);                                        // clock starts
      tickSilent(d, t0.add(const Duration(seconds: 20)));       // 20s still frozen
      expect(d.isMeasuringFreeze, isTrue);

      tickPlaying(d, t0.add(const Duration(seconds: 21)));      // resumed!
      expect(d.isMeasuringFreeze, isFalse);
      expect(d.recoveryCalls, 0);
    });

    // Возобновилось, затем снова зависло — новый отсчёт с нуля
    test('play resumes then freezes again → fresh 30s window', () {
      final d = _FakeFreezeDetector();
      // Первое зависание 20с → не триггер
      tickSilent(d, t0);
      tickSilent(d, t0.add(const Duration(seconds: 20)));
      // Воспроизведение возобновилось
      tickPlaying(d, t0.add(const Duration(seconds: 25)));
      expect(d.isMeasuringFreeze, isFalse);
      // Снова зависло
      final t1 = t0.add(const Duration(seconds: 30));
      tickSilent(d, t1);                                        // новый clock start
      tickSilent(d, t1.add(const Duration(seconds: 29)));
      expect(d.recoveryCalls, 0);                               // 29s ещё не хватает
      tickSilent(d, t1.add(const Duration(seconds: 30)));
      expect(d.recoveryCalls, 1);
    });

    // Кратковременная пауза навигации (isNavigating=true) прерывает отсчёт
    test('navigation mid-freeze resets the clock', () {
      final d = _FakeFreezeDetector();
      tickSilent(d, t0);                                        // clock starts
      tickSilent(d, t0.add(const Duration(seconds: 20)));

      // Navigation started — briefly
      d.tick(
        isPlaying: false, isPausedByUser: false, wasPlaying: true,
        hasActiveTracks: true, isPlayingCommercial: false,
        isNavigating: true,                                     // ← navigation guard
        crossfadeJustCompleted: false, isCrossfading: false,
        isCheckingCompletion: false,
        now: t0.add(const Duration(seconds: 21)),
      );
      expect(d.isMeasuringFreeze, isFalse, reason: 'navigation clears freeze clock');

      // Silence again — clock restarts from scratch
      final t1 = t0.add(const Duration(seconds: 22));
      tickSilent(d, t1);                                        // new start
      tickSilent(d, t1.add(const Duration(seconds: 29)));
      expect(d.recoveryCalls, 0);                               // 29s — not yet
      tickSilent(d, t1.add(const Duration(seconds: 30)));
      expect(d.recoveryCalls, 1);
    });
  });
}
