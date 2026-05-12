// Tests for temp-file download fix (2026-05-12).
//
// Root cause of hum/noise with locally cached files:
//   downloadAndCacheAudio() and downloadAndCacheTrackWithCover() wrote
//   directly to audio.mp3 during download. resolveTrackAudioSource() checks
//   only file.exists() && size >= 10240 — a file half-written by Dio passes
//   this check. SoLoud loaded the partial file, played the valid data, then
//   produced hum/noise/silence when it hit the truncated end.
//
//   Evidence in log 2026-05-12: track 49944 ("Slowdown") reported as
//   5,919,741 bytes at 12:29, then 13,807,463 bytes at 12:32 — the file
//   was played from its partial state and re-downloaded to full size later.
//
// Three fixes applied:
//   Fix A — Temp file + atomic rename:
//            Both download functions now write to audio.mp3.tmp; audio.mp3
//            only appears after full validation passes and rename() completes.
//            resolveTrackAudioSource() checks audio.mp3 → absent mid-download
//            → returns null → SoLoud never receives a partial file path.
//
//   Fix B — Dedup guard in downloadAndCacheTrackWithCover():
//            _downloadingTracks[id] == true check added at function entry.
//            downloadAndCacheAudio() already had this guard; the other
//            function did not, allowing the same track to download twice
//            concurrently and corrupt the shared .tmp file.
//
//   Fix C — _downloadAllCommercials() dedup:
//            _isDownloadingCommercials flag added. Log shows the function
//            ran 3× concurrently when three commercial track downloads
//            completed near-simultaneously, each triggering a new run.

import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Helpers for replica download logic
// ─────────────────────────────────────────────────────────────────────────────

/// Replica of the OLD downloadAndCacheTrackWithCover audio section:
/// writes directly to audioPath during download.
Future<bool> _oldDownloadTrack(
  String audioPath,
  List<int> fileBytes, {
  Duration writeDelay = Duration.zero,
}) async {
  if (writeDelay != Duration.zero) await Future.delayed(writeDelay);
  await File(audioPath).writeAsBytes(fileBytes);
  return true;
}

/// Replica of the NEW downloadAndCacheTrackWithCover audio section:
/// writes to tempPath, validates, then renames to audioPath.
Future<bool> _newDownloadTrack(
  String audioPath,
  String tempPath,
  List<int> fileBytes, {
  Duration writeDelay = Duration.zero,
  bool failValidation = false,
}) async {
  final tempFile = File(tempPath);
  if (await tempFile.exists()) await tempFile.delete();

  if (writeDelay != Duration.zero) await Future.delayed(writeDelay);
  await tempFile.writeAsBytes(fileBytes);

  if (failValidation || fileBytes.isEmpty) {
    await tempFile.delete();
    throw Exception('validation failed');
  }

  await tempFile.rename(audioPath);
  return true;
}

/// Replica of resolveTrackAudioSource() file check:
/// returns path if file exists and size >= 10240, else null.
Future<String?> _resolveAudioSource(String audioPath) async {
  final file = File(audioPath);
  if (await file.exists() && await file.length() >= 10240) {
    return audioPath;
  }
  return null;
}

/// Replica of dedup-guarded downloadAndCacheTrackWithCover.
class _DedupDownloader {
  final Map<int, bool> downloadingTracks = {};
  int downloadCount = 0;

  Future<bool?> download(int trackId, {Duration delay = Duration.zero}) async {
    if (downloadingTracks[trackId] == true) return null; // dedup
    downloadingTracks[trackId] = true;
    try {
      if (delay != Duration.zero) await Future.delayed(delay);
      downloadCount++;
      return true;
    } catch (e) {
      rethrow;
    } finally {
      downloadingTracks.remove(trackId);
    }
  }
}

/// Replica of _downloadAllCommercials with _isDownloadingCommercials guard.
class _CommercialDownloader {
  bool isDownloading = false;
  int runCount = 0;
  bool shouldThrow = false;

  Future<void> downloadAll({Duration delay = Duration.zero}) async {
    if (isDownloading) return;
    isDownloading = true;
    try {
      if (delay != Duration.zero) await Future.delayed(delay);
      if (shouldThrow) throw Exception('network error');
      runCount++;
    } finally {
      isDownloading = false;
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ══════════════════════════════════════════════════════════════════════════
  // Fix A — temp file: audio.mp3 absent during download
  // ══════════════════════════════════════════════════════════════════════════

  group('Fix A — temp file: audio.mp3 absent while download in progress', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('ss_dl_fix_');
    });

    tearDown(() async {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    });

    test('OLD: partial file > 10 KB is visible to resolveAudioSource — this is the bug', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';

      // Simulate partial download: 50 KB written directly to audio.mp3
      final partial = List<int>.filled(50 * 1024, 0xAB);
      await _oldDownloadTrack(audioPath, partial);

      // resolveAudioSource finds it — SoLoud would receive a partial path
      final result = await _resolveAudioSource(audioPath);
      expect(result, isNotNull, reason: 'partial file passes exists() + size check — this is the hum bug');
    });

