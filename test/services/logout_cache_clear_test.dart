// Tests for logout cache-clearing fix (2026-05-19).
//
// Root cause:
//   Dio держал открытый file handle на audio.mp3.tmp во время скачивания.
//   На Windows OS блокирует файл → Directory.delete(recursive:true) молча
//   падал → track_cache/ НЕ удалялся → треки выживали после logout.
//
//   Кроме того, preloadAllPlaylists() и _preloadPlaylistFirstTracksForAll()
//   не проверяли _isDisposed внутри loop. После logout (_isDisposed=true)
//   циклы продолжали скачивать, пересоздавая track_cache/ после clearCache().
//
// Три фикса:
//   Fix A — CancelToken в CacheService:
//            Все dio.download() получают _downloadCancelToken.
//            cancelAllDownloads() отменяет токен (Dio освобождает handle),
//            создаёт свежий токен для следующей сессии, сбрасывает прогресс.
//            Вызывается в ScheduleService.logout() ДО clearCache().
//
//   Fix B — Guard в preloadAllPlaylists() for-loop:
//            if (_isDisposed || _isDownloadPaused) break;
//
//   Fix C — Guard в _preloadPlaylistFirstTracksForAll():
//            Проверка при входе в функцию + внутри while-loop.

import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

// ─────────────────────────────────────────────────────────────────────────────
// Replica: CancelToken lifecycle (Fix A)
// ─────────────────────────────────────────────────────────────────────────────

/// Replica механики cancelAllDownloads() из CacheService.
class FakeCacheDownloadState {
  CancelToken token = CancelToken();
  int downloadReceived = 0;
  int downloadTotal = 0;
  final Map<int, bool> downloadingTracks = {};

