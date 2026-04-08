import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Минимальные стабы — без I/O, без HTTP
// ─────────────────────────────────────────────────────────────────────────────

class FakeTrack {
  final int id;
  final String title;

  const FakeTrack(this.id, this.title);
}

// Фейк очереди скачивания — копирует логику CacheService без sqlite/dio
class FakeDownloadQueue {
  final Map<int, bool> downloadingTracks = {};
  final List<int> queue = [];
  int startProgressiveCalls = 0;

  // Управление: что считать закешированным
  final Set<int> cachedTrackIds = {};

  Future<bool> isTrackCached(int trackId) async => cachedTrackIds.contains(trackId);

  // Копия логики addToBackgroundDownloadQueue
  void addToQueue(int trackId) {
    // Sync guard: уже скачивается
    if (downloadingTracks[trackId] == true) return;

    isTrackCached(trackId).then((isCached) {
      if (isCached) return;

      // Повторная проверка после async
      if (downloadingTracks[trackId] == true) return;

      // Уже в очереди
      if (queue.contains(trackId)) return;

      queue.add(trackId);
      startProgressiveCalls++;
    });
  }
}

// Фейк логики _updateMinTracksBasedOnSpeed — копирует ScheduleService
class FakeSpeedAdaptiveBuffer {
  static const int _slowThresholdBps = 100 * 1024; // 100 KB/s
  static const int _slowMin = 5;
  static const int _fastMin = 2;

  int minTracksBeforePlay = 5;

  // Управляемая скорость (имитирует CacheService.downloadSpeedBytesPerSecond)
  int downloadSpeedBps = 0;

  void updateMinTracksBasedOnSpeed() {
    if (downloadSpeedBps <= 0) return;
    final newMin = downloadSpeedBps < _slowThresholdBps ? _slowMin : _fastMin;
    minTracksBeforePlay = newMin;
  }
}

// Фейк логики _downloadFirstUndownloadedTrack
class FakeSequentialDownloader {
  final List<FakeTrack> tracks;
  final Set<int> cachedIds;
  bool isOnline;
  bool isDisposed;
  bool isDownloadPaused;

  final List<int> downloadedIds = [];
  bool downloadPausedDueToOffline = false;

  FakeSequentialDownloader({
    required this.tracks,
    required this.cachedIds,
    this.isOnline = true,
    this.isDisposed = false,
    this.isDownloadPaused = false,
  });

  Future<bool> isTrackCached(int id) async => cachedIds.contains(id);