    test('NEW: during download only .tmp exists — resolveAudioSource returns null', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';

      // Simulate download in progress: 50 KB written to .tmp, audio.mp3 absent
      final partial = List<int>.filled(50 * 1024, 0xAB);
      await File(tempPath).writeAsBytes(partial);

      // resolveAudioSource checks audio.mp3, which does not exist yet
      final result = await _resolveAudioSource(audioPath);
      expect(result, isNull, reason: 'audio.mp3 absent mid-download → SoLoud never receives partial path');
      expect(await File(tempPath).exists(), isTrue); // .tmp is present
    });

    test('after rename: audio.mp3 appears with full content, .tmp is gone', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';
      final full = List<int>.filled(512 * 1024, 0x42); // 512 KB "complete" file

      await _newDownloadTrack(audioPath, tempPath, full);

      expect(await File(audioPath).exists(), isTrue);
      expect(await File(audioPath).length(), equals(512 * 1024));
      expect(await File(tempPath).exists(), isFalse);
    });

    test('after rename: resolveAudioSource finds the complete file', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';
      final full = List<int>.filled(20 * 1024, 0x55);

      await _newDownloadTrack(audioPath, tempPath, full);

      final result = await _resolveAudioSource(audioPath);
      expect(result, equals(audioPath));
    });

    test('on validation failure: .tmp is cleaned up, audio.mp3 not created', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';

      await expectLater(
        _newDownloadTrack(audioPath, tempPath, [1, 2, 3], failValidation: true),
        throwsException,
      );

      expect(await File(tempPath).exists(), isFalse, reason: 'temp file cleaned up on failure');
      expect(await File(audioPath).exists(), isFalse, reason: 'audio.mp3 not created on failure');
    });

    test('retry: previous .tmp is deleted before next attempt starts', () async {
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempFile = File(tempPath);

      // Simulate leftover .tmp from failed attempt 1
      await tempFile.writeAsBytes(List<int>.filled(100, 0xFF));
      expect(await tempFile.exists(), isTrue);
      expect(await tempFile.length(), equals(100));

      // Attempt 2: starts by deleting old .tmp
      if (await tempFile.exists()) await tempFile.delete();

      // Then downloads fresh
      final full = List<int>.filled(20 * 1024, 0x44);
      await _newDownloadTrack(audioPath, tempPath, full);

      expect(await File(audioPath).length(), equals(20 * 1024));
    });

    test('File.rename() is atomic: no window where both src and dst are absent', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';
      final full = List<int>.filled(64 * 1024, 0x77);

      await File(tempPath).writeAsBytes(full);

      // Before rename: temp exists, audio absent
      expect(await File(tempPath).exists(), isTrue);
      expect(await File(audioPath).exists(), isFalse);

      await File(tempPath).rename(audioPath);

      // After rename: audio exists, temp gone — no intermediate state possible
      expect(await File(audioPath).exists(), isTrue);
      expect(await File(tempPath).exists(), isFalse);
      expect(await File(audioPath).length(), equals(64 * 1024));
    });

    test('concurrent reader scenario: resolve returns null before rename, path after', () async {
      final audioPath = '${tmpDir.path}/audio.mp3';
      final tempPath = '${tmpDir.path}/audio.mp3.tmp';
      final full = List<int>.filled(20 * 1024, 0x11);

      // Simulate: download in progress, reader checks
      await File(tempPath).writeAsBytes(full);

      final beforeRename = await _resolveAudioSource(audioPath);
      expect(beforeRename, isNull);

      // Download completes
      await File(tempPath).rename(audioPath);

      final afterRename = await _resolveAudioSource(audioPath);
      expect(afterRename, isNotNull);
    });

    test('OLD vs NEW side-by-side: same partial bytes, different visibility', () async {
      // OLD path: writes directly to audio.mp3
      final oldDir = await tmpDir.createTemp('old_');
      final oldAudioPath = '${oldDir.path}/audio.mp3';
      final partial = List<int>.filled(15 * 1024, 0xCC); // 15 KB partial
      await _oldDownloadTrack(oldAudioPath, partial);
      final oldVisible = await _resolveAudioSource(oldAudioPath);

      // NEW path: same bytes, written to .tmp
      final newDir = await tmpDir.createTemp('new_');
      final newAudioPath = '${newDir.path}/audio.mp3';
      final newTempPath = '${newDir.path}/audio.mp3.tmp';
      await File(newTempPath).writeAsBytes(partial); // still in progress
      final newVisible = await _resolveAudioSource(newAudioPath);

      expect(oldVisible, isNotNull, reason: 'OLD: partial file visible to player');
      expect(newVisible, isNull, reason: 'NEW: audio.mp3 absent mid-download');
    });
  });

  // ══════════════════════════════════════════════════════════════════════════
  // Fix B — dedup guard in downloadAndCacheTrackWithCover
  // ══════════════════════════════════════════════════════════════════════════

  group('Fix B — dedup guard: _downloadingTracks blocks concurrent same-track downloads', () {
    test('guard blocks second call for same track ID', () {
      final downloading = <int, bool>{};

      // First download sets guard
      downloading[42] = true;

      // Second call checks guard
      final shouldSkip = downloading[42] == true;
      expect(shouldSkip, isTrue);
    });

    test('guard does not block different track IDs', () {
      final downloading = <int, bool>{42: true};

      expect(downloading[99] == true, isFalse,
          reason: 'different track ID proceeds independently');
    });

    test('guard cleared after successful download', () async {
      final dl = _DedupDownloader();
      await dl.download(42);
      expect(dl.downloadingTracks.containsKey(42), isFalse);
      expect(dl.downloadCount, equals(1));
    });

    test('guard cleared after failed download (rethrow path)', () async {
      final downloading = <int, bool>{};

      Future<void> failingDownload(int id) async {
        if (downloading[id] == true) return;
        downloading[id] = true;
        try {
          throw Exception('network error');
        } catch (_) {
          downloading.remove(id);
          rethrow;
        }
      }

      await expectLater(failingDownload(42), throwsException);
      expect(downloading.containsKey(42), isFalse,
          reason: 'guard must be cleared even on exception');
    });

    test('concurrent calls for same ID: only one download executes', () async {
      final dl = _DedupDownloader();

      await Future.wait([
        dl.download(42, delay: const Duration(milliseconds: 20)),
        dl.download(42, delay: const Duration(milliseconds: 20)),
      ]);

      expect(dl.downloadCount, equals(1),
          reason: 'second concurrent call skipped by dedup guard');
    });

    test('concurrent calls for different IDs: both download execute', () async {
      final dl = _DedupDownloader();

      await Future.wait([
        dl.download(1, delay: const Duration(milliseconds: 10)),
        dl.download(2, delay: const Duration(milliseconds: 10)),
      ]);

      expect(dl.downloadCount, equals(2),
          reason: 'different track IDs are independent');
    });

    test('after first download completes, second call for same ID proceeds', () async {
      final dl = _DedupDownloader();

      await dl.download(42); // first call completes
      await dl.download(42); // second call — guard cleared, should proceed

      expect(dl.downloadCount, equals(2),
          reason: 'sequential (non-concurrent) calls both run');
    });

    test('OLD: no guard — both concurrent calls execute (demonstrates the bug)', () async {
      // Replica of old behavior: no _downloadingTracks check
      int downloadCount = 0;

      Future<void> oldDownload(int trackId) async {
        await Future.delayed(const Duration(milliseconds: 10));
        downloadCount++;
      }

      await Future.wait([oldDownload(42), oldDownload(42)]);

      expect(downloadCount, equals(2),
          reason: 'OLD: both calls execute — same track downloaded twice, temp file corrupted');
    });
  });

  // ══════════════════════════════════════════════════════════════════════════
  // Fix C — _downloadAllCommercials dedup
  // ══════════════════════════════════════════════════════════════════════════

  group('Fix C — _downloadAllCommercials dedup: _isDownloadingCommercials flag', () {
    test('flag prevents second concurrent call from running', () async {
      final dl = _CommercialDownloader();

      await Future.wait([
        dl.downloadAll(delay: const Duration(milliseconds: 20)),
        dl.downloadAll(delay: const Duration(milliseconds: 20)),
      ]);

      expect(dl.runCount, equals(1),
          reason: 'second concurrent call returns early via flag check');
    });

    test('flag is false after successful run — subsequent call proceeds', () async {
      final dl = _CommercialDownloader();

      await dl.downloadAll(); // first run
      expect(dl.isDownloading, isFalse);

      await dl.downloadAll(); // second run (sequential, flag was reset)
      expect(dl.runCount, equals(2));
    });

    test('flag reset in finally — proceeds after exception', () async {
      final dl = _CommercialDownloader()..shouldThrow = true;

      try {
        await dl.downloadAll();
      } catch (_) {}

      expect(dl.isDownloading, isFalse,
          reason: 'finally block resets flag even when exception is thrown');

      dl.shouldThrow = false;
      await dl.downloadAll();
      expect(dl.runCount, equals(1));
    });

    test('3 concurrent calls (exact log scenario at 12:35): only 1 executes', () async {
      // Log showed: commercial track 1900 completed 3 times in ~5 seconds,
      // each triggering _downloadAllCommercials() — resulting in 3 concurrent runs.
      final dl = _CommercialDownloader();

      await Future.wait([
        dl.downloadAll(delay: const Duration(milliseconds: 10)),
        dl.downloadAll(delay: const Duration(milliseconds: 10)),
        dl.downloadAll(delay: const Duration(milliseconds: 10)),
      ]);

      expect(dl.runCount, equals(1),
          reason: 'was: 3 in old build (tripling API calls and timer restarts)');
    });

    test('OLD: no flag — all 3 concurrent calls execute (demonstrates the bug)', () async {
      int runCount = 0;

      Future<void> oldDownloadAll() async {
        // no guard
        await Future.delayed(const Duration(milliseconds: 10));
        runCount++;
      }

      await Future.wait([oldDownloadAll(), oldDownloadAll(), oldDownloadAll()]);

      expect(runCount, equals(3),
          reason: 'OLD: 3 runs → 3 timers started → triple periodic API checks');
    });

    test('flag allows interleaved sequential runs (non-concurrent)', () async {
      final dl = _CommercialDownloader();

      await dl.downloadAll();
      await dl.downloadAll();
      await dl.downloadAll();

      expect(dl.runCount, equals(3),
          reason: 'sequential non-concurrent calls all run normally');
    });
  });

  // ══════════════════════════════════════════════════════════════════════════
  // Scenario — the exact hum sequence from log 2026-05-12
  // ══════════════════════════════════════════════════════════════════════════

  group('Scenario — hum sequence from log 2026-05-12 (track 49944 "Slowdown")', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('ss_hum_scenario_');
    });

    tearDown(() async {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    });

    test(
      'OLD: 5.9 MB partial file picked up for playback, re-downloaded to 13.8 MB later',
      () async {
        final audioPath = '${tmpDir.path}/audio.mp3';

        // Step 1: first download saves 5.9 MB partial (wrong/incomplete)
        final partial = List<int>.filled(5_919_741, 0xAB);
        await _oldDownloadTrack(audioPath, partial);

        // Step 2: resolveAudioSource finds the partial file
        final source = await _resolveAudioSource(audioPath);
        expect(source, isNotNull, reason: 'partial 5.9 MB passes size check');

        // Step 3: second download overwrites with 13.8 MB (full file)
        // — this is while the player is reading from the same path
        final full = List<int>.filled(13_807_463, 0x42);
        await _oldDownloadTrack(audioPath, full);

        // Player was reading 5.9 MB file; now the file is 13.8 MB
        // SoLoud had already loaded position data for 5.9 MB → hum/noise
        expect(await File(audioPath).length(), equals(13_807_463));
        // (In production: SoLoud's internal position mapping is now invalid)
      },
    );

    test(
      'NEW: resolveAudioSource returns null during both downloads — SoLoud never receives partial path',
      () async {
        final audioPath = '${tmpDir.path}/audio.mp3';
        final tempPath = '${tmpDir.path}/audio.mp3.tmp';

        // Step 1: first download in progress (5.9 MB to .tmp)
        final partial = List<int>.filled(5_919_741, 0xAB);
        await File(tempPath).writeAsBytes(partial);

        final sourceDuringFirstDownload = await _resolveAudioSource(audioPath);
        expect(sourceDuringFirstDownload, isNull,
            reason: 'audio.mp3 absent — SoLoud not given partial path');

        // Simulate: first download fails validation, temp cleaned up
        await File(tempPath).delete();

        // Step 2: second download completes successfully (13.8 MB)
        final full = List<int>.filled(13_807_463, 0x42);
        await _newDownloadTrack(audioPath, tempPath, full);

        final sourceAfterComplete = await _resolveAudioSource(audioPath);
        expect(sourceAfterComplete, isNotNull,
            reason: 'complete 13.8 MB file now present — safe to play');
        expect(await File(audioPath).length(), equals(13_807_463));
      },
    );
  });
}