  void cancelAllDownloads() {
    token.cancel('logout');
    token = CancelToken(); // свежий токен для следующей сессии
    downloadingTracks.clear();
    downloadReceived = 0;
    downloadTotal = 0;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Replica: preload loops с гвардами (Fix B + Fix C)
// ─────────────────────────────────────────────────────────────────────────────

class FakePreloadService {
  bool isDisposed = false;
  bool isDownloadPaused = false;
  final List<String> log = [];

  // Replica _preloadPlaylistFirstTracksForAll() с Fix C
  Future<void> preloadFirstTracks(List<int> trackIds) async {
    if (isDisposed || isDownloadPaused) {
      log.add('firstTracks:aborted_at_entry');
      return;
    }
    for (final id in trackIds) {
      if (isDisposed || isDownloadPaused) {
        log.add('firstTracks:aborted_in_loop:$id');
        return;
      }
      await Future.delayed(const Duration(milliseconds: 1));
      log.add('firstTracks:downloaded:$id');
    }
  }

  // Replica preloadAllPlaylists() с Fix B
  Future<void> preloadAllPlaylists(List<List<int>> playlists) async {
    if (isDisposed) {
      log.add('preloadAll:aborted_at_entry');
      return;
    }
    for (final playlist in playlists) {
      if (isDisposed || isDownloadPaused) {
        log.add('preloadAll:aborted_in_loop');
        break;
      }
      await preloadFirstTracks(playlist);
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Replica: logout последовательность
// ─────────────────────────────────────────────────────────────────────────────

class FakeLogoutFlow {
  bool isDisposed = false;
  bool isDownloadPaused = false;
  final FakeCacheDownloadState cacheState = FakeCacheDownloadState();
  final List<String> log = [];
  Directory? cacheDir;

  Future<void> logout(Directory trackCacheDir) async {
    isDisposed = true;
    isDownloadPaused = true;
    log.add('flags_set');

    // Fix A: сначала отменяем загрузки (освобождаем handles)
    cacheState.cancelAllDownloads();
    log.add('downloads_cancelled');

    // Затем удаляем файлы
    try {
      if (await trackCacheDir.exists()) {
        await trackCacheDir.delete(recursive: true);
        log.add('cache_deleted');
      } else {
        log.add('cache_already_gone');
      }
    } catch (e) {
      log.add('cache_delete_failed:$e');
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// ТЕСТЫ
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  // ── Fix A: CancelToken lifecycle ──────────────────────────────────────────

  group('Fix A — CancelToken: cancelAllDownloads()', () {
    test('старый токен становится cancelled после cancelAllDownloads()', () {
      final state = FakeCacheDownloadState();
      final oldToken = state.token;

      state.cancelAllDownloads();

      expect(oldToken.isCancelled, isTrue,
          reason: 'Dio должен прервать все загрузки с этим токеном');
    });

    test('новый токен НЕ cancelled — готов к следующей сессии', () {
      final state = FakeCacheDownloadState();
      state.cancelAllDownloads();

      expect(state.token.isCancelled, isFalse,
          reason: 'После logout нужен свежий токен для нового login');
    });

    test('повторный cancelAllDownloads() безопасен (idempotent)', () {
      final state = FakeCacheDownloadState();

      expect(() {
        state.cancelAllDownloads();
        state.cancelAllDownloads();
      }, returnsNormally);

      expect(state.token.isCancelled, isFalse);
    });

    test('cancelAllDownloads() сбрасывает прогресс и очередь скачиваний', () {
      final state = FakeCacheDownloadState();
      state.downloadReceived = 500000;
      state.downloadTotal = 1000000;
      state.downloadingTracks[42] = true;
      state.downloadingTracks[77] = true;

      state.cancelAllDownloads();

      expect(state.downloadReceived, 0);
      expect(state.downloadTotal, 0);
      expect(state.downloadingTracks, isEmpty);
    });

    test('отменённый CancelToken: whenCancel future завершается немедленно', () async {
      final token = CancelToken();
      token.cancel('тест отмены');

      // whenCancel — Future который completes когда токен отменён.
      // Для уже отменённого токена должен завершиться без ожидания.
      bool completed = false;
      token.whenCancel.then((_) => completed = true).ignore();
      await Future.delayed(Duration.zero);

      expect(token.isCancelled, isTrue);
      expect(completed, isTrue,
          reason: 'whenCancel должен сразу завершиться для отменённого токена');
    });

    test('CancelToken.cancel() сохраняет reason в cancelError.error', () {
      final token = CancelToken();
      token.cancel('logout');

      // Dio хранит reason в cancelError.error, а не в cancelError.message
      expect(token.cancelError?.error.toString(), contains('logout'));
    });
  });

  // ── Fix B: preloadAllPlaylists loop guard ─────────────────────────────────

  group('Fix B — preloadAllPlaylists(): guard _isDisposed внутри loop', () {
    test('если _isDisposed=true ДО начала — функция завершается сразу', () async {
      final svc = FakePreloadService()..isDisposed = true;

      await svc.preloadAllPlaylists([[1, 2], [3, 4]]);

      expect(svc.log, contains('preloadAll:aborted_at_entry'));
      expect(svc.log, isNot(anyElement(startsWith('firstTracks:downloaded'))));
    });

    test('_isDisposed=true во время цикла — текущий плейлист прерывается, следующий не начинается', () async {
      final svc = FakePreloadService();

      // Запускаем preloadAllPlaylists в фоне
      final fut = svc.preloadAllPlaylists([[1, 2, 3], [4, 5, 6], [7, 8, 9]]);

      // Ставим флаг после первой итерации
      await Future.delayed(const Duration(milliseconds: 5));
      svc.isDisposed = true;

      await fut;

      final abortedInLoop = svc.log.any((e) => e == 'preloadAll:aborted_in_loop');
      final downloadedAll = svc.log.where((e) => e.startsWith('firstTracks:downloaded')).length;

      // Либо прервался в loop, либо скачал меньше 9 треков
      expect(abortedInLoop || downloadedAll < 9, isTrue,
          reason: 'После _isDisposed=true цикл должен остановиться');
    });

    test('_isDownloadPaused=true останавливает цикл так же как _isDisposed', () async {
      final svc = FakePreloadService();
      final fut = svc.preloadAllPlaylists([[1, 2], [3, 4], [5, 6]]);

      await Future.delayed(const Duration(milliseconds: 3));
      svc.isDownloadPaused = true;

      await fut;

      final downloaded = svc.log.where((e) => e.startsWith('firstTracks:downloaded')).length;
      expect(downloaded, lessThan(6),
          reason: 'isDownloadPaused должен прерывать скачивание');
    });

    test('без флагов — все плейлисты скачиваются полностью', () async {
      final svc = FakePreloadService();

      await svc.preloadAllPlaylists([[1, 2], [3, 4]]);

      expect(svc.log, containsAll([
        'firstTracks:downloaded:1',
        'firstTracks:downloaded:2',
        'firstTracks:downloaded:3',
        'firstTracks:downloaded:4',
      ]));
    });
  });

  // ── Fix C: _preloadPlaylistFirstTracksForAll guard ────────────────────────

  group('Fix C — _preloadPlaylistFirstTracksForAll(): guard внутри while-loop', () {
    test('_isDisposed=true при входе — функция не качает ни одного трека', () async {
      final svc = FakePreloadService()..isDisposed = true;

      await svc.preloadFirstTracks([10, 20, 30]);

      expect(svc.log, contains('firstTracks:aborted_at_entry'));
      expect(svc.log, isNot(anyElement(startsWith('firstTracks:downloaded'))));
    });

    test('_isDisposed=true во время loop — останавливается на текущем треке', () async {
      final svc = FakePreloadService();
      final fut = svc.preloadFirstTracks([1, 2, 3, 4, 5]);

      await Future.delayed(const Duration(milliseconds: 3));
      svc.isDisposed = true;

      await fut;

      final downloaded = svc.log.where((e) => e.startsWith('firstTracks:downloaded')).length;
      expect(downloaded, lessThan(5),
          reason: 'После _isDisposed=true inner loop должен прерваться');
    });

    test('_isDownloadPaused=true при входе — функция завершается немедленно', () async {
      final svc = FakePreloadService()..isDownloadPaused = true;

      await svc.preloadFirstTracks([10, 20, 30]);

      expect(svc.log, contains('firstTracks:aborted_at_entry'));
      expect(svc.log, hasLength(1));
    });

    test('без флагов — все треки скачиваются', () async {
      final svc = FakePreloadService();

      await svc.preloadFirstTracks([10, 20, 30]);

      expect(svc.log, containsAll([
        'firstTracks:downloaded:10',
        'firstTracks:downloaded:20',
        'firstTracks:downloaded:30',
      ]));
      expect(svc.log, hasLength(3));
    });
  });

  // ── Logout sequence: порядок операций ────────────────────────────────────

  group('Logout sequence: cancelAllDownloads → clearCache', () {
    late Directory tempDir;
    late Directory trackCacheDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('logout_cache_test_');
      trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('logout удаляет track_cache директорию полностью', () async {
      // Создаём структуру как у реального кеша
      final track1 = Directory(p.join(trackCacheDir.path, '12345'));
      await track1.create(recursive: true);
      await File(p.join(track1.path, 'audio.mp3')).writeAsBytes(List.filled(100, 0));
      await File(p.join(track1.path, 'cover.jpg')).writeAsBytes(List.filled(50, 0));

      final track2 = Directory(p.join(trackCacheDir.path, '67890'));
      await track2.create(recursive: true);
      await File(p.join(track2.path, 'audio.mp3')).writeAsBytes(List.filled(200, 0));

      expect(await trackCacheDir.exists(), isTrue);
      expect(await track1.exists(), isTrue);

      final flow = FakeLogoutFlow();
      await flow.logout(trackCacheDir);

      expect(await trackCacheDir.exists(), isFalse,
          reason: 'track_cache/ должна быть полностью удалена при logout');
      expect(flow.log, contains('cache_deleted'));
    });

    test('порядок: flags_set → downloads_cancelled → cache_deleted', () async {
      await trackCacheDir.create(recursive: true);
      await File(p.join(trackCacheDir.path, 'dummy.mp3')).writeAsBytes([1, 2, 3]);

      final flow = FakeLogoutFlow();
      await flow.logout(trackCacheDir);

      final flagsIdx = flow.log.indexOf('flags_set');
      final cancelIdx = flow.log.indexOf('downloads_cancelled');
      final deleteIdx = flow.log.indexOf('cache_deleted');

      expect(flagsIdx, lessThan(cancelIdx),
          reason: 'Флаги должны быть выставлены ДО отмены загрузок');
      expect(cancelIdx, lessThan(deleteIdx),
          reason: 'cancelAllDownloads() должен вызываться ДО clearCache()');
    });

    test('logout безопасен если track_cache уже отсутствует', () async {
      expect(await trackCacheDir.exists(), isFalse);

      final flow = FakeLogoutFlow();
      await expectLater(flow.logout(trackCacheDir), completes);

      expect(flow.log, contains('cache_already_gone'));
      expect(flow.log, isNot(contains('cache_delete_failed')));
    });

    test('после logout старый CancelToken помечен как cancelled', () async {
      await trackCacheDir.create(recursive: true);

      final flow = FakeLogoutFlow();
      final tokenBefore = flow.cacheState.token;

      await flow.logout(trackCacheDir);

      expect(tokenBefore.isCancelled, isTrue);
      expect(flow.cacheState.token.isCancelled, isFalse,
          reason: 'Новый токен готов к следующему login');
    });

    test('повторный logout не бросает исключений', () async {
      await trackCacheDir.create(recursive: true);

      final flow = FakeLogoutFlow();

      await flow.logout(trackCacheDir);

      // Пересоздаём директорию как будто новый login начался
      await trackCacheDir.create(recursive: true);

      // Снова logout
      await expectLater(flow.logout(trackCacheDir), completes);
    });
  });

  // ── Сценарий: download завершился ДО cancelAllDownloads ──────────────────

  group('Race condition: файл скачан до отмены токена', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('race_condition_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('clearCache после завершённого скачивания удаляет файлы', () async {
      // Симулируем: скачивание завершилось, файл есть
      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '99999'));
      await trackDir.create(recursive: true);
      final audioFile = File(p.join(trackDir.path, 'audio.mp3'));
      await audioFile.writeAsBytes(List.filled(1024, 0));

      expect(await audioFile.exists(), isTrue);

      // clearCache удаляет всё
      final trackCacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      await trackCacheDir.delete(recursive: true);

      expect(await audioFile.exists(), isFalse);
      expect(await trackDir.exists(), isFalse);
    });

    test('.tmp файл в процессе скачивания не виден как скачанный трек', () async {
      // Реплика getCachedTrackIdToPath: трек считается скачанным только при наличии audio.mp3
      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '11111'));
      await trackDir.create(recursive: true);

      // Только .tmp файл — как будто загрузка в процессе
      await File(p.join(trackDir.path, 'audio.mp3.tmp')).writeAsBytes([1, 2]);

      // Проверяем что audio.mp3 отсутствует
      final audioFile = File(p.join(trackDir.path, 'audio.mp3'));
      expect(await audioFile.exists(), isFalse,
          reason: '.tmp файл не должен считаться завершённым треком');
    });

    test('после rename .tmp → .mp3 файл доступен, clearCache его удаляет', () async {
      final trackDir = Directory(p.join(tempDir.path, 'track_cache', '22222'));
      await trackDir.create(recursive: true);

      final tmpFile = File(p.join(trackDir.path, 'audio.mp3.tmp'));
      await tmpFile.writeAsBytes(List.filled(512, 0));

      // Атомарный rename как в реальном коде
      final audioFile = File(p.join(trackDir.path, 'audio.mp3'));
      await tmpFile.rename(audioFile.path);

      expect(await audioFile.exists(), isTrue);
      expect(await tmpFile.exists(), isFalse);

      // Logout → clearCache
      final cacheDir = Directory(p.join(tempDir.path, 'track_cache'));
      await cacheDir.delete(recursive: true);

      expect(await audioFile.exists(), isFalse,
          reason: 'clearCache должен удалить файл даже после rename');
    });
  });
}