  // Копирует логику _downloadFirstUndownloadedTrack:
  // проходит по трекам, пропускает закешированные, скачивает первый некешированный
  Future<void> downloadFirstUndownloadedTrack() async {
    if (isDisposed || isDownloadPaused) return;

    if (!isOnline) {
      isDownloadPaused = true;
      downloadPausedDueToOffline = true;
      return;
    }

    for (final track in tracks) {
      final cached = await isTrackCached(track.id);
      if (cached) continue;

      if (!isOnline) {
        isDownloadPaused = true;
        downloadPausedDueToOffline = true;
        return;
      }

      // Имитируем успешное скачивание
      downloadedIds.add(track.id);
      cachedIds.add(track.id);
      return; // Один трек за вызов
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ───────────────────────────────────────────────────────────────────────────
  group('addToBackgroundDownloadQueue — дедупликация', () {
    test('один trackId — добавляется ровно один раз', () async {
      final q = FakeDownloadQueue();

      q.addToQueue(42);
      await Future.microtask(() {}); // дать async-коллбэку выполниться

      expect(q.queue, [42]);
      expect(q.startProgressiveCalls, 1);
    });

    test('один trackId вызван дважды — в очереди 1 элемент', () async {
      final q = FakeDownloadQueue();

      q.addToQueue(42);
      q.addToQueue(42);
      await Future.microtask(() {});

      expect(q.queue.length, 1);
      expect(q.startProgressiveCalls, 1);
    });

    test('три разных trackId — все добавляются', () async {
      final q = FakeDownloadQueue();

      q.addToQueue(1);
      q.addToQueue(2);
      q.addToQueue(3);
      await Future.microtask(() {});

      expect(q.queue, [1, 2, 3]);
    });

    test('трек уже скачивается — sync guard пропускает без async', () async {
      final q = FakeDownloadQueue();
      q.downloadingTracks[99] = true;

      q.addToQueue(99);
      await Future.microtask(() {});

      expect(q.queue, isEmpty);
      expect(q.startProgressiveCalls, 0);
    });

    test('трек уже в кеше — async guard пропускает', () async {
      final q = FakeDownloadQueue();
      q.cachedTrackIds.add(7);

      q.addToQueue(7);
      await Future.microtask(() {});

      expect(q.queue, isEmpty);
    });

    test('трек начал скачиваться после вызова — async повторная проверка срабатывает', () async {
      final q = FakeDownloadQueue();

      q.addToQueue(55);
      // До выполнения microtask помечаем как скачивающийся
      q.downloadingTracks[55] = true;
      await Future.microtask(() {});

      expect(q.queue, isEmpty);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('_updateMinTracksBasedOnSpeed — адаптивный буфер', () {
    test('скорость 0 — порог не меняется (нет замера)', () {
      final buf = FakeSpeedAdaptiveBuffer()..downloadSpeedBps = 0;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 5);
    });

    test('скорость 200 KB/s (быстрый) — порог снижается до 2', () {
      final buf = FakeSpeedAdaptiveBuffer()
        ..downloadSpeedBps = 200 * 1024;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 2);
    });

    test('скорость ровно 100 KB/s (граница) — быстрый → порог 2', () {
      final buf = FakeSpeedAdaptiveBuffer()
        ..downloadSpeedBps = 100 * 1024;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 2);
    });

    test('скорость 99 KB/s (медленный) — порог остаётся 5', () {
      final buf = FakeSpeedAdaptiveBuffer()
        ..downloadSpeedBps = 99 * 1024;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 5);
    });

    test('скорость 200 KB/s — повторный вызов не меняет уже корректное значение', () {
      final buf = FakeSpeedAdaptiveBuffer()
        ..downloadSpeedBps = 200 * 1024
        ..minTracksBeforePlay = 2;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 2);
    });

    test('скорость 50 KB/s (очень медленный, ~200 KB/s из задачи) — порог 5', () {
      final buf = FakeSpeedAdaptiveBuffer()
        ..downloadSpeedBps = 50 * 1024;
      buf.updateMinTracksBasedOnSpeed();
      expect(buf.minTracksBeforePlay, 5);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('_downloadFirstUndownloadedTrack — пропуск закешированных', () {
    test('все треки закешированы — ничего не скачивается', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B'), FakeTrack(3, 'C')],
        cachedIds: {1, 2, 3},
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, isEmpty);
    });

    test('первый трек не закеширован — скачивается именно он', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B'), FakeTrack(3, 'C')],
        cachedIds: {},
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, [1]);
    });

    test('первые 2 закешированы, третий нет — скачивается третий', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B'), FakeTrack(3, 'C')],
        cachedIds: {1, 2},
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, [3]);
    });

    test('один вызов — скачивается только один трек (не весь список)', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B'), FakeTrack(3, 'C')],
        cachedIds: {},
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds.length, 1);
    });

    test('два последовательных вызова — скачиваются два разных трека', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B'), FakeTrack(3, 'C')],
        cachedIds: {},
      );

      await d.downloadFirstUndownloadedTrack();
      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, [1, 2]);
    });

    test('нет интернета — ставится пауза, ничего не скачивается', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A'), FakeTrack(2, 'B')],
        cachedIds: {},
        isOnline: false,
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, isEmpty);
      expect(d.downloadPausedDueToOffline, isTrue);
      expect(d.isDownloadPaused, isTrue);
    });

    test('disposed — ничего не делает', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A')],
        cachedIds: {},
        isDisposed: true,
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, isEmpty);
    });

    test('уже на паузе — ничего не делает', () async {
      final d = FakeSequentialDownloader(
        tracks: [FakeTrack(1, 'A')],
        cachedIds: {},
        isDownloadPaused: true,
      );

      await d.downloadFirstUndownloadedTrack();

      expect(d.downloadedIds, isEmpty);
    });
  });
}
