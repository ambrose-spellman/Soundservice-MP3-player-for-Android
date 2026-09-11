import 'dart:io';
import 'package:flutter/foundation.dart';
import '../../../models/playlist.dart';
import '../audio_service_state.dart';

/// Resolves audio sources for tracks — finds local files,
/// validates cached audio, and provides URL fallbacks.
///
/// Extracted from AudioPlayerService to isolate track resolution logic.
class TrackSourceResolver {
  final AudioServiceState _state;

  TrackSourceResolver(this._state);

  /// Получение локального пути для трека
  String? getLocalPathForTrack(Track track) {
    if (_state.localPathsCache.containsKey(track.id)) {
      return _state.localPathsCache[track.id];
    }
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      return track.localPath;
    }
    return null;
  }

  /// Проверяет и обеспечивает наличие локального файла трека
  Future<String?> ensureTrackLocalFile(Track track) async {
    String? localPath = getLocalPathForTrack(track) ?? track.localPath;

    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists()) {
        final fileSize = await file.length();
        if (fileSize >= 10240) {
          final cachedTrack = await _state.cacheService?.loadCachedTrack(track.id);
          if (cachedTrack != null) {
            final isValid = await cachedTrack.isAudioValid();
            if (isValid) {
              _state.localPathsCache[track.id] = localPath;
              debugPrint(
                '[AudioService] Track file validated: ${track.id} (${cachedTrack.expectedAudioSize ?? fileSize} bytes)',
              );
              return localPath;
            } else {
              debugPrint(
                '[AudioService] Track file invalid (will be re-downloaded): ${track.id}',
              );
              try {
                await file.delete();
                _state.localPathsCache.remove(track.id);
                _state.historyTrackSnapshots.remove(track.id);
              } catch (e) {
                debugPrint('[AudioService] Error deleting invalid file: $e');
              }
            }
          } else {
            _state.localPathsCache[track.id] = localPath;
            debugPrint(
              '[AudioService] Track file found (no metadata): ${track.id} ($fileSize bytes)',
            );
            return localPath;
          }
        } else {
          debugPrint(
            '[AudioService] Track file too small (incomplete): ${track.id} ($fileSize bytes, minimum: 10240 bytes)',
          );
          try {
            await file.delete();
            _state.localPathsCache.remove(track.id);
            _state.historyTrackSnapshots.remove(track.id);
          } catch (e) {
            debugPrint('[AudioService] Error deleting incomplete file: $e');
          }
        }
      } else {
        _state.localPathsCache.remove(track.id);
      }
    }

    if (_state.cacheService != null) {
      try {
        final cachedPath = await _state.cacheService!.getTrackLocalPath(track.id);
        if (cachedPath != null) {
          final file = File(cachedPath);
          if (await file.exists()) {
            final fileSize = await file.length();
            if (fileSize >= 10240) {
              final cachedTrack = await _state.cacheService!.loadCachedTrack(track.id);
              bool isValid = true;
              if (cachedTrack != null) {
                isValid = await cachedTrack.isAudioValid();
                if (!isValid) {
                  debugPrint(
                    '[AudioService] Track file from cache is invalid: ${track.id}',
                  );
                  try {
                    await file.delete();
                    _state.localPathsCache.remove(track.id);
                    _state.historyTrackSnapshots.remove(track.id);
                  } catch (e) {
                    debugPrint('[AudioService] Error deleting invalid file: $e');
                  }
                  return null;
                }
              }
              if (isValid) {
                _state.localPathsCache[track.id] = cachedPath;
                debugPrint(
                  '[AudioService] Track file from cache validated: ${track.id} (${cachedTrack?.expectedAudioSize ?? fileSize} bytes)',
                );
                return cachedPath;
              }
            } else {
              debugPrint(
                '[AudioService] Track file from cache too small (incomplete): ${track.id} ($fileSize bytes)',
              );
            }
          }
        }
      } catch (e) {
        debugPrint(
          '[AudioService] Error ensuring local file for track ${track.id}: $e',
        );
      }
    }

    return null;
  }

  /// Разрешает аудио-источник для трека (локальный файл или URL)
  Future<String?> resolveTrackAudioSource(Track track) async {
    final localPath = getLocalPathForTrack(track);
    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists() && await file.length() >= 10240) {
        return localPath;
      }
    }

    if (_state.cacheService != null) {
      try {
        final cachedPath = await _state.cacheService!.getTrackLocalPath(track.id);
        if (cachedPath != null) {
          final file = File(cachedPath);
          if (await file.exists() && await file.length() >= 10240) {
            _state.localPathsCache[track.id] = cachedPath;
            return cachedPath;
          }
        }
      } catch (_) {}
    }

    // Never fall back to track.url here — this method is used for crossfade
    // preload. Streaming from HTTP causes ~55 s of audio then hum/noise when
    // the connection degrades. If the file is not cached locally, return null
    // so the caller falls back to the normal _setCurrentTrack() path (which
    // downloads the file before playing it).
    debugPrint(
      '[AudioService] resolveTrackAudioSource: no local file for track ${track.id} (${track.title}) — skipping URL fallback',
    );
    return null;
  }

  /// Обновляет кеш локальных путей для всех треков плейлиста
  Future<void> updateLocalPaths() async {
    if (_state.currentPlaylist == null || _state.cacheService == null) return;

    debugPrint(
      '[AudioService] Updating local paths for playlist: ${_state.currentPlaylist!.name}',
    );

    // ВАЖНО: Раньше здесь был debugPrint с полным путём на КАЖДЫЙ найденный
    // трек — для мега-плейлиста в сотни скачанных треков это давало сотни
    // строк вида "Using cached local path: C:\...\track_cache\<id>\audio.mp3"
    // на каждый вызов setPlaylist(), забивая лог-файл (упирался в дневной
    // лимит размера за десятки минут — см. log_service.dart). Итоговая
    // сводная строка ниже даёт тот же диагностический сигнал без спама.
    int foundFiles = 0;
    for (final track in _state.currentPlaylist!.tracks) {
      if (_state.localPathsCache.containsKey(track.id)) {
        final cachedPath = _state.localPathsCache[track.id]!;
        final file = File(cachedPath);
        if (await file.exists()) {
          foundFiles++;
          continue;
        } else {
          _state.localPathsCache.remove(track.id);
        }
      }

      if (track.localPath != null && track.localPath!.isNotEmpty) {
        final file = File(track.localPath!);
        if (await file.exists()) {
          _state.localPathsCache[track.id] = track.localPath!;
          foundFiles++;
          continue;
        }
      }

      final localPath = await _state.cacheService!.getTrackLocalPath(track.id);
      if (localPath != null) {
        final file = File(localPath);
        if (await file.exists()) {
          _state.localPathsCache[track.id] = localPath;
          foundFiles++;
        }
      }
    }

    debugPrint(
      '[AudioService] Found $foundFiles local files out of ${_state.currentPlaylist!.tracks.length} tracks',
    );
  }

  /// Фильтрация плейлиста, оставляя только скачанные треки
  Future<void> filterDownloadedTracks() async {
    if (_state.currentPlaylist == null || _state.cacheService == null) return;

    debugPrint('[AudioService] Фильтруем скачанные треки...');

    final originalTracks = _state.currentPlaylist!.tracks;
    final downloadedTracks = <Track>[];
    final missingTracks = <Track>[];

    // ВАЖНО: Как и в updateLocalPaths() выше, лог на каждый трек (а не
    // итоговая сводка) для мега-плейлиста в сотни треков забивал лог-файл.
    for (final track in originalTracks) {
      final isCached = await _state.cacheService!.isTrackCached(track.id);
      if (isCached) {
        downloadedTracks.add(track);
      } else {
        missingTracks.add(track);
      }
    }

    debugPrint(
      '[AudioService] Скачано: ${downloadedTracks.length}/${originalTracks.length} треков',
    );

    if (downloadedTracks.isNotEmpty) {
      final filteredPlaylist = Playlist(
        id: _state.currentPlaylist!.id,
        name: _state.currentPlaylist!.name,
        startTime: _state.currentPlaylist!.startTime,
        endTime: _state.currentPlaylist!.endTime,
        days: _state.currentPlaylist!.days,
        startDate: _state.currentPlaylist!.startDate,
        endDate: _state.currentPlaylist!.endDate,
        tracks: downloadedTracks,
      );
      _state.currentPlaylist = filteredPlaylist;
    }

    if (missingTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] Найдено ${missingTracks.length} недоскаченных треков, но фоновая загрузка отключена',
      );
    }
  }

  /// Обновление плейлиста с новыми скачанными треками
  ///
  /// Queue-driven (PlaybackQueue) режим: no-op. `_state.currentShuffledTracks`
  /// — это лишь зеркало `[current, next?]` очереди; массовый addAll сюда
  /// (как раньше) расшатывает это зеркало (наблюдали рост до 23 элементов
  /// вживую в QA-логе) и вообще не нужен — очередь сама подхватывает новые
  /// скачанные треки через reconcile()/refill().
  Future<void> refreshDownloadedTracks({
    required Future<void> Function() syncWithPlayer,
  }) async {
    if (_state.onRequestNextTrack != null) return;
    if (_state.currentPlaylist == null || _state.cacheService == null) return;

    debugPrint('[AudioService] Обновляем список скачанных треков...');

    // Во время воспроизведения НЕ пропускаем полностью — разрешаем ДОБАВЛЯТЬ новые треки.
    // Запрет был нужен чтобы не перестраивать порядок (и не сбивать currentTrackIndex),
    // но добавление новых треков в конец безопасно и полезно при слабом интернете:
    // треки скачиваются постепенно и должны сразу попадать в ротацию.
    final isPlaying = _state.audioPlayer.playing || _state.wasPlaying;

    List<Track> originalTracks;
    if (_state.onGetOriginalPlaylist != null) {
      final originalPlaylist = _state.onGetOriginalPlaylist!(_state.currentPlaylist!.id);
      originalTracks = originalPlaylist?.tracks ?? _state.currentPlaylist!.tracks;
    } else {
      originalTracks = _state.currentPlaylist!.tracks;
    }

    final newDownloadedTracks = <Track>[];

    for (final track in originalTracks) {
      final isCached = await _state.cacheService!.isTrackCached(track.id);
      if (isCached) {
        newDownloadedTracks.add(track);
      }
    }

    final existingTrackIds = _state.currentShuffledTracks.map((t) => t.id).toSet();
    final newTracks = newDownloadedTracks
        .where((track) => !existingTrackIds.contains(track.id))
        .toList();

    if (newTracks.isNotEmpty) {
      debugPrint(
        '[AudioService] Найдены новые скачанные треки: ${newTracks.length} новых, всего=${newDownloadedTracks.length}',
      );

      // Обновляем плейлист независимо от состояния воспроизведения
      final updatedPlaylist = Playlist(
        id: _state.currentPlaylist!.id,
        name: _state.currentPlaylist!.name,
        startTime: _state.currentPlaylist!.startTime,
        endTime: _state.currentPlaylist!.endTime,
        days: _state.currentPlaylist!.days,
        startDate: _state.currentPlaylist!.startDate,
        endDate: _state.currentPlaylist!.endDate,
        tracks: newDownloadedTracks,
      );
      _state.currentPlaylist = updatedPlaylist;

      // Добавляем новые треки в конец — безопасно при воспроизведении:
      // не меняем порядок существующих треков, не сбиваем currentTrackIndex.
      _state.currentShuffledTracks.addAll(newTracks);
      debugPrint(
        '[AudioService] Добавлено ${newTracks.length} новых треков в конец (isPlaying=$isPlaying)',
      );
    } else {
      debugPrint('[AudioService] Новых скачанных треков нет');
    }

    // syncWithPlayer обновляет currentTrackIndex — только если не играем,
    // чтобы не сбить индекс во время воспроизведения.
    if (!isPlaying) {
      await syncWithPlayer();
    }
  }
}
