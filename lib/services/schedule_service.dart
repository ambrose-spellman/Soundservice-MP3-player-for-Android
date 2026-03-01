import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import '../models/cached_track.dart';
import '../exceptions/api_exceptions.dart';
import 'api_service.dart';
import 'cache_service.dart';
import 'audio_service.dart';
import 'commercial_service.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, VoidCallback;
import 'package:flutter/foundation.dart' as foundation;
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:ntp/ntp.dart';
import 'timezone_service.dart';
import 'package:just_audio/just_audio.dart' as ja;

const bool _scheduleServiceLogsEnabled = true;

void debugPrint(String? message, {int? wrapWidth}) {
  if (_scheduleServiceLogsEnabled) {
    foundation.debugPrint(message, wrapWidth: wrapWidth);
  }
}

class ScheduleService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  final CacheService _cacheService = CacheService();
  final AudioPlayerService _audioService = AudioPlayerService();
  CommercialService? _commercialService;
  bool _commercialsInitialized = false;

  VoidCallback? onPlaylistFullyDownloaded;
  VoidCallback? onPlaylistReady;
  VoidCallback?
  onPlaylistReadyWithTwoTracks; // Новый callback для готовности с 2 треками
  VoidCallback? onDownloadStarted; // Callback для начала загрузки
  VoidCallback? onPlaylistSwitchedBySchedule; // Callback для переключения плейлиста по расписанию

  List<Playlist> _playlists = [];
  Playlist? _currentActivePlaylist;
  Timer? _scheduleTimer;
  Timer? _syncTimer;
  Timer? _cacheStatusTimer;
  Timer? _playlistCheckTimer; // Таймер проверки плейлистов каждые 3 минуты
  String? _authCode;
  int? _lastSentCurrentSongId;
  StreamSubscription<ja.PlayerState>? _playerStateSubscription;
  bool _wasPlaying = false;

  // Отправка current_song с ожиданием фактического начала воспроизведения
  // Ждём до maxWaitMs пока плеер реально начнёт воспроизведение, затем отправляем один POST
  Future<void> _sendCurrentSongWhenPlaying(int trackId) async {
    try {
      // Дедупликация: если уже отправляли этот id — пропускаем
      if (_lastSentCurrentSongId != null && _lastSentCurrentSongId == trackId) {
        debugPrint('[ScheduleService] current_song $trackId already sent recently, skipping');
        return;
      }

      // Ждём короткий порог воспроизведения (например 500ms) для уверенности,
      // но не дольше maxWaitMs (защитный таймаут). Если к моменту отправки
      // текущий трек отличается от ожидаемого, отправим фактический текущий id.
      final thresholdMs = 500; // ждать ~0.5 секунды воспроизведения
      final maxWaitMs = 3000; // ждать не более 3 секунд в сумме
      final checkIntervalMs = 150;
      var waited = 0;

      // Ждем, пока плеер действительно начнёт воспроизведение (playing == true)
      while (waited < maxWaitMs) {
        try {
          final isPlaying = _audioService.playing;
          final current = _audioService.currentTrack;
          final posMs = _audioService.position.inMilliseconds;

          // Если текущий трек совпадает и позиция >= threshold — готово
          if (current != null && current.id == trackId && posMs >= thresholdMs) {
            debugPrint('[ScheduleService] track $trackId reached threshold ${thresholdMs}ms (pos=$posMs)');
            break;
          }
          // Иначе продолжаем ждать до таймаута. Не выходим раньше — возможно
          // плеер ещё кеширует/инициализирует трек и временно current==null.
        } catch (_) {}

        await Future.delayed(Duration(milliseconds: checkIntervalMs));
        waited += checkIntervalMs;
      }

      // Определяем фактический текущий трек к моменту отправки и отправляем его.
      final finalCurrent = _audioService.currentTrack;
      if (finalCurrent == null) {
        debugPrint('[ScheduleService] No current track to send after wait (expected $trackId)');
        return;
      }

      final idToSend = finalCurrent.id;

      if (_lastSentCurrentSongId != null && _lastSentCurrentSongId == idToSend) {
        debugPrint('[ScheduleService] current_song $idToSend already sent recently, skipping');
        return;
      }

      if (_authCode != null) {
        debugPrint('[ScheduleService] Sending current_song id=$idToSend (expected was $trackId)');
        _apiService.sendCurrentSong(idToSend, _authCode!).catchError((e) {
          debugPrint('[ScheduleService] Error sending current_song: $e');
        });
        _lastSentCurrentSongId = idToSend;
      }
    } catch (e) {
      debugPrint('[ScheduleService] Exception in _sendCurrentSongWhenPlaying: $e');
    }
  }

  // Флаг для отслеживания пользовательского выбора плейлиста
  // Удален флаг _isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  // Флаг для предотвращения автоматического переключения при инициализации
  bool _isInitializing = false;

  // Флаг для проверки авторизации при загрузке плейлистов
  bool _checkAuth = true;

  // Новая логика прогрессивной загрузки
  bool _isDownloading = false;
  Playlist? _currentDownloadingPlaylist;
  int _currentDownloadingTrackIndex = 0;
  bool _isDownloadPaused = false;

  // Stream для уведомления об обновлении прогресса скачивания
  final StreamController<Map<int, int>> _downloadProgressController =
      StreamController<Map<int, int>>.broadcast();

  // Stream для уведомлений (интернет, ошибки и т.д.)
  final StreamController<String> _notificationController =
      StreamController<String>.broadcast();

  // Геттеры для подписки на стримы
  Stream<Map<int, int>> get downloadProgressStream =>
      _downloadProgressController.stream;
  Stream<String> get notificationStream => _notificationController.stream;

  // Состояние загрузки по плейлистам
  final Map<int, List<Track>> _playlistShuffledTracks =
      {}; // playlistId -> shuffled tracks
  final Map<int, int> _playlistDownloadedCount =
      {}; // playlistId -> downloaded count
  final Map<int, bool> _playlistReadyToPlay =
      {}; // playlistId -> ready (min 2 tracks)

  // Отслеживание состояния интернета
  bool _isOnline = true;
  bool _wasDownloadingWhenOffline = false;

  // ========== МЕГА-ПЛЕЙЛИСТ ==========
  // Единый плейлист, содержащий треки из всех активных плейлистов
  List<Track> _megaPlaylistTracks = [];
  // Отложенное обновление мега‑плейлиста (применяется безопасно при смене трека)
  List<Track>? _pendingMegaPlaylistTracks;
  // Отложенный новый мега-плейлист (устанавливается после завершения текущего трека)
  Playlist? _pendingNewPlaylist;
  List<Playlist>? _pendingNewActivePlaylists;
  Timer? _megaPlaylistUpdateTimer;
  static const Duration _megaPlaylistUpdateInterval = Duration(minutes: 10);
  bool _songIsRandom = true; // режим построения мега-плейлиста по умолчанию
  final Map<int, String> _trackIdToPlaylistName =
      {}; // trackId -> playlist name

  bool _isDisposed = false;

  // Геттеры для новой логики
  bool get isDownloading => _isDownloading;
  Playlist? get currentDownloadingPlaylist => _currentDownloadingPlaylist;
  bool get isDownloadPaused => _isDownloadPaused;

  // Геттер для мега-плейлиста
  List<Track> get megaPlaylistTracks => _megaPlaylistTracks;
  bool get isSongRandomMode => _songIsRandom;

  /// Применяем режим воспроизведения (random / round‑robin) и перестраиваем мега‑плейлист
  Future<void> _applySongRandomSetting(
    bool isRandom, {
    String source = 'unknown',
  }) async {
    if (_songIsRandom == isRandom) {
      debugPrint(
        '[ScheduleService] song_is_random unchanged ($isRandom), source=$source',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] Applying song_is_random from server: $isRandom (source=$source)',
    );

    _songIsRandom = isRandom;
    debugPrint(
      '[ScheduleService] song_is_random updated to $_songIsRandom (source=$source), rebuilding mega playlist',
    );

    // Перестраиваем мега‑плейлист согласно новому режиму
    await _createMegaPlaylist();

    if (_megaPlaylistTracks.isEmpty) {
      debugPrint('[ScheduleService] Mega playlist is empty after mode change');
      return;
    }

    // Обновляем треки в аудиосервисе без прерывания текущего трека
    _safeUpdateMegaPlaylist(_megaPlaylistTracks);

    // Если плеер уже играет — принудительно обновляем список треков,
    // чтобы следующий трек был по новому режиму
    if (_audioService.playing || _audioService.currentTrack != null) {
      final activePlaylists = getAllActivePlaylists();
      _audioService.updateActivePlaylists(activePlaylists);
      _audioService.setShuffledTracks(_megaPlaylistTracks);
    } else {
      _audioService.setShuffledTracks(_megaPlaylistTracks);
    }

    notifyListeners();
  }
  String? getPlaylistNameForTrack(int trackId) {
    // Сначала проверяем маппинг
    final mappedName = _trackIdToPlaylistName[trackId];
    if (mappedName != null) {
      return mappedName;
    }

    // Если нет в маппинге - ищем трек во всех плейлистах
    for (final playlist in _playlists) {
      if (playlist.tracks.any((track) => track.id == trackId)) {
        // Обновляем маппинг для будущих запросов
        _trackIdToPlaylistName[trackId] = playlist.name;
        return playlist.name;
      }
    }

    return null;
  }

  Future<void> refreshMegaPlaylistManually() async {
    await _updateMegaPlaylist();
  }

  Track? getTrackById(int trackId) {
    for (final track in _megaPlaylistTracks) {
      if (track.id == trackId) {
        return track;
      }
    }

    for (final playlist in _playlists) {
      for (final track in playlist.tracks) {
        if (track.id == trackId) {
          return track;
        }
      }
    }

    return null;
  }

  /// Переключение на следующий активный плейлист (упрощенная версия)
  Future<void> _switchToNextActivePlaylist() async {
    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist switch');
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist switch',
      );
      return;
    }

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint('[ScheduleService] No active playlists, stopping playback');
      _audioService.stop();
      _currentActivePlaylist = null;
      notifyListeners();
      return;
    }

    // Если только один активный плейлист, остаемся с ним
    if (activePlaylists.length == 1) {
      debugPrint(
        '[ScheduleService] Only one active playlist, staying with current',
      );
      return;
    }

    // Находим следующий плейлист после текущего
    Playlist? nextPlaylist;
    if (_currentActivePlaylist != null) {
      final currentIndex = activePlaylists.indexWhere(
        (p) => p.id == _currentActivePlaylist!.id,
      );

      if (currentIndex != -1) {
        // Переключаемся на следующий плейлист в списке
        final nextIndex = (currentIndex + 1) % activePlaylists.length;
        nextPlaylist = activePlaylists[nextIndex];
        debugPrint(
          '[ScheduleService] Switching from ${_currentActivePlaylist!.name} to ${nextPlaylist.name}',
        );
      } else {
        // Текущий плейлист не найден в активных, берем первый
        nextPlaylist = activePlaylists.first;
        debugPrint(
          '[ScheduleService] Current playlist not found in active, switching to ${nextPlaylist.name}',
        );
      }
    } else {
      // Нет текущего плейлиста, берем первый
      nextPlaylist = activePlaylists.first;
      debugPrint(
        '[ScheduleService] No current playlist, switching to ${nextPlaylist.name}',
      );
    }

    // Переключаемся на следующий плейлист (обычное переключение без fade)
    debugPrint(
      '[ScheduleService] 🔄 SWITCHING PLAYLIST: ${_currentActivePlaylist?.name ?? "None"} → ${nextPlaylist.name}',
    );
    debugPrint(
      '[ScheduleService] 🎲 New random track count will be generated for: ${nextPlaylist.name}',
    );
    await _switchToPlaylist(nextPlaylist);
    debugPrint(
      '[ScheduleService] ✅ Successfully switched to playlist: ${nextPlaylist.name}',
    );
  }

  /// Запуск таймера расписания (событийный подход)
  void _startScheduleTimer() {
    debugPrint('[ScheduleService] _startScheduleTimer() called');
    _scheduleTimer?.cancel();

    debugPrint('[ScheduleService] Event-based schedule timer started');
  }

  /// Предварительная подготовка следующего плейлиста для плавного переключения
  Future<void> _prepareNextPlaylist() async {
    if (_isDisposed || _authCode == null) {
      debugPrint(
        '[ScheduleService] Service disposed or no auth, skipping preparation',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] 🚀 PREPARING NEXT PLAYLIST for smooth switch...',
    );

    // Получаем все активные плейлисты
    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint('[ScheduleService] No active playlists for preparation');
      return;
    }

    // Находим следующий плейлист
    Playlist? nextPlaylist;
    if (_currentActivePlaylist != null) {
      final currentIndex = activePlaylists.indexWhere(
        (p) => p.id == _currentActivePlaylist!.id,
      );
      if (currentIndex != -1 && currentIndex < activePlaylists.length - 1) {
        nextPlaylist = activePlaylists[currentIndex + 1];
      } else {
        nextPlaylist = activePlaylists.first;
      }
    } else {
      nextPlaylist = activePlaylists.first;
    }

    // nextPlaylist не может быть null, так как activePlaylists.first всегда возвращает значение
    debugPrint('[ScheduleService] Preparing playlist: ${nextPlaylist.name}');

    // Проверяем готовность плейлиста
    await _updatePlaylistDownloadProgress(nextPlaylist.id);
    final downloadedCount = _playlistDownloadedCount[nextPlaylist.id] ?? 0;

    if (downloadedCount >= 2) {
      // Плейлист готов - подготавливаем перемешанные треки
      final shuffledTracks = _playlistShuffledTracks[nextPlaylist.id];
      if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
        // Устанавливаем подготовленный плейлист в AudioService
        _audioService.setPreparedPlaylist(nextPlaylist, shuffledTracks);
        debugPrint(
          '[ScheduleService] ✅ Playlist prepared successfully: ${nextPlaylist.name}',
        );
      } else {
        debugPrint(
          '[ScheduleService] No shuffled tracks available for preparation',
        );
      }
    } else {
      debugPrint(
        '[ScheduleService] Playlist not ready for preparation: $downloadedCount tracks',
      );
    }
  }

  // Проверка готовности плейлиста к воспроизведению (минимум 2 трека)
  bool isPlaylistReadyToPlay(int playlistId) {
    return _playlistReadyToPlay[playlistId] ?? false;
  }

  // Получение количества скачанных треков (из памяти, обновляется при проверке кеша)
  int getPlaylistDownloadedCount(int playlistId) {
    return _playlistDownloadedCount[playlistId] ?? 0;
  }

  // Принудительная проверка кеша для всех плейлистов
  Future<void> refreshAllPlaylistsCacheStatus() async {
    for (final playlist in _playlists) {
      await _updatePlaylistDownloadProgress(playlist.id);
    }
    notifyListeners(); // Уведомляем UI об обновлении
  }

  int getPlaylistTotalCount(int playlistId) {
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );
    return playlist.tracks.length;
  }

  // ========== МЕГА-ПЛЕЙЛИСТ МЕТОДЫ ==========

  /// Создает мега-плейлист из всех активных плейлистов
  Future<void> _createMegaPlaylist() async {
    debugPrint(
      '[ScheduleService] ===== CREATING MEGA PLAYLIST ===== (mode: ${_songIsRandom ? 'random' : 'round-robin'})',
    );

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists found for mega playlist',
      );
      _megaPlaylistTracks.clear();
      return;
    }

    // Собираем скачанные треки по плейлистам
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = await _getDownloadedTracksForPlaylist(playlist);
      // ВАЖНО: Перемешиваем треки внутри плейлиста только в режиме random
      // В режиме round-robin сохраняем порядок для равномерного чередования
      if (_songIsRandom) {
        downloadedTracks.shuffle();
      }
      perPlaylistTracks[playlist.id] = downloadedTracks;
      debugPrint(
        '[ScheduleService] Added ${downloadedTracks.length} tracks from ${playlist.name}',
      );
      // Маппим трек -> имя плейлиста
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    final result = <Track>[];
    if (_songIsRandom) {
      // ВАЖНО: В режиме random тоже используем балансировку для равномерного распределения
      // Сначала равномерно чередуем треки из всех плейлистов (как в round-robin),
      // затем перемешиваем результат. Это гарантирует, что треки из разных плейлистов
      // будут играть с примерно одинаковой вероятностью, даже если один плейлист
      // имеет намного больше треков, чем другой.
      
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков (количество, которое есть во всех плейлистах)
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      debugPrint(
        '[ScheduleService] Random mode: Track counts per playlist: ${trackCounts.map((k, v) => MapEntry(k, v))}, min: $minCount',
      );

      // Сначала равномерно чередуем треки из всех плейлистов
      // Это гарантирует балансировку даже при большом дисбалансе количества треков
      final balancedTracks = <Track>[];
      for (int round = 0; round < minCount; round++) {
        // Перемешиваем порядок плейлистов в каждом раунде для большей случайности
        final shuffledIds = List<int>.from(ids)..shuffle();
        for (final id in shuffledIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            balancedTracks.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов с большим количеством
      // Они также распределяются равномерно
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // Перемешиваем список плейлистов для случайного распределения оставшихся треков
      remainingPlaylists.shuffle();

      // Распределяем оставшиеся треки
      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          balancedTracks.add(list[idx]);
          indices[id] = idx + 1;
        }
      }

      // ВАЖНО: Перемешиваем финальный результат для случайного порядка
      // но балансировка уже обеспечена равномерным распределением выше
      balancedTracks.shuffle();
      result.addAll(balancedTracks);

      debugPrint(
        '[ScheduleService] Created balanced random mega playlist with ${result.length} tracks (balanced then shuffled)',
      );
    } else {
      // Равномерное распределение: round-robin по активным плейлистам
      // ВАЖНО: Сначала равномерно чередуем треки из всех плейлистов (по 1 из каждого),
      // пока есть треки во всех плейлистах. Затем добавляем оставшиеся треки из плейлистов с большим количеством
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков (количество, которое есть во всех плейлистах)
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      debugPrint(
        '[ScheduleService] Track counts per playlist: ${trackCounts.map((k, v) => MapEntry(k, v))}, min: $minCount',
      );

      // Сначала равномерно чередуем треки из всех плейлистов
      // Это гарантирует, что из каждого плейлиста будет сыграно примерно одинаковое количество
      for (int round = 0; round < minCount; round++) {
        // ВАЖНО: В режиме round-robin НЕ перемешиваем порядок плейлистов для строгого чередования
        // Используем фиксированный порядок для равномерного распределения
        final orderedIds = List<int>.from(ids);
        for (final id in orderedIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            result.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов, где их больше минимального
      // Они также распределяются равномерно через round-robin
      var remaining = trackCounts.values.fold<int>(
        0,
        (sum, count) => sum + (count > minCount ? count - minCount : 0),
      );

      if (remaining > 0) {
        debugPrint(
          '[ScheduleService] Adding remaining $remaining tracks from playlists with more tracks',
        );

        // Создаем список плейлистов, у которых остались треки
        final remainingPlaylists = <int>[];
        for (final id in ids) {
          final remainingInPlaylist = trackCounts[id]! - minCount;
          if (remainingInPlaylist > 0) {
            for (int i = 0; i < remainingInPlaylist; i++) {
              remainingPlaylists.add(id);
            }
          }
        }
        // ВАЖНО: В режиме round-robin НЕ перемешиваем оставшиеся треки для строгого чередования
        // Оставляем их в порядке плейлистов для равномерного распределения

        // Распределяем оставшиеся треки
        for (int i = 0; i < remainingPlaylists.length; i++) {
          final id = remainingPlaylists[i];
          final list = perPlaylistTracks[id]!;
          final idx = indices[id] ?? 0;
          if (idx < list.length) {
            result.add(list[idx]);
            indices[id] = idx + 1;
          }
        }
      }

      debugPrint(
        '[ScheduleService] Created mega playlist with ${result.length} tracks using uniform distribution',
      );
    }
    _megaPlaylistTracks = result;

    debugPrint(
      '[ScheduleService] Mega playlist created with ${_megaPlaylistTracks.length} tracks',
    );
    debugPrint(
      '[ScheduleService] Active playlists: ${activePlaylists.map((p) => p.name).join(', ')}',
    );
  }

  /// Получает скачанные треки для плейлиста
  Future<List<Track>> _getDownloadedTracksForPlaylist(Playlist playlist) async {
    final downloadedTracks = <Track>[];
    debugPrint(
      '[ScheduleService] Checking downloaded tracks for playlist ${playlist.name} (${playlist.tracks.length} total tracks)',
    );

    for (final track in playlist.tracks) {
      final isDownloaded = await _cacheService.isTrackCached(track.id);
      if (isDownloaded) {
        downloadedTracks.add(track);
      }
    }

    debugPrint(
      '[ScheduleService] Total downloaded tracks for ${playlist.name}: ${downloadedTracks.length}/${playlist.tracks.length}',
    );
    return downloadedTracks;
  }

  /// Обновляет мега-плейлист (добавляет новые треки, убирает старые)
  Future<void> _updateMegaPlaylist() async {
    debugPrint(
      '[ScheduleService] ===== UPDATING MEGA PLAYLIST ===== (mode: ${_songIsRandom ? 'random' : 'round-robin'})',
    );

    // ВАЖНО: В офлайне НЕ обновляем мега-плейлист, чтобы не нарушить текущее воспроизведение
    // Мега-плейлист остается с текущими скачанными треками из кеша
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, skipping mega playlist update (preserving ${_megaPlaylistTracks.length} cached tracks)',
      );
      return;
    }

    final now = getNowSynced();
    final activePlaylists = getAllActivePlaylists(now);

    if (activePlaylists.isEmpty) {
      debugPrint(
        '[ScheduleService] No active playlists, clearing mega playlist',
      );
      _megaPlaylistTracks.clear();
      return;
    }

    // Собираем скачанные треки по плейлистам
    final perPlaylistTracks = <int, List<Track>>{}; // playlistId -> tracks
    for (final playlist in activePlaylists) {
      final downloadedTracks = await _getDownloadedTracksForPlaylist(playlist);
      // ВАЖНО: Перемешиваем треки внутри плейлиста только в режиме random
      // В режиме round-robin сохраняем порядок для строгого чередования
      if (_songIsRandom) {
        downloadedTracks.shuffle();
      }
      perPlaylistTracks[playlist.id] = downloadedTracks;
      for (final t in downloadedTracks) {
        _trackIdToPlaylistName[t.id] = playlist.name;
      }
    }

    // Формируем новый список в зависимости от режима
    final rebuilt = <Track>[];
    if (_songIsRandom) {
      // ВАЖНО: В режиме random тоже используем балансировку для равномерного распределения
      // Сначала равномерно чередуем треки из всех плейлистов (как в round-robin),
      // затем перемешиваем результат. Это гарантирует, что треки из разных плейлистов
      // будут играть с примерно одинаковой вероятностью, даже если один плейлист
      // имеет намного больше треков, чем другой.
      
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      // Сначала равномерно чередуем треки из всех плейлистов
      // Перемешиваем порядок плейлистов в каждом раунде для большей случайности
      for (int round = 0; round < minCount; round++) {
        final shuffledIds = List<int>.from(ids)..shuffle();
        for (final id in shuffledIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            rebuilt.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки из плейлистов с большим количеством
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // Перемешиваем список плейлистов для случайного распределения оставшихся треков
      remainingPlaylists.shuffle();

      // Распределяем оставшиеся треки
      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          rebuilt.add(list[idx]);
          indices[id] = idx + 1;
        }
      }

      // ВАЖНО: Перемешиваем финальный результат для случайного порядка
      // но балансировка уже обеспечена равномерным распределением выше
      rebuilt.shuffle();
    } else {
      // Равномерное распределение для обновления мега-плейлиста
      final ids = perPlaylistTracks.keys.toList();
      final indices = <int, int>{for (final id in ids) id: 0};
      final trackCounts = <int, int>{
        for (final id in ids) id: perPlaylistTracks[id]!.length,
      };

      // Находим минимальное количество треков
      final minCount = trackCounts.values.reduce((a, b) => a < b ? a : b);

      // Сначала равномерно чередуем треки из всех плейлистов
      // ВАЖНО: В режиме round-robin НЕ перемешиваем порядок плейлистов для строгого чередования
      for (int round = 0; round < minCount; round++) {
        final orderedIds = List<int>.from(ids);
        for (final id in orderedIds) {
          final list = perPlaylistTracks[id]!;
          if (round < list.length) {
            rebuilt.add(list[round]);
            indices[id] = round + 1;
          }
        }
      }

      // Затем добавляем оставшиеся треки
      final remainingPlaylists = <int>[];
      for (final id in ids) {
        final remainingInPlaylist = trackCounts[id]! - minCount;
        if (remainingInPlaylist > 0) {
          for (int i = 0; i < remainingInPlaylist; i++) {
            remainingPlaylists.add(id);
          }
        }
      }
      // ВАЖНО: В режиме round-robin НЕ перемешиваем оставшиеся треки для строгого чередования
      // Оставляем их в порядке плейлистов для равномерного распределения

      for (int i = 0; i < remainingPlaylists.length; i++) {
        final id = remainingPlaylists[i];
        final list = perPlaylistTracks[id]!;
        final idx = indices[id] ?? 0;
        if (idx < list.length) {
          rebuilt.add(list[idx]);
          indices[id] = idx + 1;
        }
      }
    }

    // ВАЖНО: Проверяем, изменились ли активные плейлисты
    // Если изменились, нужно перестроить мега-плейлист полностью, даже во время воспроизведения
    final prevActivePlaylistIds = _megaPlaylistTracks
        .map((t) => _trackIdToPlaylistName[t.id])
        .where((name) => name != null)
        .map(
          (name) => _playlists
              .where((p) => p.name == name)
              .map((p) => p.id)
              .firstOrNull,
        )
        .where((id) => id != null)
        .cast<int>()
        .toSet();

    final currentActivePlaylistIds = activePlaylists.map((p) => p.id).toSet();
    final activePlaylistsChanged = !_setsEqual(
      prevActivePlaylistIds,
      currentActivePlaylistIds,
    );

    // Если активные плейлисты изменились, перестраиваем полностью
    if (activePlaylistsChanged) {
      debugPrint(
        '[ScheduleService] Active playlists changed: previous=$prevActivePlaylistIds, current=$currentActivePlaylistIds',
      );
      debugPrint(
        '[ScheduleService] Rebuilding mega playlist completely due to schedule change',
      );

      // Полностью перестраиваем мега-плейлист
      _megaPlaylistTracks = rebuilt;

      // Обновляем треки в аудиосервисе
      if (_megaPlaylistTracks.isNotEmpty) {
        final currentTrack = _audioService.currentTrack;

        // ВАЖНО: НЕ останавливаем текущий трек, даже если он из неактивного плейлиста
        // Позволяем ему доиграть до конца, следующий трек будет из нового активного плейлиста
        if (currentTrack != null) {
          final currentTrackPlaylistName =
              _trackIdToPlaylistName[currentTrack.id];
          final isCurrentTrackFromActivePlaylist =
              currentTrackPlaylistName != null &&
              activePlaylists.any((p) => p.name == currentTrackPlaylistName);

          if (!isCurrentTrackFromActivePlaylist) {
            debugPrint(
              '[ScheduleService] Current track is from inactive playlist, but will let it finish. Next track will be from active playlist.',
            );
          }

          // Проверяем, есть ли текущий трек в новом мега-плейлисте
          final currentTrackInNewPlaylist = _megaPlaylistTracks.any(
            (t) => t.id == currentTrack.id,
          );

          if (currentTrackInNewPlaylist) {
            // Текущий трек есть в новом плейлисте - находим его индекс
            final newIndex = _megaPlaylistTracks.indexWhere(
              (t) => t.id == currentTrack.id,
            );
            if (newIndex != -1) {
              debugPrint(
                '[ScheduleService] Current track found in new mega playlist at index $newIndex',
              );
              // ВАЖНО: Используем безопасное обновление - не останавливаем воспроизведение
              // Текущий трек доиграет до конца, затем переключится на следующий из нового плейлиста
              _safeUpdateMegaPlaylist(_megaPlaylistTracks);
              // ВАЖНО: Не меняем текущий индекс сейчас - текущий трек доиграет до конца
              // После завершения трека метод next() автоматически переключится на следующий трек
              // из нового плейлиста (newIndex + 1)
            } else {
              // Текущий трек не найден в новом плейлисте - обновляем треки
              // Следующий трек будет первым из нового активного плейлиста
              debugPrint(
                '[ScheduleService] Current track not found in new mega playlist, next track will be first from active playlist',
              );
              _safeUpdateMegaPlaylist(_megaPlaylistTracks);
              // Устанавливаем индекс на -1 (последний трек), чтобы следующий был первым (0) из нового плейлиста
              // Это гарантирует, что при завершении текущего трека next() переключится на первый трек нового плейлиста
              _audioService.setCurrentTrackIndexForNext(
                _megaPlaylistTracks.length - 1,
              );
            }
          } else {
            // Текущего трека нет в новом плейлисте - обновляем треки
            // ВАЖНО: Текущий трек будет сохранен в AudioService как временный трек
            // Следующий трек будет первым из нового активного плейлиста
            debugPrint(
              '[ScheduleService] Current track not in new mega playlist, will be preserved as temporary. Next track will be first from active playlist.',
            );
            _safeUpdateMegaPlaylist(_megaPlaylistTracks);
            // ВАЖНО: НЕ устанавливаем индекс здесь - AudioService сам сохранит текущий трек
            // и установит индекс на 0 (временный трек), после завершения переключится на новый плейлист
          }
        } else {
          // Нет текущего трека - просто обновляем треки
          _safeUpdateMegaPlaylist(_megaPlaylistTracks);
        }

        debugPrint(
          '[ScheduleService] Updated AudioService with rebuilt mega playlist (${_megaPlaylistTracks.length} tracks). Current track will finish, then switch to new active playlist.',
        );
      }

      // ВАЖНО: Начинаем скачивание для новых активных плейлистов
      // чтобы их треки были доступны для воспроизведения
      final newActivePlaylistIds = currentActivePlaylistIds.difference(prevActivePlaylistIds);
      if (newActivePlaylistIds.isNotEmpty) {
        debugPrint(
          '[ScheduleService] New active playlists detected in mega playlist update: $newActivePlaylistIds, starting download',
        );
        
        for (final playlistId in newActivePlaylistIds) {
          final newPlaylist = activePlaylists.firstWhere(
            (p) => p.id == playlistId,
            orElse: () => Playlist(
              id: -1,
              name: '',
              startTime: '',
              endTime: '',
              days: [],
              startDate: '',
              endDate: '',
              tracks: [],
            ),
          );
          
          if (newPlaylist.id != -1) {
            debugPrint(
              '[ScheduleService] Starting download for newly activated playlist: ${newPlaylist.name}',
            );
            // Начинаем скачивание в фоне, не блокируя основной поток
            _preloadPlaylistFirstTracksForAll(newPlaylist).catchError((e) {
              debugPrint(
                '[ScheduleService] Error starting download for ${newPlaylist.name}: $e',
              );
            });
          }
        }
      }

      notifyListeners();
      return;
    }

    // Если активные плейлисты не изменились, используем безопасное обновление
    final prevIds = _megaPlaylistTracks.map((t) => t.id).toSet();
    final newIds = rebuilt.map((t) => t.id).toSet();
    final addedIds = newIds.difference(prevIds);
    final removedIds = prevIds.difference(newIds);

    if (_audioService.playing) {
      // Во время воспроизведения: удаляем треки из неактивных плейлистов и добавляем новые
      if (removedIds.isNotEmpty || addedIds.isNotEmpty) {
        // Удаляем треки из неактивных плейлистов
        _megaPlaylistTracks.removeWhere((t) => removedIds.contains(t.id));

        // ВАЖНО: Если добавляются новые треки, проверяем, не является ли это новым активным плейлистом
        // Если да, перестраиваем мега-плейлист полностью с балансировкой, чтобы новый плейлист
        // сразу попал в воспроизведение
        if (addedIds.isNotEmpty) {
          // Определяем, из каких плейлистов новые треки
          final newTracks = <Track>[];
          for (final t in rebuilt) {
            if (addedIds.contains(t.id)) newTracks.add(t);
          }

          // Проверяем, есть ли треки из нового плейлиста (которого еще нет в текущем мега-плейлисте)
          final currentPlaylistIds = _megaPlaylistTracks
              .map((t) => _trackIdToPlaylistName[t.id])
              .where((name) => name != null)
              .map(
                (name) => _playlists
                    .where((p) => p.name == name)
                    .map((p) => p.id)
                    .firstOrNull,
              )
              .where((id) => id != null)
              .cast<int>()
              .toSet();

          final newPlaylistIds = <int>{};
          for (final track in newTracks) {
            final playlistName = _trackIdToPlaylistName[track.id];
            if (playlistName != null) {
              final playlist = _playlists.firstWhere(
                (p) => p.name == playlistName,
                orElse: () => Playlist(
                  id: -1,
                  name: '',
                  startTime: '',
                  endTime: '',
                  days: [],
                  startDate: '',
                  endDate: '',
                  tracks: [],
                ),
              );
              if (playlist.id != -1 &&
                  !currentPlaylistIds.contains(playlist.id)) {
                newPlaylistIds.add(playlist.id);
              }
            }
          }

          // Если это новый активный плейлист, перестраиваем мега-плейлист полностью
          // чтобы его треки сразу попали в балансированное распределение
          if (newPlaylistIds.isNotEmpty) {
            debugPrint(
              '[ScheduleService] New active playlist(s) detected: $newPlaylistIds. Rebuilding mega playlist with balance to prioritize new playlists.',
            );

            // Полностью перестраиваем мега-плейлист с балансировкой
            _megaPlaylistTracks = List<Track>.from(rebuilt);
            _safeUpdateMegaPlaylist(_megaPlaylistTracks);

            debugPrint(
              '[ScheduleService] Mega playlist rebuilt with balance: ${_megaPlaylistTracks.length} tracks. New playlists will be included in balanced distribution.',
            );
          } else {
            // Это просто новые треки из существующего плейлиста - добавляем их
            _megaPlaylistTracks.addAll(newTracks);
            _safeUpdateMegaPlaylist(_megaPlaylistTracks);

            debugPrint(
              '[ScheduleService] Mega playlist updated: added ${newTracks.length} new tracks from existing playlist(s).',
            );
          }
        } else {
          // Только удаление треков - просто обновляем
          _safeUpdateMegaPlaylist(_megaPlaylistTracks);

          debugPrint(
            '[ScheduleService] Mega playlist updated: removed ${removedIds.length} tracks.',
          );
        }
      } else {
        // ВАЖНО: Даже если ID треков не изменились, нужно проверить количество скачанных треков
        // Если количество увеличилось, значит появились новые скачанные треки
        // Нужно обновить мега-плейлист, чтобы новые треки были доступны
        final rebuiltCount = rebuilt.length;
        final currentCount = _megaPlaylistTracks.length;

        if (rebuiltCount > currentCount) {
          // Количество треков увеличилось - обновляем мега-плейлист
          _megaPlaylistTracks = List<Track>.from(rebuilt);
          _safeUpdateMegaPlaylist(_megaPlaylistTracks);
          debugPrint(
            '[ScheduleService] Mega playlist updated: new tracks downloaded (${currentCount} -> ${rebuiltCount} tracks)',
          );
        } else {
          // Проверяем, появились ли localPath у существующих треков
          final rebuiltIds = rebuilt.map((t) => t.id).toSet();
          final currentIds = _megaPlaylistTracks.map((t) => t.id).toSet();

          // Если списки треков совпадают по ID, но могут отличаться по localPath,
          // обновляем мега-плейлист, чтобы получить актуальные localPath
          if (rebuiltIds.length == currentIds.length &&
              rebuiltIds.difference(currentIds).isEmpty) {
            // Проверяем, есть ли изменения в localPath
            bool hasLocalPathChanges = false;
            for (
              int i = 0;
              i < rebuilt.length && i < _megaPlaylistTracks.length;
              i++
            ) {
              final rebuiltTrack = rebuilt[i];
              final currentTrack = _megaPlaylistTracks[i];
              if (rebuiltTrack.localPath != currentTrack.localPath) {
                hasLocalPathChanges = true;
                break;
              }
            }

            if (hasLocalPathChanges) {
              // ID совпадают, но нужно обновить треки (появились localPath)
              _megaPlaylistTracks = List<Track>.from(rebuilt);
              _safeUpdateMegaPlaylist(_megaPlaylistTracks);
              debugPrint(
                '[ScheduleService] Mega playlist updated with new local paths (IDs unchanged, but tracks may have local paths now)',
              );
            } else {
              debugPrint(
                '[ScheduleService] Mega playlist unchanged during playback (no changes)',
              );
            }
          } else {
            debugPrint(
              '[ScheduleService] Mega playlist unchanged during playback (no changes)',
            );
          }
        }
      }
      return;
    }

    // Если не играет — можно перестроить полностью
    if (rebuilt.length != _megaPlaylistTracks.length ||
        !_tracksListsEqual(rebuilt, _megaPlaylistTracks)) {
      _megaPlaylistTracks = rebuilt;
      debugPrint(
        '[ScheduleService] Mega playlist rebuilt (idle) with ${_megaPlaylistTracks.length} tracks',
      );
      if (addedIds.isNotEmpty) {
        for (final id in addedIds) {
          final addedTrack = _megaPlaylistTracks.firstWhere(
            (t) => t.id == id,
            orElse: () => Track(
              id: id,
              title: 'Unknown',
              artist: '',
              url: '',
              duration: 0,
            ),
          );
          final fromPlaylist = _trackIdToPlaylistName[id] ?? 'Unknown playlist';
          debugPrint(
            '[ScheduleService] Mega playlist +1: "${addedTrack.title}" from "$fromPlaylist" (total: ${_megaPlaylistTracks.length})',
          );
        }
      }
      if (_megaPlaylistTracks.isNotEmpty) {
        _safeUpdateMegaPlaylist(_megaPlaylistTracks);
        debugPrint(
          '[ScheduleService] Updated AudioService with new mega playlist tracks (idle)',
        );
      }
    } else {
      debugPrint(
        '[ScheduleService] Mega playlist unchanged (idle), no update needed',
      );
    }

    // ВАЖНО: Уведомляем UI об обновлении мега-плейлиста
    // чтобы кнопка черного списка обновилась при изменении количества треков
    notifyListeners();
  }

  /// Сравнивает два списка треков
  bool _tracksListsEqual(List<Track> list1, List<Track> list2) {
    if (list1.length != list2.length) return false;

    final ids1 = list1.map((t) => t.id).toSet();
    final ids2 = list2.map((t) => t.id).toSet();

    return ids1.containsAll(ids2) && ids2.containsAll(ids1);
  }

  /// Сравнивает два набора для равенства
  bool _setsEqual<T>(Set<T> set1, Set<T> set2) {
    if (set1.length != set2.length) return false;
    return set1.containsAll(set2) && set2.containsAll(set1);
  }

  /// Запускает периодическое обновление мега-плейлиста
  void _startMegaPlaylistUpdateTimer() {
    _megaPlaylistUpdateTimer?.cancel();
    _megaPlaylistUpdateTimer = Timer.periodic(_megaPlaylistUpdateInterval, (_) {
      // ВАЖНО: Проверяем интернет перед обновлением мега-плейлиста
      // В офлайне не обновляем, чтобы не нарушить текущее воспроизведение
      if (_isOnline) {
        _updateMegaPlaylist();
      } else {
        debugPrint(
          '[ScheduleService] Skipping periodic mega playlist update (offline mode, preserving ${_megaPlaylistTracks.length} cached tracks)',
        );
      }
    });
    debugPrint(
      '[ScheduleService] Started mega playlist update timer (${_megaPlaylistUpdateInterval.inMinutes} min)',
    );
  }

  /// Останавливает таймер обновления мега-плейлиста
  void _stopMegaPlaylistUpdateTimer() {
    _megaPlaylistUpdateTimer?.cancel();
    _megaPlaylistUpdateTimer = null;
    debugPrint('[ScheduleService] Stopped mega playlist update timer');
  }

  Duration? _serverTimeDelta;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  ScheduleService() {
    // Подключаем callback для уведомления о начале воспроизведения трека
    _audioService.onTrackStarted = onTrackStarted;

    // Подключаем callback для завершения трека: подгружаем треки и обновляем мега-плейлист
    _audioService.onTrackCompleted = () async {
      debugPrint(
        '[ScheduleService] Track completed - downloading next tracks and updating playlist',
      );

      // ВАЖНО: После завершения трека скачиваем 2 трека и обновляем мега-плейлист
      // Это нужно делать после завершения, чтобы не переключать треки на середине
      try {
        // ВАЖНО: Сначала проверяем, изменились ли активные плейлисты по времени
        // Это нужно для случаев, когда плейлист закончился по расписанию
        final now = getNowSynced();
        final activePlaylists = getAllActivePlaylists(now);
        final currentActiveIds = activePlaylists.map((p) => p.id).toSet();

        // Получаем ID плейлистов из треков в текущем мега-плейлисте
        final previousActiveIds = _trackIdToPlaylistName.values
            .toSet()
            .map((name) {
              return _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .firstOrNull;
            })
            .where((id) => id != null)
            .cast<int>()
            .toSet();

        // Также добавляем текущий активный плейлист, если он есть
        if (_currentActivePlaylist != null) {
          previousActiveIds.add(_currentActivePlaylist!.id);
        }

        // Проверяем, изменились ли активные плейлисты
        final activePlaylistsChanged =
            !_setsEqual(currentActiveIds, previousActiveIds) ||
            (activePlaylists.isNotEmpty && _megaPlaylistTracks.isEmpty) ||
            (activePlaylists.isEmpty && _megaPlaylistTracks.isNotEmpty);

        if (activePlaylistsChanged) {
          debugPrint(
            '[ScheduleService] Active playlists changed on track completion: previous=$previousActiveIds, current=$currentActiveIds',
          );
          // Обновляем текущий активный плейлист
          if (activePlaylists.isNotEmpty) {
            _currentActivePlaylist = activePlaylists.first;
            _audioService.updateActivePlaylists(activePlaylists);
          } else {
            // ВАЖНО: Если нет активных плейлистов, останавливаем воспроизведение
            debugPrint(
              '[ScheduleService] No active playlists after track completion, stopping playback',
            );
            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);
            _audioService.clearAllTracks();
            await _audioService.stop();
            notifyListeners();
            return;
          }
        }

        // ВАЖНО: Проверяем, есть ли активные плейлисты после обновления
        // Если нет - останавливаем воспроизведение
        if (activePlaylists.isEmpty) {
          debugPrint(
            '[ScheduleService] No active playlists after track completion, stopping playback',
          );
          _currentActivePlaylist = null;
          _megaPlaylistTracks.clear();
          _audioService.updateActivePlaylists([]);
          _audioService.clearAllTracks();
          await _audioService.stop();
          notifyListeners();
          return;
        }

        // Получаем текущий трек для определения плейлиста
        final currentTrack = _audioService.currentTrack;
        if (currentTrack != null) {
          // Находим плейлист для текущего трека
          final playlistName = _trackIdToPlaylistName[currentTrack.id];
          if (playlistName != null) {
            final playlist = _playlists.firstWhere(
              (p) => p.name == playlistName,
              orElse: () =>
                  _currentActivePlaylist ??
                  Playlist(
                    id: -1,
                    name: '',
                    startTime: '',
                    endTime: '',
                    days: [],
                    startDate: '',
                    endDate: '',
                    tracks: [],
                  ),
            );

            if (playlist.id != -1) {
              debugPrint(
                '[ScheduleService] Triggering track download after completion for ${playlist.name}',
              );
              // Запускаем подгрузку треков после завершения
              await onTrackStarted(currentTrack.id);
            }
          }
        }

        // Обновляем мега-плейлист после завершения трека
        // Это обновит мега-плейлист на основе текущих активных плейлистов
        await _updateMegaPlaylist();
        await _audioService.refreshDownloadedTracks();

        // ВАЖНО: Применяем pending обновление мега-плейлиста после завершения трека
        // Это безопасный момент для применения обновлений без пауз
        if (_pendingMegaPlaylistTracks != null &&
            _pendingMegaPlaylistTracks!.isNotEmpty) {
          debugPrint(
            '[ScheduleService] Applying pending mega playlist update after track completion (${_pendingMegaPlaylistTracks!.length} tracks)',
          );
          _audioService.setShuffledTracks(_pendingMegaPlaylistTracks!);
          _pendingMegaPlaylistTracks = null;
        }

        debugPrint(
          '[ScheduleService] Mega playlist updated after track completion',
        );
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error downloading tracks after completion: $e',
        );
      }
    };

    // Подписываемся на изменения состояния плеера, чтобы отлавливать паузы/возобновления
    try {
      _playerStateSubscription = _audioService.playerStateStream.cast<ja.PlayerState>().listen((playerState) {
        try {
          final isPlaying = playerState.playing;

          // Переход: paused -> playing (resume)
          if (!_wasPlaying && isPlaying) {
            debugPrint('[ScheduleService] Detected resume from pause');
            // Сбрасываем дедупликацию, чтобы принудительно отправить текущий трек
            _lastSentCurrentSongId = null;
            final curr = _audioService.currentTrack;
            if (curr != null && _authCode != null) {
              // Сначала уведомим сервер, что канал активен, затем отправим текущий трек
              try {
                debugPrint('[ScheduleService] Sending channel status=active on resume');
                _apiService.sendChannelStatus('active', _authCode!).catchError((e) {
                  debugPrint('[ScheduleService] Error sending channel status on resume: $e');
                });
              } catch (e) {
                debugPrint('[ScheduleService] Exception while sending channel status on resume: $e');
              }

              debugPrint('[ScheduleService] Sending current song on resume id=${curr.id}');
              _apiService.sendCurrentSong(curr.id, _authCode!).catchError((e) {
                debugPrint('[ScheduleService] Error sending current_song on resume: $e');
              });
              _lastSentCurrentSongId = curr.id;
            }
          }

          // Переход: playing -> paused
          if (_wasPlaying && !isPlaying) {
            debugPrint('[ScheduleService] Detected pause - clearing lastSentCurrentSongId to allow resend on resume');
            _lastSentCurrentSongId = null;
            // Сообщаем серверу, что канал неактивен
            try {
              if (_authCode != null) {
                debugPrint('[ScheduleService] Sending channel status=inactive on pause');
                _apiService.sendChannelStatus('inactive', _authCode!).catchError((e) {
                  debugPrint('[ScheduleService] Error sending channel status on pause: $e');
                });
              }
            } catch (e) {
              debugPrint('[ScheduleService] Exception while sending channel status on pause: $e');
            }
          }

          _wasPlaying = isPlaying;
        } catch (e) {
          debugPrint('[ScheduleService] Error in playerState listener: $e');
        }
      });
    } catch (e) {
      debugPrint('[ScheduleService] Failed to subscribe to playerStateStream: $e');
    }

    // Подключаем callback для смены трека: сразу обновляем UI
    _audioService.onTrackSwitched = () {
      debugPrint('[ScheduleService] Track switched - updating UI immediately');
      // Синхронизируем индекс трека с реально играющим
      _audioService.syncCurrentTrackWithPlayer();
      // Сразу обновляем UI, чтобы инфо о треке обновилось немедленно
      notifyListeners();
      // При естественном переключении также инициируем отправку current_song.
      // Используем _sendCurrentSongWhenPlaying чтобы дождаться реального начала проигрывания
      try {
        final curr = _audioService.currentTrack;
        if (curr != null) {
          // Гарантируем, что сервер знает, что канал активен
          try {
            if (_authCode != null) {
              debugPrint('[ScheduleService] Sending channel status=active on natural track switch');
              _apiService.sendChannelStatus('active', _authCode!).catchError((e) {
                debugPrint('[ScheduleService] Error sending channel status on track switch: $e');
              });
            }
          } catch (e) {
            debugPrint('[ScheduleService] Exception sending channel status on track switch: $e');
          }

          _sendCurrentSongWhenPlaying(curr.id);
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error scheduling send on track switch: $e');
      }
    };

    // Подключаем callback для уведомления о смене плейлиста
    _audioService.onPlaylistChanged = () {
      debugPrint(
        '[ScheduleService] Playlist changed, updating current active playlist',
      );
      // Обновляем текущий активный плейлист из AudioService
      _currentActivePlaylist = _audioService.currentPlaylist;
      notifyListeners();
    };

    // Подключаем callback для уведомления о готовности плейлиста
    _audioService.onPlaylistReady = () {
      debugPrint('[ScheduleService] Playlist ready, updating readiness status');

      // Помечаем текущий активный плейлист как готовый к воспроизведению
      if (_currentActivePlaylist != null) {
        _playlistReadyToPlay[_currentActivePlaylist!.id] = true;
        debugPrint(
          '[ScheduleService] Marked playlist ${_currentActivePlaylist!.name} as ready',
        );
      }

      // ВАЖНО: Если текущий плейлист в AudioService - это мега-плейлист (ID = -1),
      // помечаем его как готовый тоже
      final audioPlaylist = _audioService.currentPlaylist;
      if (audioPlaylist != null && audioPlaylist.id == -1) {
        _playlistReadyToPlay[-1] = true;
        debugPrint('[ScheduleService] Marked mega playlist (ID: -1) as ready');
      }

      notifyListeners();
    };

    // Подключаем callback для переключения на следующий плейлист
    _audioService.onSwitchToNextPlaylist = () async {
      debugPrint('[ScheduleService] ===== SWITCHING TO NEXT PLAYLIST =====');
      debugPrint(
        '[ScheduleService] Current active playlist: ${_currentActivePlaylist?.name ?? "None"}',
      );

      // ВАЖНО: Добавляем небольшую задержку для стабильности переключения
      await Future.delayed(const Duration(milliseconds: 100));

      // Если это предварительная подготовка, вызываем подготовку
      if (_audioService.isPreparingNextPlaylist) {
        debugPrint(
          '[ScheduleService] This is a preparation request, preparing next playlist...',
        );
        await _prepareNextPlaylist();
      } else {
        // Обычное переключение
        await _switchToNextActivePlaylist();
      }
    };

    // Подключаем callback для удаления трека из мега-плейлиста
    _audioService.onRemoveTrackFromMegaPlaylist = (int trackId) {
      removeTrackFromMegaPlaylist(trackId);
    };

    // Передаем сервисы в AudioPlayerService
    _audioService.setCacheService(_cacheService);
    _audioService.setApiService(_apiService);
    debugPrint(
      '[ScheduleService] ApiService and CacheService set in AudioPlayerService',
    );
    // AuthCode будет установлен позже в initialize()

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      final wasOnline = _isOnline;
      _isOnline = !results.contains(ConnectivityResult.none);

      if (_isOnline && !wasOnline) {
        // Интернет появился
        debugPrint('[ScheduleService] Internet connection restored');
        _notificationController.add('internet_restored');

        // ВАЖНО: Сбрасываем флаг паузы скачивания при восстановлении интернета
        _isDownloadPaused = false;
        debugPrint(
          '[ScheduleService] Reset download pause flag after internet restore',
        );

        // ВАЖНО: Выполняем обновления в фоне, чтобы не блокировать воспроизведение
        // Используем unawaited для асинхронных операций
        Future.microtask(() async {
          try {
            // Если была загрузка когда отключился интернет, возобновляем
            if (_wasDownloadingWhenOffline) {
              _wasDownloadingWhenOffline = false;
              final now = getNowSynced();
              final activePlaylist = _playlists
                  .where((playlist) => playlist.isActiveAt(now))
                  .firstOrNull;
              if (activePlaylist != null &&
                  !isPlaylistReadyToPlay(activePlaylist.id)) {
                // Запускаем загрузку в фоне, не блокируя воспроизведение
                startProgressiveDownload(activePlaylist).catchError((e) {
                  debugPrint(
                    '[ScheduleService] Error resuming download after internet restore: $e',
                  );
                });
              }
            }

            // Обновляем мега-плейлист в фоне, если нужно
            // Но не блокируем текущее воспроизведение
            if (_audioService.playing || _audioService.currentTrack != null) {
              // Плеер играет - обновляем мега-плейлист в фоне без прерывания
              // ВАЖНО: После обновления мега-плейлиста синхронизируем текущий индекс трека
              _updateMegaPlaylist()
                  .then((_) {
                    // Синхронизируем индекс трека после обновления мега-плейлиста
                    // чтобы гарантировать корректное переключение на следующий трек
                    _audioService.syncCurrentTrackWithPlayer();
                    debugPrint(
                      '[ScheduleService] Synced track index after mega playlist update',
                    );
                  })
                  .catchError((e) {
                    debugPrint(
                      '[ScheduleService] Error updating mega playlist after internet restore: $e',
                    );
                  });
            }
          } catch (e) {
            debugPrint('[ScheduleService] Error handling internet restore: $e');
          }
        });
      } else if (!_isOnline && wasOnline) {
        // Интернет пропал
        debugPrint('[ScheduleService] Internet connection lost');

        // Запоминаем, была ли загрузка
        _wasDownloadingWhenOffline = _isDownloading;

        // Приостанавливаем загрузку
        if (_isDownloading) {
          pauseDownload();
        }

        // ВАЖНО: Мега-плейлист НЕ изменяется при отключении интернета
        // Он остается с текущими треками из кеша, чтобы плеер мог продолжать играть
        // В офлайне плеер будет использовать только скачанные треки из мега-плейлиста
        debugPrint(
          '[ScheduleService] Mega playlist preserved (${_megaPlaylistTracks.length} tracks) - will continue playing from cache in offline mode',
        );

        // ВАЖНО: В офлайне обновляем список треков в аудиосервисе, чтобы он содержал
        // только скачанные треки из мега-плейлиста (без попыток скачать новые)
        if (_megaPlaylistTracks.isNotEmpty) {
          debugPrint(
            '[ScheduleService] Updating audio service with offline mega playlist (${_megaPlaylistTracks.length} cached tracks)',
          );
          // Обновляем список треков, сохраняя временные треки из кеша
          // ВАЖНО: Делаем это даже если плеер не играет, чтобы треки были доступны для переключения
          _audioService.setShuffledTracks(_megaPlaylistTracks);
          debugPrint(
            '[ScheduleService] Audio service updated with ${_megaPlaylistTracks.length} cached tracks for offline playback',
          );
        } else {
          debugPrint(
            '[ScheduleService] WARNING: Mega playlist is empty in offline mode, no tracks available',
          );
        }

        _notificationController.add('internet_lost');
      }
    });
  }

  /// Установка CommercialService для интеграции рекламы
  void setCommercialService(CommercialService commercialService) {
    _commercialService = commercialService;
    debugPrint('[ScheduleService] CommercialService установлен');

    // ВАЖНО: Передаем функцию получения синхронизированного времени (NTP)
    // чтобы реклама использовала правильное время вместо локального времени телефона
    _commercialService?.getNowSynced = getNowSynced;
    debugPrint(
      '[ScheduleService] getNowSynced callback установлен для CommercialService',
    );

    // Настраиваем callback для воспроизведения рекламы
    _commercialService
        ?.onCommercialShouldPlay = (commercialTracks, commercialName) async {
      debugPrint(
        '[ScheduleService] Получен запрос на воспроизведение рекламы: $commercialName (${commercialTracks.length} треков)',
      );
      await _playCommercial(commercialTracks, commercialName);
    };

    // Настраиваем callback для обработки ошибок авторизации
    _commercialService?.onUnauthorized = () {
      debugPrint(
        '[ScheduleService] Unauthorized access detected in CommercialService - triggering logout',
      );
      _notificationController.add('unauthorized');
    };

    debugPrint('[ScheduleService] Callbacks для рекламы настроены успешно');
  }

  /// Инициализация рекламы после готовности плеера
  Future<void> initializeCommercialsIfReady() async {
    debugPrint('[ScheduleService] initializeCommercialsIfReady() called');
    if (_commercialsInitialized) {
      debugPrint('[ScheduleService] Commercials already initialized, skip');
      return;
    }
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, cannot init commercials');
      return;
    }
    if (_commercialService == null) {
      debugPrint('[ScheduleService] CommercialService is null, not wired');
      return;
    }

    // Проверяем, есть ли хотя бы один плейлист с 2+ скачанными треками
    bool hasReadyPlaylist = false;
    for (final playlist in _playlists) {
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= 2) {
        hasReadyPlaylist = true;
        break;
      }
    }

    debugPrint('[ScheduleService] hasReadyPlaylist: $hasReadyPlaylist');
    if (hasReadyPlaylist) {
      debugPrint(
        '[ScheduleService] Player is ready, initializing commercials...',
      );
      try {
        await _commercialService!.initialize(_authCode!);
        _commercialsInitialized = true;
        debugPrint('[ScheduleService] Commercials initialized successfully');

        // Запускаем таймер проверки рекламы только после готовности плеера
        _commercialService!.startTimer();
        debugPrint('[ScheduleService] Commercial timer started');
      } catch (e) {
        debugPrint('[ScheduleService] Error initializing commercials: $e');
      }
    }
  }

  /// Воспроизведение рекламы
  Future<void> _playCommercial(
    List<CommercialTrack> commercialTracks,
    String commercialName,
  ) async {
    debugPrint(
      '[ScheduleService] Воспроизведение рекламы: $commercialName (${commercialTracks.length} треков)',
    );

    try {
      // Передаем рекламу в AudioService для воспроизведения
      await _audioService.playCommercials(commercialTracks, commercialName);
      debugPrint('[ScheduleService] Реклама успешно воспроизведена');
    } catch (e) {
      debugPrint('[ScheduleService] Ошибка воспроизведения рекламы: $e');
    }
  }

  // Геттеры
  List<Playlist> get playlists => _playlists;
  Playlist? get currentActivePlaylist => _currentActivePlaylist;
  AudioPlayerService get audioService => _audioService;
  CacheService get cacheService => _cacheService;
  ApiService get apiService =>
      _apiService; // Для настройки callback onUnauthorized

  // Инициализация с кодом авторизации
  Future<bool> initialize(
    String authCode, {
    bool checkAuth = true,
    VoidCallback? onPlaylistsLoaded,
  }) async {
    _isDisposed = false;
    _authCode = authCode;
    _checkAuth = checkAuth;

    // ВАЖНО: Контроллеры не закрываются в logout, только в dispose()
    // Это позволяет использовать их после повторной инициализации

    // Передаем authCode в AudioService для отправки текущих треков
    _audioService.setAuthCode(authCode);
    debugPrint(
      '[ScheduleService] AuthCode set in AudioPlayerService: ${authCode.substring(0, 3)}***',
    );

    // Сбрасываем флаги загрузки
    _isDownloading = false;
    _isDownloadPaused = false;

    // Очищаем старые плейлисты при смене аккаунта
    _playlists.clear();
    _currentActivePlaylist = null;
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();

    // Очищаем кэш в базе данных для нового аккаунта В ФОНЕ (не блокируем инициализацию)
    _cacheService
        .clearPlaylistsCache()
        .then((_) {
          debugPrint(
            '[ScheduleService] Cleared cached playlists from database',
          );
        })
        .catchError((e) {
          debugPrint('[ScheduleService] Error clearing cache: $e');
        });

    debugPrint(
      '[ScheduleService] Cleared old playlists and data for new account',
    );

    try {
      // Загружаем плейлисты из API
      await _loadPlaylistsFromApi();

      // ВАЖНО: Уведомляем о загрузке плейлистов СРАЗУ (для скрытия splash screen)
      // до всех других операций, которые могут занять время
      onPlaylistsLoaded?.call();
      debugPrint(
        '[ScheduleService] Playlists loaded, callback executed for splash screen',
      );

      // Запускаем таймеры (быстрая операция)
      _startScheduleTimer();
      _startSyncTimer();
      _startPlaylistCheckTimer();

      // Загружаем настройки воспроизведения (song_is_random) и сразу применяем
      if (_authCode != null) {
        try {
          final setting = await _apiService.getSongIsRandomSetting(_authCode!);
          if (setting != null) {
            await _applySongRandomSetting(
              setting,
              source: 'initialize',
            );
          } else {
            debugPrint(
              '[ScheduleService] song_is_random not provided, using default: $_songIsRandom',
            );
          }
        } catch (e) {
          debugPrint('[ScheduleService] Error loading song_is_random: $e');
        }
      }

      // Создаем мега-плейлист БЕЗ предзагрузки (для быстрого старта UI)
      // Выполняем в фоне, не блокируем инициализацию
      _createMegaPlaylist()
          .then((_) {
            _startMegaPlaylistUpdateTimer();
            debugPrint('[ScheduleService] Mega playlist created in background');
          })
          .catchError((e) {
            debugPrint('[ScheduleService] Error creating mega playlist: $e');
          });

      // ВАЖНО: Предзагрузка треков выполняется В ФОНЕ после возврата из initialize()
      // чтобы не блокировать splash screen
      debugPrint(
        '[ScheduleService] Starting background preload of first 2 tracks per playlist...',
      );
      preloadAllPlaylists()
          .then((_) {
            debugPrint('[ScheduleService] Background preload completed');
            // После завершения предзагрузки обновляем мега-плейлист
            _createMegaPlaylist().then((_) {
              // ВАЖНО: НЕ обновляем треки через setShuffledTracks в фоне после инициализации,
              // так как плейлист уже установлен в AppProvider через setPlaylist
              // Треки будут обновлены автоматически через refreshDownloadedTracks когда нужно
              debugPrint(
                '[ScheduleService] Background preload completed, mega playlist has ${_megaPlaylistTracks.length} tracks (will be updated via refreshDownloadedTracks if needed)',
              );
            });
          })
          .catchError((e) {
            debugPrint('[ScheduleService] Error in background preload: $e');
          });

      // ВАЖНО: НЕ вызываем setShuffledTracks здесь, так как плейлист будет установлен
      // позже через AppProvider.setPlaylist, который уже содержит треки из мега-плейлиста
      // Если мега-плейлист создан, он будет использован в AppProvider
      if (_megaPlaylistTracks.isNotEmpty) {
        debugPrint(
          '[ScheduleService] Initial mega playlist created with ${_megaPlaylistTracks.length} tracks (will be set via AppProvider.setPlaylist)',
        );
      }

      // НЕ переключаем плейлист автоматически при инициализации
      // Это будет сделано позже через AppProvider
      _isInitializing = true;
      debugPrint('[ScheduleService] Initialization completed');

      return true;
    } catch (e) {
      // Проверяем, является ли ошибка связанной с неверным кодом
      debugPrint('[ScheduleService] Ошибка в initialize: $e');
      debugPrint('[ScheduleService] Тип ошибки: ${e.runtimeType}');

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа')) {
        // Передаем ошибку вверх для правильной обработки
        debugPrint('[ScheduleService] Передаем ошибку неверного кода вверх');
        rethrow;
      }

      // Для других ошибок (сеть, сервер) пробуем загрузить из кэша
      debugPrint('[ScheduleService] Пробуем загрузить из кэша');
      try {
        await _loadPlaylistsFromCache();
        _startScheduleTimer();
        return _playlists.isNotEmpty;
      } catch (cacheError) {
        // Если и кэш не работает, передаем оригинальную ошибку
        debugPrint('[ScheduleService] Ошибка кэша: $cacheError');
        rethrow;
      }
    }
  }

  // Загрузка плейлистов из API
  Future<void> _loadPlaylistsFromApi() async {
    if (_authCode == null) return;

    try {
      debugPrint(
        '[ScheduleService] ===== LOAD PLAYLISTS FROM API STARTED =====',
      );
      debugPrint('[ScheduleService] Calling API to get playlists...');
      debugPrint(
        '[ScheduleService] Auth code: ${_authCode!.substring(0, 3)}***',
      );
      debugPrint('[ScheduleService] Check auth: $_checkAuth');

      final startTime = DateTime.now();
      _playlists = await _apiService.getPlaylists(
        _authCode!,
        checkAuth: _checkAuth,
      );
      final duration = DateTime.now().difference(startTime);

      debugPrint(
        '[ScheduleService] API returned ${_playlists.length} playlists in ${duration.inMilliseconds}ms',
      );

      // Логируем детали каждого плейлиста
      for (int i = 0; i < _playlists.length; i++) {
        final playlist = _playlists[i];
        debugPrint(
          '[ScheduleService] Playlist $i: ${playlist.name} (ID: ${playlist.id})',
        );
        debugPrint('[ScheduleService] - Tracks: ${playlist.tracks.length}');
        debugPrint(
          '[ScheduleService] - Schedule: ${playlist.startTime} - ${playlist.endTime}',
        );
      }

      debugPrint('[ScheduleService] Caching playlists...');
      await _cacheService.cachePlaylists(_playlists);
      debugPrint('[ScheduleService] Playlists cached successfully');
      debugPrint(
        '[ScheduleService] ===== LOAD PLAYLISTS FROM API COMPLETED =====',
      );

      // В онлайн режиме не проверяем кеш - прогрессивная загрузка начнется автоматически
      debugPrint(
        '[ScheduleService] Online mode - skipping cache check for all playlists',
      );

      debugPrint(
        '[ScheduleService] Loaded ${_playlists.length} playlists from API',
      );

      // После загрузки плейлистов проверяем активный плейлист
      final now = getNowSynced();
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        debugPrint(
          '[ScheduleService] Found active playlist after API load: ${activePlaylist.name}',
        );

        // Устанавливаем активный плейлист
        _currentActivePlaylist = activePlaylist;

        // Обновляем список активных плейлистов в AudioPlayerService
        _audioService.updateActivePlaylists([activePlaylist]);

        // Проверяем готовность и запускаем загрузку если нужно
        await _checkPlaylistReadiness(activePlaylist);

        // Уведомляем UI об обновлении
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error loading playlists from API: $e');
      // Пробрасываем ошибку вверх для обработки в AppProvider
      rethrow;
    }
  }

  // Загрузка плейлистов из кэша
  Future<void> _loadPlaylistsFromCache() async {
    debugPrint('[ScheduleService] Loading playlists from cache...');
    _playlists = await _cacheService.getCachedPlaylists();
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache',
    );
  }

  /// Запуск таймера проверки плейлистов каждые 1 минуту
  void _startPlaylistCheckTimer() {
    _playlistCheckTimer?.cancel();

    if (_authCode == null) {
      debugPrint(
        '[ScheduleService] No auth code, playlist check timer not started',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] Starting playlist check timer (every 1 minute)',
    );

    _playlistCheckTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkAndUpdatePlaylists();
    });

    // Выполняем быструю проверку через 5 секунд после старта, чтобы UI быстрее увидел изменения
    Timer(const Duration(seconds: 5), () {
      _checkAndUpdatePlaylists();
    });
  }

  /// Периодическая проверка и обновление плейлистов
  Future<void> _checkAndUpdatePlaylists() async {
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist check');
      return;
    }

    // ВАЖНО: Проверяем интернет перед обновлением плейлистов
    // Если интернета нет, не обновляем плейлисты, чтобы не нарушить мега-плейлист
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, skipping playlist check (preserving mega playlist)',
      );
      return;
    }

    debugPrint('[ScheduleService] ===== PERIODIC PLAYLIST CHECK STARTED =====');
    debugPrint(
      '[ScheduleService] Current playlists count: ${_playlists.length}',
    );
    debugPrint('[ScheduleService] Auth code: ${_authCode!.substring(0, 3)}***');

    try {
      await _updatePlaylistsFromServer(_authCode!);
      
      // ВАЖНО: Также проверяем настройки воспроизведения при периодической проверке
      if (_authCode != null) {
        try {
          final setting = await _apiService.getSongIsRandomSetting(_authCode!);
          if (setting != null) {
            await _applySongRandomSetting(
              setting,
              source: 'periodic_check',
            );
          }
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error loading song_is_random during periodic check: $e',
          );
        }
      }
      
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK COMPLETED =====',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Error during playlist check: $e');
      debugPrint(
        '[ScheduleService] ===== PERIODIC PLAYLIST CHECK FAILED =====',
      );
      // При сетевых ошибках продолжаем работать с кешем
      // ВАЖНО: Не обновляем мега-плейлист при ошибке, чтобы сохранить текущее состояние
      if (e is! UnauthorizedException) {
        debugPrint(
          '[ScheduleService] Network error, continuing with cached playlists (mega playlist preserved)',
        );
      }
      // UnauthorizedException уже обработан callback'ом в ApiService
    }
  }

  /// Обновление плейлистов с сервера (для периодической проверки)
  Future<void> _updatePlaylistsFromServer(String code) async {
    try {
      debugPrint('[ScheduleService] Updating playlists from server...');

      // Сохраняем старые данные для сравнения
      final oldPlaylists = List<Playlist>.from(_playlists);
      final oldCurrentPlaylistId = _currentActivePlaylist?.id;

      // Загружаем новые данные с сервера
      final newPlaylists = await _apiService.getPlaylists(
        code,
        checkAuth: true,
      );

      debugPrint(
        '[ScheduleService] Server returned ${newPlaylists.length} playlists',
      );

      // ОБРАБОТКА ПУСТЫХ ПЛЕЙЛИСТОВ
      if (newPlaylists.isEmpty) {
        debugPrint(
          '[ScheduleService] No playlists returned from server - this could be normal (user has no playlists) or due to invalid auth code',
        );

        // Проверяем, были ли плейлисты раньше
        final hadPlaylistsBefore = _playlists.isNotEmpty;

        // Останавливаем воспроизведение
        await _audioService.stop();

        // Очищаем плейлисты
        _playlists = [];
        _currentActivePlaylist = null;

        // Сохраняем пустой кеш
        await _cacheService.cachePlaylists(_playlists);

        // Если раньше были плейлисты, а теперь их нет - это подозрительно
        // Но мы НЕ делаем автоматический logout, так как это может быть нормальная ситуация
        if (hadPlaylistsBefore) {
          debugPrint(
            '[ScheduleService] Previously had playlists, now empty - this might indicate auth code invalidation, but we will not auto-logout to avoid false positives',
          );
          // Просто уведомляем о том, что плейлисты стали пустыми
          // Автоматический logout произойдет только при явной ошибке авторизации (401/403/404 или "Unauthorized" в ответе)
          _notificationController.add('playlists_empty');
        } else {
          // Уведомляем о том, что плейлисты пустые
          _notificationController.add('playlists_empty');
        }

        notifyListeners();
        return;
      }

      // Проверяем изменения
      final hasChanges = _comparePlaylists(oldPlaylists, newPlaylists);

      if (hasChanges) {
        debugPrint(
          '[ScheduleService] Playlists changed, updating cache and downloading new tracks',
        );

        // Обновляем список плейлистов
        _playlists = newPlaylists;

        // Сохраняем в кеш
        await _cacheService.cachePlaylists(_playlists);

        // Докачиваем только НОВЫЕ треки
        await _downloadNewPlaylistTracks(oldPlaylists, newPlaylists);

        // Проверяем текущий плейлист
        await _handleCurrentPlaylistChanges(oldCurrentPlaylistId, oldPlaylists);

        // ВАЖНО: Если плеер остановлен, но появились активные плейлисты - запускаем их
        final now = getNowSynced();
        final activePlaylists = getAllActivePlaylists(now);
        final isPlaying = _audioService.playing || _audioService.currentTrack != null;
        
        if (!isPlaying && activePlaylists.isNotEmpty && _currentActivePlaylist == null) {
          debugPrint(
            '[ScheduleService] Player is stopped but active playlists found, starting playback',
          );
          final activePlaylist = activePlaylists.first;
          await _switchToPlaylist(activePlaylist);
        }

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[ScheduleService] Playlists updated successfully');

        // Запускаем предварительную загрузку первых 2 треков всех плейлистов
        // Это поможет избежать зависаний при переключении плейлистов
        _preloadAllPlaylistsInBackground();

        // После обновления списка плейлистов пересобираем мега‑плейлист
        // и безопасно обновляем состояние аудиосервиса без прерывания текущего трека
        try {
          debugPrint(
            '[ScheduleService] Rebuilding mega playlist after server update...',
          );
          await _updateMegaPlaylist();

          // Обновляем список активных плейлистов в аудиосервисе
          final now = getNowSynced();
          final active = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(active);

          // Просим аудиосервис подтянуть новые скачанные треки в текущий порядок
          await _audioService.refreshDownloadedTracks();
          debugPrint(
            '[ScheduleService] AudioService refreshed after playlists update',
          );
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist/audio after server update: $e',
          );
        }
      } else {
        debugPrint('[ScheduleService] No changes in playlists');

        // ВАЖНО: Проверяем активные плейлисты даже если плейлисты не изменились,
        // так как расписание могло измениться (время работы плейлистов)
        final now = getNowSynced();
        final active = getAllActivePlaylists(now);
        
        // Проверяем, изменились ли активные плейлисты по расписанию
        final previousActiveId = _currentActivePlaylist?.id;
        final currentActiveIds = active.map((p) => p.id).toSet();
        final wasActiveBefore = previousActiveId != null && currentActiveIds.contains(previousActiveId);
        final isActiveNow = active.isNotEmpty;
        final activePlaylistsChangedBySchedule = !wasActiveBefore || (isActiveNow && _currentActivePlaylist == null);
        
        // Если активные плейлисты изменились по расписанию
        if (activePlaylistsChangedBySchedule) {
          debugPrint(
            '[ScheduleService] Active playlists changed by schedule (no server changes)',
          );
          
          // Если текущий плейлист стал неактивным
          if (previousActiveId != null && !currentActiveIds.contains(previousActiveId)) {
            debugPrint(
              '[ScheduleService] Current playlist became inactive, stopping playback',
            );
            final isPlaying = _audioService.playing || _audioService.currentTrack != null;
            if (isPlaying) {
              try {
                await _audioService.fadeOut(const Duration(milliseconds: 2000));
                await _audioService.stop();
              } catch (e) {
                await _audioService.stop();
              }
            } else {
              await _audioService.stop();
            }
            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);
            _audioService.clearAllTracks();
            notifyListeners();
          }
          
          // Если появились активные плейлисты, а плеер остановлен
          if (active.isNotEmpty) {
            final isPlaying = _audioService.playing || _audioService.currentTrack != null;
            if (!isPlaying && _currentActivePlaylist == null) {
              debugPrint(
                '[ScheduleService] New active playlist appeared, starting playback',
              );
              final activePlaylist = active.first;
              await _switchToPlaylist(activePlaylist);
              notifyListeners();
            } else if (_currentActivePlaylist?.id != active.first.id) {
              // Текущий плейлист не совпадает с активным - обновляем
              debugPrint(
                '[ScheduleService] Updating current playlist to active one',
              );
              _currentActivePlaylist = active.first;
              _audioService.updateActivePlaylists(active);
              notifyListeners();
            }
          }
        }

        // Проверяем, изменились ли активные плейлисты
        // Получаем ID плейлистов из треков в текущем мега-плейлисте
        final previousActiveIds = _trackIdToPlaylistName.values
            .toSet()
            .map((name) {
              return _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .toSet();
            })
            .fold(<int>{}, (acc, ids) => acc..addAll(ids));

        // Также добавляем текущий активный плейлист, если он есть
        if (_currentActivePlaylist != null) {
          previousActiveIds.add(_currentActivePlaylist!.id);
        }

        // Активные плейлисты изменились если:
        // 1. Множества ID не равны
        // 2. Ранее не было активных (мега-плейлист пуст), а теперь есть
        // 3. Ранее были активные, а теперь нет
        final activePlaylistsChanged =
            !_setsEqual(currentActiveIds, previousActiveIds) ||
            (active.isNotEmpty && _megaPlaylistTracks.isEmpty) ||
            (active.isEmpty && _megaPlaylistTracks.isNotEmpty);

        if (activePlaylistsChanged) {
          debugPrint(
            '[ScheduleService] Active playlists changed: previous=$previousActiveIds, current=$currentActiveIds',
          );
        }

        if (active.isNotEmpty) {
          final hasAudioPlaylist = _audioService.currentPlaylist != null;
          final hasMegaTracks = _megaPlaylistTracks.isNotEmpty;

          // Обновляем мега-плейлист если:
          // 1. Нет плеера или мега-треков (инициализация)
          // 2. Активные плейлисты изменились
          if (!hasAudioPlaylist || !hasMegaTracks || activePlaylistsChanged) {
            if (activePlaylistsChanged) {
              debugPrint(
                '[ScheduleService] Active playlists changed, recreating mega playlist from scratch',
              );
              // Обновляем текущий активный плейлист (берем первый, если несколько)
              _currentActivePlaylist = active.first;

              // ВАЖНО: Если мегаплейлист был пуст (после отсутствия активных плейлистов),
              // всегда создаем его заново с нуля, чтобы начать с первого трека
              // НО НЕ если плеер играет - в этом случае используем безопасное обновление
              final isPlayerActive =
                  _audioService.playing || _audioService.currentTrack != null;

              if (_megaPlaylistTracks.isEmpty ||
                  (!isPlayerActive && _audioService.currentPlaylist == null)) {
                debugPrint(
                  '[ScheduleService] Mega playlist was empty or player was stopped, creating fresh mega playlist from scratch',
                );
                // Полностью очищаем мега-плейлист перед созданием нового
                _megaPlaylistTracks.clear();
                // ВАЖНО: Очищаем треки ТОЛЬКО если плеер не активен
                if (!isPlayerActive) {
                  _audioService.clearAllTracks();
                }
                await _createMegaPlaylist();
              } else {
                // Если мегаплейлист был не пуст и плеер играет, обновляем его безопасно
                await _updateMegaPlaylist();
              }

              // Обновляем список активных плейлистов в аудиосервисе
              _audioService.updateActivePlaylists(active);

              // ВАЖНО: Помечаем все активные плейлисты как готовые к воспроизведению
              // Это нужно для активации кнопки play/pause
              // Для мега-плейлиста используем ID = -1
              _playlistReadyToPlay[-1] = true;
              for (final activePlaylist in active) {
                _playlistReadyToPlay[activePlaylist.id] = true;
              }

              // ВАЖНО: НЕ останавливаем воспроизведение - используем безопасное обновление
              // которое сохранит обновление в pending, если плеер играет
              // Обновление будет применено при следующем переключении трека
              if (_megaPlaylistTracks.isNotEmpty) {
                // ВАЖНО: Если мега-плейлист был создан заново (был пуст),
                // НО только если плеер НЕ играет - иначе используем безопасное обновление
                if (_audioService.currentPlaylist == null &&
                    !_audioService.playing) {
                  debugPrint(
                    '[ScheduleService] Setting new mega playlist from scratch (player was cleared and not playing)',
                  );
                  // Создаем виртуальный Mega Playlist
                  final megaPlaylist = Playlist(
                    id: -1,
                    name: 'Mega Playlist',
                    startTime: '00:00',
                    endTime: '23:59',
                    days: [1, 2, 3, 4, 5, 6, 7],
                    startDate: '',
                    endDate: '',
                    tracks: _megaPlaylistTracks,
                  );

                  // Обновляем список активных плейлистов в аудиосервисе
                  _audioService.updateActivePlaylists(active);

                  // Устанавливаем плейлист полностью заново (только если не играет)
                  await _audioService.setPlaylist(
                    megaPlaylist,
                    isInitialization: true,
                    useExistingShuffle: true,
                  );

                  debugPrint(
                    '[ScheduleService] Mega playlist set from scratch, starting from first track',
                  );
                } else {
                  // Если плейлист уже был установлен ИЛИ плеер играет - используем безопасное обновление
                  if (_audioService.playing ||
                      _audioService.currentTrack != null) {
                    debugPrint(
                      '[ScheduleService] Player is playing, using safe update instead of setPlaylist to avoid interruption',
                    );
                    _safeUpdateMegaPlaylist(_megaPlaylistTracks);
                    // Обновляем список активных плейлистов без остановки
                    _audioService.updateActivePlaylists(active);
                  } else {
                    // Если плейлист уже был установлен, просто обновляем треки
                    await _audioService.refreshDownloadedTracks();
                  }
                }

                // ВАЖНО: Уведомляем UI ТОЛЬКО если есть треки (минимум 2)
                // чтобы не показывать схлопнутый плеер без данных
                if (_megaPlaylistTracks.length >= 2) {
                  debugPrint(
                    '[ScheduleService] Mega playlist has ${_megaPlaylistTracks.length} tracks after update, notifying UI',
                  );
                  // Уведомляем UI СРАЗУ после обновления треков, ДО начала воспроизведения
                  // чтобы UI обновился синхронно
                  notifyListeners();

                  // Даем время для обновления UI перед началом воспроизведения
                  await Future.delayed(const Duration(milliseconds: 300));
                } else {
                  debugPrint(
                    '[ScheduleService] Mega playlist has only ${_megaPlaylistTracks.length} tracks after update, NOT notifying UI yet',
                  );
                }

                // ВАЖНО: Автоматически запускаем воспроизведение, если плейлист стал активным
                // и ранее активных плейлистов не было (плеер был остановлен)
                // НО ТОЛЬКО если пользователь не поставил на паузу явно
                if (!_audioService.playing &&
                    _megaPlaylistTracks.length >= 2 &&
                    !_audioService.isPausedByUser) {
                  debugPrint(
                    '[ScheduleService] Auto-starting playback after active playlist change detected from server',
                  );
                  // Даем дополнительное время для обновления треков
                  await Future.delayed(const Duration(milliseconds: 500));
                  try {
                    await _audioService.play();
                    debugPrint(
                      '[ScheduleService] Playback started successfully after active playlists change',
                    );
                    // Уведомляем UI после успешного запуска воспроизведения
                    notifyListeners();
                  } catch (e) {
                    debugPrint(
                      '[ScheduleService] Error auto-starting playback after change: $e',
                    );
                    // Уведомляем UI даже при ошибке
                    notifyListeners();
                  }
                } else if (_audioService.isPausedByUser) {
                  debugPrint(
                    '[ScheduleService] Skipping auto-play - user has paused playback',
                  );
                }
              } else {
                // НЕ уведомляем UI если треков нет (меньше 2)
                // чтобы не показывать схлопнутый плеер без данных
                debugPrint(
                  '[ScheduleService] Mega playlist is empty after update, NOT notifying UI',
                );
              }

              debugPrint(
                '[ScheduleService] Mega playlist updated after active playlists change (${_megaPlaylistTracks.length} tracks)',
              );
            } else if (!hasAudioPlaylist || !hasMegaTracks) {
              debugPrint(
                '[ScheduleService] Active playlists detected without initialized player – creating mega playlist from scratch',
              );

              // ВАЖНО: Всегда полностью очищаем мегаплейлист и треки в аудиосервисе
              // перед созданием нового, чтобы гарантировать чистый старт с первого трека
              _megaPlaylistTracks.clear();
              // Полностью очищаем треки в аудиосервисе, чтобы начать с нуля
              _audioService.clearAllTracks();

              debugPrint(
                '[ScheduleService] Cleared all tracks, creating fresh mega playlist from scratch',
              );

              await _createMegaPlaylist();

              if (_megaPlaylistTracks.isNotEmpty) {
                // Создаем виртуальный Mega Playlist
                final megaPlaylist = Playlist(
                  id: -1,
                  name: 'Mega Playlist',
                  startTime: '00:00',
                  endTime: '23:59',
                  days: [1, 2, 3, 4, 5, 6, 7],
                  startDate: '',
                  endDate: '',
                  tracks: _megaPlaylistTracks,
                );

                // ВАЖНО: Проверяем, активен ли плеер (играет или есть текущий трек)
                // Если активен, используем безопасное обновление вместо setPlaylist
                final isPlayerActive =
                    _audioService.playing || _audioService.currentTrack != null;

                if (isPlayerActive) {
                  debugPrint(
                    '[ScheduleService] Player is active, using safe update instead of setPlaylist to avoid interruption',
                  );
                  if (_audioService.currentTrack != null) {
                    debugPrint(
                      '[ScheduleService] Current track: ${_audioService.currentTrack!.title}',
                    );
                  }

                  // Используем безопасное обновление - сохранит в pending, если играет
                  _safeUpdateMegaPlaylist(_megaPlaylistTracks);
                  // Обновляем список активных плейлистов без остановки
                  _audioService.updateActivePlaylists(active);

                  debugPrint(
                    '[ScheduleService] Safe update applied, playlist will be updated on next track switch',
                  );

                  // Обновляем текущий активный плейлист для UI
                  _currentActivePlaylist = active.first;

                  // Выходим, не устанавливая новый плейлист через setPlaylist
                  return;
                }

                // Если трек не играет, устанавливаем новый плейлист сразу
                // Обновляем текущий активный плейлист
                _currentActivePlaylist = active.first;

                // Обновляем список активных плейлистов в аудиосервисе
                _audioService.updateActivePlaylists(active);

                await _audioService.setPlaylist(
                  megaPlaylist,
                  isInitialization: true,
                  useExistingShuffle: true,
                );

                debugPrint(
                  '[ScheduleService] Mega playlist initialized after server check',
                );

                // ВАЖНО: Помечаем плейлист как готовый к воспроизведению
                // Это нужно для активации кнопки play/pause
                // Для мега-плейлиста используем ID = -1
                _playlistReadyToPlay[-1] = true;
                for (final activePlaylist in active) {
                  _playlistReadyToPlay[activePlaylist.id] = true;
                }

                // ВАЖНО: Уведомляем UI ТОЛЬКО если есть треки (минимум 2)
                // чтобы не показывать схлопнутый плеер без данных
                if (_megaPlaylistTracks.length >= 2) {
                  debugPrint(
                    '[ScheduleService] Mega playlist has ${_megaPlaylistTracks.length} tracks, notifying UI',
                  );
                  // Уведомляем UI СРАЗУ после установки плейлиста, ДО начала воспроизведения
                  // чтобы UI обновился синхронно
                  notifyListeners();

                  // Даем время для обновления UI и инициализации трека перед началом воспроизведения
                  await Future.delayed(const Duration(milliseconds: 500));
                } else {
                  debugPrint(
                    '[ScheduleService] Mega playlist has only ${_megaPlaylistTracks.length} tracks, NOT notifying UI yet',
                  );
                }

                // ВАЖНО: Автоматически запускаем воспроизведение, если плейлист стал активным
                // и ранее активных плейлистов не было
                // НО ТОЛЬКО если пользователь не поставил на паузу явно
                // ВАЖНО: Проверяем паузу ПЕРЕД задержкой, чтобы не запускать после паузы
                if (_megaPlaylistTracks.length >= 2) {
                  if (_audioService.isPausedByUser) {
                    debugPrint(
                      '[ScheduleService] Skipping auto-play - user has paused playback',
                    );
                  } else {
                    debugPrint(
                      '[ScheduleService] Auto-starting playback after active playlist detected from server',
                    );
                    // Даем дополнительное время для инициализации трека в плеере
                    await Future.delayed(const Duration(milliseconds: 500));
                    // ВАЖНО: Повторно проверяем паузу после задержки
                    if (!_audioService.isPausedByUser) {
                      try {
                        await _audioService.play();
                        debugPrint(
                          '[ScheduleService] Playback started successfully after server playlist detection',
                        );
                        // Уведомляем UI после успешного запуска воспроизведения
                        notifyListeners();
                      } catch (e) {
                        debugPrint(
                          '[ScheduleService] Error auto-starting playback: $e',
                        );
                        // Уведомляем UI даже при ошибке
                        notifyListeners();
                      }
                    } else {
                      debugPrint(
                        '[ScheduleService] User paused during delay, skipping auto-play',
                      );
                    }
                  }
                }
              }
            }
          }
        } else {
          // Нет активных плейлистов - останавливаем воспроизведение с fade-out
          // ВАЖНО: НЕ останавливаем, если играет реклама - нужно доиграть её до конца
          if (_currentActivePlaylist != null ||
              _megaPlaylistTracks.isNotEmpty) {
            // Проверяем, не играет ли реклама
            final isPlayingCommercial = _audioService.isPlayingCommercial;

            if (isPlayingCommercial) {
              debugPrint(
                '[ScheduleService] Commercial is playing, will stop after commercial completes',
              );
              // Не останавливаем сейчас - реклама доиграет до конца
              // Остановка произойдет после завершения рекламы
              return;
            }

            debugPrint(
              '[ScheduleService] No active playlists now, stopping playback with fade-out',
            );

            // Останавливаем воспроизведение с fade-out, если плеер играет
            if (_audioService.playing) {
              debugPrint(
                '[ScheduleService] Player is playing, stopping with fade-out',
              );
              try {
                // Делаем fade-out перед остановкой
                await _audioService.fadeOut(const Duration(milliseconds: 2000));
                await _audioService.stop();
              } catch (e) {
                debugPrint(
                  '[ScheduleService] Error during fade-out stop: $e, stopping immediately',
                );
                // В случае ошибки останавливаем сразу
                await _audioService.stop();
              }
            } else {
              // Если не играет, просто останавливаем
              await _audioService.stop();
            }

            _currentActivePlaylist = null;
            _megaPlaylistTracks.clear();
            _audioService.updateActivePlaylists([]);

            // ВАЖНО: Полностью очищаем мегаплейлист в аудиосервисе
            // чтобы при появлении активных плейлистов всё начиналось с нуля
            debugPrint(
              '[ScheduleService] Clearing all tracks from audio service (no active playlists)',
            );
            _audioService.clearAllTracks();

            notifyListeners();
          }
        }
      }
    } catch (e) {
      debugPrint('[ScheduleService] Error updating playlists: $e');
      // Пробрасываем исключения дальше для обработки
      rethrow;
    }
  }

  /// Обработка изменений текущего плейлиста
  Future<void> _handleCurrentPlaylistChanges(
    int? oldCurrentPlaylistId,
    List<Playlist>? oldPlaylists,
  ) async {
    if (oldCurrentPlaylistId == null) return;

    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint(
        '[ScheduleService] No auth code, skipping playlist changes handling',
      );
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist changes handling',
      );
      return;
    }

    final now = getNowSynced();

    // Ищем старый плейлист в новом списке
    final updatedCurrentPlaylist = _playlists.firstWhere(
      (p) => p.id == oldCurrentPlaylistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    // СЛУЧАЙ 1: Плейлист удален
    if (updatedCurrentPlaylist.id == -1) {
      debugPrint(
        '[ScheduleService] Current playlist was removed, switching to active',
      );

      // Переключаемся на активный по расписанию
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        // Переключение по расписанию
        await _switchToPlaylist(activePlaylist);
      } else {
        debugPrint('[ScheduleService] No active playlist found, stopping');
        await _audioService.stop();
      }
      return;
    }

    // СЛУЧАЙ 2: Плейлист изменился (время работы)
    // Проверяем, стал ли плейлист неактивным или активным
    final isActiveNow = updatedCurrentPlaylist.isActiveAt(now);
    
    // Проверяем, был ли плейлист активным раньше (по старым данным)
    bool wasActiveBefore = false;
    if (oldPlaylists != null) {
      final oldPlaylist = oldPlaylists.firstWhere(
        (p) => p.id == oldCurrentPlaylistId,
        orElse: () => Playlist(
          id: -1,
          name: '',
          startTime: '',
          endTime: '',
          days: [],
          startDate: '',
          endDate: '',
          tracks: [],
        ),
      );
      if (oldPlaylist.id != -1) {
        wasActiveBefore = oldPlaylist.isActiveAt(now);
      }
    }
    
    if (!isActiveNow) {
      // Плейлист стал неактивным
      debugPrint(
        '[ScheduleService] Current playlist schedule changed, switching to active',
      );

      // Переключаемся на активный по расписанию
      final activePlaylist = _playlists
          .where((playlist) => playlist.isActiveAt(now))
          .firstOrNull;

      if (activePlaylist != null) {
        // ВАЖНО: Проверяем, играет ли трек или реклама
        // Если играет - используем безопасное обновление мега-плейлиста,
        // чтобы текущий трек доиграл до конца
        final isPlayingCommercial = _audioService.isPlayingCommercial;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;

        if (isPlaying && !isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Track is playing, updating mega playlist safely to let current track finish',
          );
          // Обновляем текущий активный плейлист для UI
          _currentActivePlaylist = activePlaylist;
          // Обновляем список активных плейлистов
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          // Обновляем мега-плейлист безопасно (текущий трек доиграет)
          await _updateMegaPlaylist();

          // ВАЖНО: Принудительно применяем обновление списка треков сразу,
          // чтобы следующий трек был из активного плейлиста, а не из старого
          // Это нужно, потому что _safeUpdateMegaPlaylist сохраняет в pending,
          // но если следующий трек уже выбран из старого списка, обновление не поможет
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update to ensure next track is from active playlist',
            );
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        } else if (isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Commercial is playing, will update mega playlist after commercial completes',
          );
          // Обновляем текущий активный плейлист для UI
          _currentActivePlaylist = activePlaylist;
          // Обновляем список активных плейлистов
          final activePlaylists = getAllActivePlaylists(now);
          _audioService.updateActivePlaylists(activePlaylists);
          // Обновляем мега-плейлист безопасно (реклама доиграет, затем трек)
          await _updateMegaPlaylist();

          // ВАЖНО: Принудительно применяем обновление списка треков сразу,
          // чтобы следующий трек был из активного плейлиста, а не из старого
          if (_megaPlaylistTracks.isNotEmpty) {
            debugPrint(
              '[ScheduleService] Forcing immediate track list update after commercial (next track from active playlist)',
            );
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        } else {
          // Плеер не играет - можно переключиться сразу
          debugPrint(
            '[ScheduleService] Player is not playing, switching to active playlist immediately',
          );
          await _switchToPlaylist(activePlaylist);
        }
      } else {
        // ВАЖНО: Если нет активных плейлистов, останавливаем воспроизведение
        debugPrint(
          '[ScheduleService] No active playlists found, stopping playback after current track',
        );

        // Проверяем, играет ли реклама
        final isPlayingCommercial = _audioService.isPlayingCommercial;
        final isPlaying =
            _audioService.playing || _audioService.currentTrack != null;

        if (isPlayingCommercial) {
          debugPrint(
            '[ScheduleService] Commercial is playing, will stop after commercial completes',
          );
          // Не останавливаем сейчас - реклама доиграет до конца
          // Остановка произойдет после завершения рекламы
          _currentActivePlaylist = null;
          _megaPlaylistTracks.clear();
          _audioService.updateActivePlaylists([]);
          // Очищаем мега-плейлист, чтобы следующий трек не начал играть
          _audioService.clearAllTracks();
          return;
        }

        // Если не играет реклама, останавливаем воспроизведение с fade-out
        if (isPlaying) {
          debugPrint(
            '[ScheduleService] Player is playing, stopping with fade-out after current track',
          );
          try {
            // Делаем fade-out перед остановкой
            await _audioService.fadeOut(const Duration(milliseconds: 2000));
            await _audioService.stop();
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error during fade-out stop: $e, stopping immediately',
            );
            // В случае ошибки останавливаем сразу
            await _audioService.stop();
          }
        } else {
          // Если не играет, просто останавливаем
          await _audioService.stop();
        }

        _currentActivePlaylist = null;
        _megaPlaylistTracks.clear();
        _audioService.updateActivePlaylists([]);
        // ВАЖНО: Полностью очищаем мегаплейлист в аудиосервисе
        _audioService.clearAllTracks();
        notifyListeners();
      }
      return;
    } else if (isActiveNow && !wasActiveBefore) {
      // СЛУЧАЙ 2.5: Плейлист стал активным (время изменилось и теперь он активен)
      debugPrint(
        '[ScheduleService] Current playlist became active after schedule change',
      );
      
      final isPlaying =
          _audioService.playing || _audioService.currentTrack != null;
      
      if (!isPlaying) {
        // Плеер остановлен - запускаем плейлист
        debugPrint(
          '[ScheduleService] Player is stopped, starting playlist that became active',
        );
        await _switchToPlaylist(updatedCurrentPlaylist);
      } else {
        // Плеер играет - обновляем мега-плейлист безопасно
        debugPrint(
          '[ScheduleService] Player is playing, updating mega playlist safely',
        );
        _currentActivePlaylist = updatedCurrentPlaylist;
        final activePlaylists = getAllActivePlaylists(now);
        _audioService.updateActivePlaylists(activePlaylists);
        
        // ВАЖНО: Находим новые активные плейлисты (которых не было раньше)
        // и сразу начинаем скачивать для них треки
        final previousActiveIds = _megaPlaylistTracks
            .map((t) => _trackIdToPlaylistName[t.id])
            .where((name) => name != null)
            .map(
              (name) => _playlists
                  .where((p) => p.name == name)
                  .map((p) => p.id)
                  .firstOrNull,
            )
            .where((id) => id != null)
            .cast<int>()
            .toSet();
        
        final currentActiveIds = activePlaylists.map((p) => p.id).toSet();
        final newActivePlaylistIds = currentActiveIds.difference(previousActiveIds);
        
        if (newActivePlaylistIds.isNotEmpty) {
          debugPrint(
            '[ScheduleService] New active playlists detected: $newActivePlaylistIds, starting download for them',
          );
          
          // Для каждого нового активного плейлиста начинаем скачивание
          for (final playlistId in newActivePlaylistIds) {
            final newPlaylist = activePlaylists.firstWhere(
              (p) => p.id == playlistId,
              orElse: () => Playlist(
                id: -1,
                name: '',
                startTime: '',
                endTime: '',
                days: [],
                startDate: '',
                endDate: '',
                tracks: [],
              ),
            );
            
            if (newPlaylist.id != -1) {
              debugPrint(
                '[ScheduleService] Starting download for newly activated playlist: ${newPlaylist.name}',
              );
              // Начинаем скачивание в фоне, не блокируя основной поток
              _preloadPlaylistFirstTracksForAll(newPlaylist).catchError((e) {
                debugPrint(
                  '[ScheduleService] Error starting download for ${newPlaylist.name}: $e',
                );
              });
            }
          }
        }
        
        await _updateMegaPlaylist();
        if (_megaPlaylistTracks.isNotEmpty) {
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        }
      }
      return;
    }

    // СЛУЧАЙ 3: В плейлисте добавились новые треки
    // Обновляем прогресс и продолжаем воспроизведение
    await _updatePlaylistDownloadProgress(updatedCurrentPlaylist.id);
    debugPrint(
      '[ScheduleService] Current playlist updated, new tracks will be downloaded in background',
    );
  }

  /// Сравнение старых и новых плейлистов
  bool _comparePlaylists(List<Playlist> oldList, List<Playlist> newList) {
    // Если количество изменилось - точно есть изменения
    if (oldList.length != newList.length) {
      debugPrint(
        '[ScheduleService] Playlists count changed: ${oldList.length} -> ${newList.length}',
      );
      return true;
    }

    // Сравниваем каждый плейлист ПО ID
    for (int i = 0; i < newList.length; i++) {
      final newPlaylist = newList[i];

      // Ищем соответствующий плейлист в старом списке
      final oldPlaylist = oldList.firstWhere(
        (p) => p.id == newPlaylist.id,
        orElse: () => Playlist(
          id: -1,
          name: '',
          startTime: '',
          endTime: '',
          days: [],
          startDate: '',
          endDate: '',
          tracks: [],
        ),
      );

      // Если не нашли - это новый плейлист
      if (oldPlaylist.id == -1) {
        debugPrint(
          '[ScheduleService] Found new playlist: ${newPlaylist.name} (ID: ${newPlaylist.id})',
        );
        return true;
      }

      // Сравниваем параметры
      final nameChanged = oldPlaylist.name != newPlaylist.name;
      final timeChanged =
          oldPlaylist.startTime != newPlaylist.startTime ||
          oldPlaylist.endTime != newPlaylist.endTime;
      final dateChanged =
          oldPlaylist.startDate != newPlaylist.startDate ||
          oldPlaylist.endDate != newPlaylist.endDate;

      // Детальное сравнение дней для отладки
      final daysEqual = _listsEqual(oldPlaylist.days, newPlaylist.days);
      final daysChanged = !daysEqual;
      // debugPrint(
      //   '[ScheduleService] Comparing days for "${newPlaylist.name}": old=${oldPlaylist.days}, new=${newPlaylist.days}, equal=$daysEqual',
      // );

      if (nameChanged || timeChanged || dateChanged || daysChanged) {
        debugPrint(
          '[ScheduleService] Playlist "${newPlaylist.name}" parameters changed',
        );
        if (nameChanged) {
          debugPrint(
            '[ScheduleService]   - Name: "${oldPlaylist.name}" -> "${newPlaylist.name}"',
          );
        }
        if (timeChanged) {
          debugPrint(
            '[ScheduleService]   - Time: ${oldPlaylist.startTime}-${oldPlaylist.endTime} -> ${newPlaylist.startTime}-${newPlaylist.endTime}',
          );
        }
        if (dateChanged) {
          debugPrint(
            '[ScheduleService]   - Date: ${oldPlaylist.startDate}-${oldPlaylist.endDate} -> ${newPlaylist.startDate}-${newPlaylist.endDate}',
          );
        }
        if (daysChanged) {
          debugPrint(
            '[ScheduleService]   - Days: ${oldPlaylist.days} -> ${newPlaylist.days}',
          );
        }
        return true;
      }

      // Сравниваем количество треков
      if (oldPlaylist.tracks.length != newPlaylist.tracks.length) {
        debugPrint(
          '[ScheduleService] Playlist "${newPlaylist.name}" tracks count changed: ${oldPlaylist.tracks.length} -> ${newPlaylist.tracks.length}',
        );
        return true;
      }

      // Сравниваем ID треков
      for (int j = 0; j < newPlaylist.tracks.length; j++) {
        final oldTrackIds = oldPlaylist.tracks.map((t) => t.id).toList();
        if (!oldTrackIds.contains(newPlaylist.tracks[j].id)) {
          debugPrint(
            '[ScheduleService] Found new track ${newPlaylist.tracks[j].id} in playlist "${newPlaylist.name}"',
          );
          return true;
        }
      }
    }

    return false;
  }

  /// Вспомогательный метод для сравнения списков
  /// Для дней недели порядок не важен, поэтому сравниваем как множества
  bool _listsEqual<T>(List<T> list1, List<T> list2) {
    if (list1.length != list2.length) return false;

    // Для списков дней (int) порядок не важен - сравниваем как множества
    if (list1.isNotEmpty && list1.first is int) {
      final set1 = list1.map((e) => e as int).toSet();
      final set2 = list2.map((e) => e as int).toSet();
      if (set1.length != set2.length) return false;
      return set1.every((item) => set2.contains(item));
    }

    // Для других типов сравниваем по порядку
    for (int i = 0; i < list1.length; i++) {
      if (list1[i] != list2[i]) return false;
    }
    return true;
  }

  /// Докачка только новых треков из плейлистов
  Future<void> _downloadNewPlaylistTracks(
    List<Playlist> oldPlaylists,
    List<Playlist> newPlaylists,
  ) async {
    debugPrint('[ScheduleService] Checking for new tracks to download...');

    // Собираем ID всех старых плейлистов
    final oldPlaylistIds = oldPlaylists.map((p) => p.id).toSet();

    // Находим новые плейлисты (которых не было в старом списке)
    final newlyAddedPlaylists = newPlaylists
        .where((p) => !oldPlaylistIds.contains(p.id))
        .toList();

    if (newlyAddedPlaylists.isNotEmpty) {
      debugPrint(
        '[ScheduleService] Found ${newlyAddedPlaylists.length} new playlists in schedule, pre-downloading 2 tracks for each',
      );

      // ВАЖНО: Для новых плейлистов в расписании заранее скачиваем по 2 трека,
      // чтобы при активации они были готовы к воспроизведению
      for (final playlist in newlyAddedPlaylists) {
        debugPrint(
          '[ScheduleService] Pre-downloading 2 tracks for new playlist: ${playlist.name}',
        );
        // Скачиваем 2 трека в фоне для нового плейлиста
        _preloadPlaylistFirstTracksForAll(playlist).catchError((e) {
          debugPrint(
            '[ScheduleService] Error pre-downloading tracks for new playlist ${playlist.name}: $e',
          );
        });
      }
    }

    // Собираем ID всех старых треков
    final oldTrackIds = <int>{};
    for (final playlist in oldPlaylists) {
      for (final track in playlist.tracks) {
        oldTrackIds.add(track.id);
      }
    }

    // Находим новые треки
    int newTracksCount = 0;
    for (final playlist in newPlaylists) {
      for (final track in playlist.tracks) {
        if (!oldTrackIds.contains(track.id)) {
          newTracksCount++;
          debugPrint(
            '[ScheduleService] Found new track to download: ${track.id} - ${track.title}',
          );

          // Фоновая загрузка отключена - треки загружаются только по требованию
          debugPrint(
            '[ScheduleService] Фоновая загрузка отключена для трека ${track.id}',
          );
        }
      }
    }

    if (newTracksCount == 0) {
      debugPrint('[ScheduleService] No new tracks to download');
    } else {
      debugPrint(
        '[ScheduleService] Added $newTracksCount new tracks to background download queue',
      );
    }
  }

  // Запуск таймера синхронизации NTP времени
  void _startSyncTimer() {
    _syncTimer?.cancel();

    // ВАЖНО: Периодическая синхронизация NTP каждые 30 минут
    // чтобы время оставалось точным независимо от часового пояса устройства
    _syncTimer = Timer.periodic(const Duration(minutes: 30), (_) async {
      debugPrint('[ScheduleService] Periodic NTP sync started...');
      try {
        await syncNtpTime();
        debugPrint(
          '[ScheduleService] Periodic NTP sync completed successfully',
        );
      } catch (e) {
        debugPrint('[ScheduleService] Periodic NTP sync failed: $e');
        // Продолжаем работу с текущим _serverTimeDelta или TimezoneService
      }
    });

    debugPrint('[ScheduleService] NTP sync timer started (every 30 minutes)');
  }

  // Переключение на объединенный список активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _switchToCombinedPlaylist(List<Playlist> activePlaylists) { ... } - УДАЛЕНО

  // Обновление объединенного списка треков при изменении активных плейлистов (УДАЛЕНО - больше не используется)
  // Future<void> _refreshCombinedPlaylistIfNeeded() { ... } - УДАЛЕНО

  // Переключение на плейлист с fade-in эффектом
  Future<void> _switchToPlaylistWithFade(Playlist? playlist) async {
    debugPrint(
      '[ScheduleService] _switchToPlaylistWithFade called for: ${playlist?.name}',
    );

    // Переключение по расписанию

    if (playlist != null) {
      // Проверяем готовность плейлиста
      await _checkPlaylistReadiness(playlist);

      final isReady = isPlaylistReadyToPlay(playlist.id);
      final downloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Playlist readiness: $isReady, downloaded: $downloadedCount',
      );

      if (isReady) {
        // Плейлист готов - устанавливаем и начинаем воспроизведение с fade-in
        debugPrint(
          '[ScheduleService] Playlist ready, setting in audio service with fade-in',
        );
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for ready playlist: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);

        // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
        if (_currentActivePlaylist?.id != playlist.id) {
          _currentActivePlaylist = playlist;
          // Обновляем список активных плейлистов в AudioPlayerService
          _audioService.updateActivePlaylists([playlist]);
          debugPrint(
            '[ScheduleService] Active playlist updated to: ${playlist.name}',
          );
          // Уведомляем UI об изменении активного плейлиста
          notifyListeners();
        }

        // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
        // Пользователь должен сам нажать play
        debugPrint(
          '[ScheduleService] Playlist ready, but not starting playback automatically',
        );
      } else {
        // Проверяем офлайн режим
        final connectivityResult = await Connectivity().checkConnectivity();

        if (connectivityResult.contains(ConnectivityResult.none)) {
          // Офлайн режим - проверяем кеш
          debugPrint('[ScheduleService] Offline mode, checking cache');

          if (downloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение с fade-in
            debugPrint(
              '[ScheduleService] Found cached tracks, starting playback with fade-in',
            );
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for offline playback: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Ждем установки трека перед уведомлением UI
            int trackWaitAttempts = 0;
            const maxTrackWaitAttempts = 30; // 3 секунды максимум
            while (_audioService.currentTrack == null &&
                trackWaitAttempts < maxTrackWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              trackWaitAttempts++;
            }

            // ВАЖНО: Уведомляем UI об изменении плейлиста и трека
            notifyListeners();

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              // Обновляем список активных плейлистов в AudioPlayerService
              _audioService.updateActivePlaylists([playlist]);
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
            debugPrint(
              '[ScheduleService] Offline playlist ready, but not starting playback automatically',
            );
          } else {
            // Нет скачанных треков - показываем ошибку
            debugPrint('[ScheduleService] No cached tracks available');
            _notificationController.add('no_cached_tracks');
          }
        } else {
          // Есть интернет - начинаем прогрессивное скачивание
          debugPrint('[ScheduleService] Starting progressive download');
          await startProgressiveDownload(playlist);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение с fade-in
          if (downloadedCount > 0) {
            debugPrint(
              '[ScheduleService] Starting playback with available tracks and fade-in',
            );
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for online playback: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Обновляем активный плейлист сразу после установки в аудиосервис
            if (_currentActivePlaylist?.id != playlist.id) {
              _currentActivePlaylist = playlist;
              // Обновляем список активных плейлистов в AudioPlayerService
              _audioService.updateActivePlaylists([playlist]);
              debugPrint(
                '[ScheduleService] Active playlist updated to: ${playlist.name}',
              );
              // Уведомляем UI об изменении активного плейлиста
              notifyListeners();
            }

            // ВАЖНО: НЕ запускаем автоматическое воспроизведение при инициализации
            debugPrint(
              '[ScheduleService] Online playlist ready, but not starting playback automatically',
            );
          }
        }
      }
    } else {
      debugPrint('[ScheduleService] No playlist, pausing audio');
      _audioService.pause();
    }
  }

  // Переключение на плейлист
  Future<void> _switchToPlaylist(Playlist? playlist) async {
    debugPrint(
      '[ScheduleService] _switchToPlaylist called for: ${playlist?.name}',
    );

    // ВАЖНО: Проверяем авторизацию и состояние плеера
    if (_authCode == null) {
      debugPrint('[ScheduleService] No auth code, skipping playlist switch');
      return;
    }

    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Service disposed, skipping playlist switch',
      );
      return;
    }

    debugPrint('[ScheduleService] ===== PLAYLIST SWITCH DETAILS =====');
    debugPrint(
      '[ScheduleService] 🔄 FROM: ${_currentActivePlaylist?.name ?? "None"}',
    );
    debugPrint('[ScheduleService] 🔄 TO: ${playlist?.name ?? "None"}');
    debugPrint(
      '[ScheduleService] 🎲 Random track count will be generated for new playlist',
    );
    debugPrint('[ScheduleService] ====================================');

    // Приостанавливаем текущую загрузку
    if (_currentDownloadingPlaylist != null) {
      debugPrint(
        '[ScheduleService] Pausing current download: ${_currentDownloadingPlaylist!.name}',
      );
      pauseDownload();
    }

    // Обновляем активный плейлист
    _currentActivePlaylist = playlist;

    // Обновляем список активных плейлистов в AudioPlayerService
    if (playlist != null) {
      _audioService.updateActivePlaylists([playlist]);

      // Уведомляем пользователя о переключении плейлиста
      _notificationController.add('playlist_switched');
      debugPrint(
        '[ScheduleService] Notified UI about playlist switch to: ${playlist.name}',
      );
    }

    if (playlist != null) {
      debugPrint('[ScheduleService] Switching to playlist: ${playlist.name}');

      // ВАЖНО: Убеждаемся, что предыдущий плейлист полностью остановлен
      try {
        await _audioService.stop();
        debugPrint('[ScheduleService] Ensured previous playlist is stopped');
        await Future.delayed(const Duration(milliseconds: 50));
      } catch (e) {
        debugPrint('[ScheduleService] Error stopping previous playlist: $e');
      }

      // ВАЖНО: Проверяем наличие скачанных треков перед переключением
      await _updatePlaylistDownloadProgress(playlist.id);
      final initialDownloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Checking tracks for ${playlist.name}: $initialDownloadedCount downloaded',
      );

      // Если нет скачанных треков (меньше 2), скачиваем 2 трека перед переключением
      if (initialDownloadedCount < 2) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} has only $initialDownloadedCount tracks, downloading 2 tracks before switch...',
        );
        try {
          // Скачиваем 2 трека для нового плейлиста
          await _preloadPlaylistFirstTracksForAll(playlist);
          await _updatePlaylistDownloadProgress(playlist.id);
          final newDownloadedCount = getPlaylistDownloadedCount(playlist.id);
          debugPrint(
            '[ScheduleService] Downloaded tracks for ${playlist.name}: $newDownloadedCount',
          );
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error downloading tracks for ${playlist.name}: $e',
          );
          // Продолжаем переключение даже если скачивание не удалось
        }
      }

      // Проверяем готовность плейлиста
      await _checkPlaylistReadiness(playlist);

      final isReady = isPlaylistReadyToPlay(playlist.id);
      final finalDownloadedCount = getPlaylistDownloadedCount(playlist.id);

      debugPrint(
        '[ScheduleService] Playlist readiness: $isReady, downloaded: $finalDownloadedCount',
      );

      if (isReady && finalDownloadedCount >= 2) {
        // Плейлист готов - устанавливаем и начинаем воспроизведение
        debugPrint(
          '[ScheduleService] Playlist ready, setting in audio service',
        );
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for schedule switch: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);

        // ВАЖНО: Ждем установки трека перед уведомлением UI
        // Это гарантирует, что currentTrack будет доступен в UI
        int trackWaitAttempts = 0;
        const maxTrackWaitAttempts = 30; // 3 секунды максимум
        while (_audioService.currentTrack == null &&
            trackWaitAttempts < maxTrackWaitAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
          trackWaitAttempts++;
        }

        // Логируем информацию о новом плейлисте
        debugPrint('[ScheduleService] ✅ PLAYLIST SET SUCCESSFULLY');
        debugPrint('[ScheduleService] 🎵 NEW PLAYLIST: ${playlist.name}');
        debugPrint(
          '[ScheduleService] 🎲 RANDOM LIMIT: Will be generated by AudioService',
        );
        if (_audioService.currentTrack != null) {
          debugPrint(
            '[ScheduleService] ✅ Current track initialized: ${_audioService.currentTrack!.title}',
          );
        } else {
          debugPrint(
            '[ScheduleService] ⚠️ Current track not initialized after setPlaylist',
          );
        }

        // ВАЖНО: Уведомляем UI об изменении плейлиста и трека
        notifyListeners();

        // Уведомляем AppProvider о переключении плейлиста по расписанию
        if (onPlaylistSwitchedBySchedule != null) {
          try {
            debugPrint(
              '[ScheduleService] Calling onPlaylistSwitchedBySchedule callback',
            );
            onPlaylistSwitchedBySchedule?.call();
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error calling onPlaylistSwitchedBySchedule: $e',
            );
          }
        }

        // ВАЖНО: Автоматически воспроизводим после переключения плейлистов для естественности
        // Это нужно чтобы трек начал играть после установки нового плейлиста
        debugPrint(
          '[ScheduleService] Auto-playing after playlist switch for natural flow',
        );
        await _audioService.play(
          true,
        ); // Используем быстрый режим для плавности
      } else {
        // Плейлист не готов - проверяем офлайн режим
        final connectivityResult = await Connectivity().checkConnectivity();

        if (connectivityResult.contains(ConnectivityResult.none)) {
          // Офлайн режим - проверяем кеш
          debugPrint('[ScheduleService] Offline mode, checking cache');

          // Обновляем счетчик скачанных треков перед проверкой
          await _updatePlaylistDownloadProgress(playlist.id);
          final cachedDownloadedCount = getPlaylistDownloadedCount(playlist.id);

          if (cachedDownloadedCount > 0) {
            // Есть скачанные треки - устанавливаем плейлист и начинаем воспроизведение
            debugPrint(
              '[ScheduleService] Found cached tracks, setting playlist',
            );
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for offline schedule: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Проверяем, должен ли плеер автоматически воспроизводиться
            // ВАЖНО: НЕ вызываем play() здесь, чтобы избежать двойной инициализации
            debugPrint(
              '[ScheduleService] Offline playlist set successfully, ready for playback',
            );
          } else {
            // Нет скачанных треков - показываем ошибку
            debugPrint('[ScheduleService] No cached tracks available');
            _notificationController.add('no_cached_tracks');
          }
        } else {
          // Есть интернет - начинаем прогрессивное скачивание
          debugPrint('[ScheduleService] Starting progressive download');
          await startProgressiveDownload(playlist);

          // Обновляем счетчик скачанных треков после скачивания
          await _updatePlaylistDownloadProgress(playlist.id);
          final onlineDownloadedCount = getPlaylistDownloadedCount(playlist.id);

          // Если есть хотя бы один скачанный трек, начинаем воспроизведение
          if (onlineDownloadedCount > 0) {
            debugPrint(
              '[ScheduleService] Starting playback with available tracks',
            );
            // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
            final shuffledTracks = _playlistShuffledTracks[playlist.id];
            if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
              _audioService.setShuffledTracks(shuffledTracks);
              debugPrint(
                '[ScheduleService] Set shuffled tracks for online schedule: ${shuffledTracks.length} tracks',
              );
            }
            await _audioService.setPlaylist(playlist, useExistingShuffle: true);

            // ВАЖНО: Проверяем, должен ли плеер автоматически воспроизводиться
            if (_audioService.shouldAutoPlay) {
              debugPrint(
                '[ScheduleService] Auto-playing online playlist switch (was playing)',
              );
              await _audioService.play();
            } else {
              debugPrint(
                '[ScheduleService] Not auto-playing online playlist switch (was paused)',
              );
            }
          }
        }
      }
    } else {
      debugPrint('[ScheduleService] No playlist, pausing audio');
      _audioService.pause();
    }

    notifyListeners();
  }

  // Проверка и обновление прогресса скачивания плейлиста (только в офлайн режиме)
  Future<void> _updatePlaylistDownloadProgress(int playlistId) async {
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    if (playlist.id == -1) return;

    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    final isOffline = connectivityResult.contains(ConnectivityResult.none);

    // debugPrint(
    //   '[ScheduleService] Checking playlist progress - offline: $isOffline',
    // );

    // В онлайн режиме пересчитываем счетчик на основе реально скачанных треков
    if (!isOffline) {
      debugPrint(
        '[ScheduleService] Online mode - recalculating count from actual tracks',
      );

      int downloadedCount = 0;
      List<Track> updatedTracks = [];

      for (final track in playlist.tracks) {
        // Проверяем, есть ли локальный файл
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          final file = File(track.localPath!);
          if (await file.exists() && await file.length() > 0) {
            downloadedCount++;
            updatedTracks.add(track);
            continue;
          }
        }

        // Если локального файла нет, проверяем кеш
        CachedTrack? cachedTrack;
        try {
          cachedTrack = await _cacheService.loadCachedTrack(track.id);
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error loading cached track ${track.id}: $e',
          );
        }

        if (cachedTrack != null && await cachedTrack.hasAudio()) {
          downloadedCount++;
          // Обновляем локальный путь в треке
          final updatedTrack = Track(
            id: track.id,
            title: track.title,
            artist: track.artist,
            url: track.url,
            localPath: cachedTrack.audioPath,
            coverUrl: track.coverUrl,
            localCoverPath: cachedTrack.coverPath,
            duration: track.duration,
          );
          updatedTracks.add(updatedTrack);
        } else {
          updatedTracks.add(track);
        }
      }

      // Обновляем треки в плейлисте
      final playlistIndex = _playlists.indexWhere((p) => p.id == playlistId);
      if (playlistIndex != -1) {
        _playlists[playlistIndex] = Playlist(
          id: playlist.id,
          name: playlist.name,
          startTime: playlist.startTime,
          endTime: playlist.endTime,
          days: playlist.days,
          startDate: playlist.startDate,
          endDate: playlist.endDate,
          tracks: updatedTracks,
        );
      }

      // Обновляем счетчик скачанных треков
      _playlistDownloadedCount[playlistId] = downloadedCount;

      debugPrint(
        '[ScheduleService] Recalculated downloaded count: $downloadedCount/${playlist.tracks.length}',
      );

      // Уведомляем об обновлении прогресса
      if (!_downloadProgressController.isClosed) {
        _downloadProgressController.add(Map.from(_playlistDownloadedCount));
      }
      notifyListeners();
      return;
    }

    int downloadedCount = 0;
    List<Track> updatedTracks = [];

    for (final track in playlist.tracks) {
      // Проверяем кешированный трек в новой системе
      CachedTrack? cachedTrack;
      try {
        cachedTrack = await _cacheService.loadCachedTrack(track.id);
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error loading cached track ${track.id}: $e',
        );
      }

      String? localPath;
      String? localCoverPath;

      if (cachedTrack != null) {
        debugPrint(
          '[ScheduleService] Found cached track ${track.id}: ${cachedTrack.title}',
        );
        // Используем данные из кешированного трека
        if (await cachedTrack.hasAudio()) {
          localPath = cachedTrack.audioPath;
          downloadedCount++;
          debugPrint('[ScheduleService] Cached audio path: $localPath');
        }
        if (await cachedTrack.hasCover()) {
          localCoverPath = cachedTrack.coverPath;
          debugPrint('[ScheduleService] Cached cover path: $localCoverPath');
        }
      } else {
        debugPrint('[ScheduleService] No cached track found for ${track.id}');
        // Fallback к старой системе для совместимости
        if (track.localPath != null && track.localPath!.isNotEmpty) {
          final file = File(track.localPath!);
          if (await file.exists() && await file.length() > 0) {
            localPath = track.localPath;
            downloadedCount++;
          }
        }

        // Если нет локального пути, пытаемся найти файл по стандартному пути
        if (localPath == null) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final filePath = join(dir.path, 'audio_cache', '${track.id}.mp3');
            final file = File(filePath);

            if (await file.exists() && await file.length() > 0) {
              localPath = filePath;
              downloadedCount++;
            }
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error checking file for track ${track.id}: $e',
            );
          }
        }

        // Проверяем, есть ли локальная обложка
        localCoverPath = track.localCoverPath;
        if (localCoverPath == null || localCoverPath.isEmpty) {
          try {
            final dir = await getApplicationDocumentsDirectory();
            final coverPath = join(dir.path, 'cover_cache', '${track.id}.jpg');
            final coverFile = File(coverPath);
            if (await coverFile.exists()) {
              localCoverPath = coverPath;
            }
          } catch (e) {
            debugPrint(
              '[ScheduleService] Error checking cover for track ${track.id}: $e',
            );
          }
        }
      }

      // Создаем обновленный трек с правильным локальным путем И обложкой
      final updatedTrack = Track(
        id: track.id,
        title: track.title,
        artist: track.artist,
        url: track.url,
        localPath: localPath,
        coverUrl: track.coverUrl,
        localCoverPath: localCoverPath,
        duration: track.duration,
      );

      updatedTracks.add(updatedTrack);
    }

    // Обновляем треки в плейлисте
    final playlistIndex = _playlists.indexWhere((p) => p.id == playlistId);
    if (playlistIndex != -1) {
      _playlists[playlistIndex] = Playlist(
        id: playlist.id,
        name: playlist.name,
        startTime: playlist.startTime,
        endTime: playlist.endTime,
        days: playlist.days,
        startDate: playlist.startDate,
        endDate: playlist.endDate,
        tracks: updatedTracks,
      );
    }

    // Обновляем счетчик скачанных треков
    _playlistDownloadedCount[playlistId] = downloadedCount;

    // Уведомляем об обновлении прогресса
    if (!_downloadProgressController.isClosed) {
      _downloadProgressController.add(Map.from(_playlistDownloadedCount));
    }

    // Проверяем готовность к воспроизведению (минимум 2 трека)
    final isReady = downloadedCount >= 2;
    final wasReady = _playlistReadyToPlay[playlistId] ?? false;
    _playlistReadyToPlay[playlistId] = isReady;

    // Если плейлист стал готовым, уведомляем об этом
    if (isReady && !wasReady) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} became ready with $downloadedCount tracks',
      );
      _notificationController.add('playlist_ready');
    }

    debugPrint(
      '[ScheduleService] Updated progress for playlist ${playlist.name}: $downloadedCount/${playlist.tracks.length}',
    );
  }

  // Проверка готовности плейлиста к воспроизведению
  Future<void> _checkPlaylistReadiness(Playlist playlist) async {
    // ВАЖНО: НЕ сбрасываем флаг готовности, если плейлист уже готов
    // Это предотвращает сброс состояния кнопок при переключении
    final wasAlreadyReady = _playlistReadyToPlay[playlist.id] ?? false;
    if (!wasAlreadyReady) {
      _playlistReadyToPlay[playlist.id] = false;
      debugPrint(
        '[ScheduleService] Reset playlist readiness flag for ${playlist.name}',
      );
    } else {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} was already ready, keeping flag',
      );
    }

    // Проверяем, полностью ли загружен плейлист
    final isFullyDownloaded = await isPlaylistFullyDownloaded(playlist);

    if (isFullyDownloaded) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is fully downloaded',
      );
      // Помечаем как готовый к воспроизведению
      _playlistReadyToPlay[playlist.id] = true;
      notifyListeners();

      // Уведомляем что плейлист готов
      _notificationController.add('playlist_ready');

      // Устанавливаем плейлист в аудиосервис если это активный плейлист
      if (_currentActivePlaylist?.id == playlist.id) {
        // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
        final shuffledTracks = _playlistShuffledTracks[playlist.id];
        if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
          _audioService.setShuffledTracks(shuffledTracks);
          debugPrint(
            '[ScheduleService] Set shuffled tracks for ready playlist: ${shuffledTracks.length} tracks',
          );
        }
        await _audioService.setPlaylist(playlist, useExistingShuffle: true);
      }

      // Инициализируем рекламу после готовности плеера
      initializeCommercialsIfReady();

      // ВАЖНО: Вызываем callback для AppProvider о готовности с 2 треками
      // даже если плейлист был готов с самого начала
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback (already ready)',
      );
      onPlaylistReadyWithTwoTracks?.call();
    } else {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} needs progressive download',
      );

      // Проверяем, готов ли плейлист к воспроизведению (минимум 2 трека)
      final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
      if (downloadedCount >= 2) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} is ready to play (has $downloadedCount tracks)',
        );
        // Помечаем как готовый к воспроизведению
        _playlistReadyToPlay[playlist.id] = true;
        notifyListeners();

        // Уведомляем что плейлист готов
        _notificationController.add('playlist_ready');

        // Устанавливаем плейлист в аудиосервис если это активный плейлист
        if (_currentActivePlaylist?.id == playlist.id) {
          // ВАЖНО: Устанавливаем перемешанные треки перед setPlaylist
          final shuffledTracks = _playlistShuffledTracks[playlist.id];
          if (shuffledTracks != null && shuffledTracks.isNotEmpty) {
            _audioService.setShuffledTracks(shuffledTracks);
            debugPrint(
              '[ScheduleService] Set shuffled tracks for final ready playlist: ${shuffledTracks.length} tracks',
            );
          }
          await _audioService.setPlaylist(playlist, useExistingShuffle: true);
        }

        // Инициализируем рекламу после готовности плеера
        initializeCommercialsIfReady();

        // Вызываем callback для AppProvider о готовности с 2 треками
        // ВАЖНО: вызываем всегда, не только для активного плейлиста
        onPlaylistReadyWithTwoTracks?.call();
      } else {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} needs more tracks (has $downloadedCount tracks)',
        );
        // Помечаем как не готовый к воспроизведению
        _playlistReadyToPlay[playlist.id] = false;
        notifyListeners();

        // Запускаем прогрессивную загрузку только для активного плейлиста
        if (_currentActivePlaylist?.id == playlist.id) {
          debugPrint(
            '[ScheduleService] Starting progressive download for active playlist ${playlist.name}',
          );
          await startProgressiveDownload(playlist);
        } else {
          debugPrint(
            '[ScheduleService] Skipping progressive download for ${playlist.name} - not active',
          );
        }
      }
    }
  }

  // Синхронизация плейлистов
  Future<void> _syncPlaylists() async {
    if (_authCode == null) return;

    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) return;

    try {
      // Загружаем новые плейлисты с сервера
      await _loadPlaylistsFromApi();

      // Также подтягиваем настройки воспроизведения
      if (_authCode != null) {
        final setting = await _apiService.getSongIsRandomSetting(_authCode!);
        if (setting != null) {
          await _applySongRandomSetting(
            setting,
            source: 'sync',
          );
        }
      }

      // УБРАНО: Автоматическое переключение плейлистов при синхронизации
      // Синхронизация теперь только обновляет данные, но не переключает плейлисты
      debugPrint(
        '[ScheduleService] Playlists synced, but not switching automatically',
      );
    } catch (e) {
      debugPrint('[ScheduleService] Ошибка синхронизации: $e');
      // Ошибка синхронизации - продолжаем работать с кэшем
    }
  }

  // Получение всех активных плейлистов для текущего времени
  List<Playlist> getAllActivePlaylists([DateTime? time]) {
    final now = time ?? getNowSynced();
    debugPrint('[ScheduleService] ===== CHECKING ACTIVE PLAYLISTS =====');
    debugPrint(
      '[ScheduleService] Current time: ${now.toString()} (${now.weekday}, ${now.hour}:${now.minute.toString().padLeft(2, '0')})',
    );
    debugPrint('[ScheduleService] Total playlists: ${_playlists.length}');

    final activePlaylists = <Playlist>[];

    for (final playlist in _playlists) {
      // debugPrint(
      //   '[ScheduleService] Checking playlist: ${playlist.name} (ID: ${playlist.id})',
      // );
      // debugPrint(
      //   '[ScheduleService] - Start time: ${playlist.startTime}, End time: ${playlist.endTime}',
      // );
      // debugPrint(
      //   '[ScheduleService] - Start date: ${playlist.startDate}, End date: ${playlist.endDate}',
      // );
      // debugPrint('[ScheduleService] - Days: ${playlist.days}');
      // debugPrint(
      //   '[ScheduleService] - Current weekday (API format): ${now.weekday - 1}',
      // );

      // Детальное логирование для отладки
      final currentMinutes = now.hour * 60 + now.minute;
      final startMinutes = _timeToMinutesForCheck(playlist.startTime);
      final endMinutes = _timeToMinutesForCheck(playlist.endTime);

      final isActive = playlist.isActiveAt(now);
      if (isActive) {
        activePlaylists.add(playlist);
        debugPrint(
          '[ScheduleService] ✓ ${playlist.name} is ACTIVE: time=$currentMinutes (${now.hour}:${now.minute.toString().padLeft(2, '0')}), start=$startMinutes (${playlist.startTime}), end=$endMinutes (${playlist.endTime})',
        );
      } else {
        // Детальная проверка причин
        int currentMinutes = now.hour * 60 + now.minute;
        int startMinutes = _timeToMinutesForCheck(playlist.startTime);
        int endMinutes = _timeToMinutesForCheck(playlist.endTime);
        bool timeMatch;
        if (endMinutes > startMinutes) {
          timeMatch =
              currentMinutes >= startMinutes && currentMinutes < endMinutes;
        } else {
          timeMatch =
              currentMinutes >= startMinutes || currentMinutes < endMinutes;
        }

        DateTime? startDate;
        DateTime? endDate;
        bool dateMatch = true;
        try {
          startDate = _parseDateForCheck(playlist.startDate);
          endDate = _parseDateForCheck(playlist.endDate);
          // ВАЖНО: end date включает ВЕСЬ день
          endDate = DateTime(endDate.year, endDate.month, endDate.day, 23, 59, 59);
          if (endDate.isBefore(startDate)) {
            final temp = startDate;
            startDate = endDate;
            endDate = temp;
          }
          dateMatch = !now.isBefore(startDate) && !now.isAfter(endDate);
        } catch (e) {
          debugPrint('[ScheduleService] Error parsing dates: $e');
        }

        int weekdayApi = now.weekday - 1; // Mon=0, Tue=1, ..., Sun=6
        bool dayMatch = playlist.days.contains(weekdayApi);

        debugPrint('[ScheduleService] ✗ ${playlist.name} is NOT ACTIVE:');
        debugPrint(
          '[ScheduleService]   - Time match: $timeMatch (current: $currentMinutes, start: $startMinutes, end: $endMinutes)',
        );
        debugPrint(
          '[ScheduleService]   - Date match: $dateMatch (start: ${startDate?.toString() ?? "N/A"}, end: ${endDate?.toString() ?? "N/A"})',
        );
        debugPrint(
          '[ScheduleService]   - Day match: $dayMatch (weekday: $weekdayApi, playlist days: ${playlist.days})',
        );
      }
    }

    debugPrint(
      '[ScheduleService] Found ${activePlaylists.length} active playlists',
    );
    for (final playlist in activePlaylists) {
      debugPrint('[ScheduleService] - Active: ${playlist.name}');
    }
    debugPrint(
      '[ScheduleService] ===== ACTIVE PLAYLISTS CHECK COMPLETED =====',
    );

    return activePlaylists;
  }

  // Вспомогательные методы для проверки
  int _timeToMinutesForCheck(String time) {
    try {
      final parts = time.split(':');
      return int.parse(parts[0]) * 60 + int.parse(parts[1]);
    } catch (e) {
      debugPrint('[ScheduleService] Error parsing time "$time": $e');
      return 0;
    }
  }

  DateTime _parseDateForCheck(String date) {
    try {
      // Формат: dd.MM.yyyy
      final parts = date.split('.');
      return DateTime(
        int.parse(parts[2]),
        int.parse(parts[1]),
        int.parse(parts[0]),
      );
    } catch (e) {
      debugPrint('[ScheduleService] Error parsing date "$date": $e');
      return DateTime.now();
    }
  }

  // Получение активного плейлиста для текущего времени (для обратной совместимости)
  Playlist? getActivePlaylistForTime(DateTime time) {
    for (final playlist in _playlists) {
      if (playlist.isActiveAt(time)) {
        return playlist;
      }
    }
    return null;
  }

  // Создание объединенного списка треков из всех активных плейлистов (УДАЛЕНО - больше не используется)
  // List<Track> createCombinedTrackList([DateTime? time]) { ... } - УДАЛЕНО

  /// Конвертация времени в минуты
  int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  // Получение следующего плейлиста
  Playlist? getNextPlaylist() {
    final now = getNowSynced();
    final currentMinutes = now.hour * 60 + now.minute;

    // Сортируем плейлисты по времени начала
    final sortedPlaylists = List<Playlist>.from(_playlists)
      ..sort(
        (a, b) =>
            _timeToMinutes(a.startTime).compareTo(_timeToMinutes(b.startTime)),
      );

    // Ищем следующий плейлист
    for (Playlist playlist in sortedPlaylists) {
      final playlistStartMinutes = _timeToMinutes(playlist.startTime);
      if (playlistStartMinutes > currentMinutes) {
        return playlist;
      }
    }

    // Если нет следующего сегодня, возвращаем первый завтра
    return sortedPlaylists.isNotEmpty ? sortedPlaylists.first : null;
  }

  // Очистка ресурсов
  @override
  void dispose() {
    _isDisposed = true;
    _isDownloading = false;
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel(); // Отменяем таймер проверки плейлистов
    _stopMegaPlaylistUpdateTimer(); // Останавливаем таймер мега-плейлиста
    _downloadProgressController.close();
    _notificationController.close();
    _audioService.dispose();
    _playerStateSubscription?.cancel();
    _connectivitySubscription?.cancel();
    super.dispose();
  }

  // Принудительная синхронизация с очисткой кеша (для полного обновления)
  Future<void> forceSync() async {
    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      return;
    }

    // Очищаем кеш плейлистов для принудительной загрузки из API
    await _cacheService.clearCache();

    // Очищаем текущие плейлисты
    _playlists = [];
    notifyListeners();

    await _syncPlaylists();
  }

  // Обновление данных с API без очистки кеша (для кнопки "Обновить")
  Future<void> refreshData() async {
    // Проверяем интернет соединение
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[ScheduleService] No internet connection, skipping refresh');
      return;
    }

    debugPrint('[ScheduleService] ===== REFRESH DATA STARTED =====');
    debugPrint(
      '[ScheduleService] Refreshing data from API without clearing cache...',
    );
    debugPrint(
      '[ScheduleService] Current playlists count: ${_playlists.length}',
    );

    try {
      // Сохраняем старые плейлисты для сравнения
      final oldPlaylists = List<Playlist>.from(_playlists);
      final oldPlaylistsCount = oldPlaylists.length;

      debugPrint('[ScheduleService] Old playlists count: $oldPlaylistsCount');

      // Загружаем свежие данные с API
      debugPrint('[ScheduleService] Calling _loadPlaylistsFromApi...');
      await _loadPlaylistsFromApi();

      final newPlaylistsCount = _playlists.length;
      debugPrint('[ScheduleService] New playlists count: $newPlaylistsCount');

      // Проверяем, изменились ли плейлисты
      final hasChanges = _comparePlaylists(oldPlaylists, _playlists);
      debugPrint('[ScheduleService] Playlists changed: $hasChanges');

      if (hasChanges) {
        debugPrint('[ScheduleService] Playlists were updated from server');
      } else {
        debugPrint('[ScheduleService] No changes detected in playlists');
      }

      debugPrint('[ScheduleService] ===== REFRESH DATA COMPLETED =====');
    } catch (e) {
      debugPrint('[ScheduleService] Error refreshing data: $e');
      debugPrint('[ScheduleService] ===== REFRESH DATA FAILED =====');
      // Пробрасываем ошибку вверх для обработки в AppProvider
      rethrow;
    }
  }

  // Проверка авторизации
  bool get isAuthenticated => _authCode != null;

  Future<void> authorize(String code) async {
    if (_isDisposed) return;

    _authCode = code;
    await _loadPlaylistsFromApi();

    // Начинаем прогрессивную загрузку активного плейлиста
    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != null) {
      await startProgressiveDownload(activePlaylist);

      // Устанавливаем плейлист в аудиосервис
      await _audioService.setPlaylist(activePlaylist);

      // Начинаем воспроизведение ТОЛЬКО если пользователь не поставил на паузу
      if (!_audioService.isPausedByUser) {
        await _audioService.play();
      } else {
        debugPrint(
          '[ScheduleService] Skipping auto-play after playlist switch - user has paused playback',
        );
      }
    }

    notifyListeners();
  }

  Future<void> logout() async {
    debugPrint('[ScheduleService] Logout called - stopping all processes');

    _isDisposed = true;
    _isDownloading = false;
    _isDownloadPaused = true;
    _authCode = null;
    _playlists = [];
    _currentActivePlaylist = null;
    _currentDownloadingPlaylist = null;
    _currentDownloadingTrackIndex = 0;

    // Очищаем все данные
    _playlistDownloadedCount.clear();
    _playlistReadyToPlay.clear();
    _playlistShuffledTracks.clear();
    _megaPlaylistTracks.clear(); // Очищаем мега-плейлист
    _pendingMegaPlaylistTracks = null; // Очищаем отложенное обновление
    _pendingNewPlaylist = null; // Очищаем отложенный новый плейлист
    _pendingNewActivePlaylists = null; // Очищаем отложенные активные плейлисты
    _trackIdToPlaylistName.clear(); // Очищаем маппинг треков

    // Останавливаем все таймеры
    _scheduleTimer?.cancel();
    _syncTimer?.cancel();
    _cacheStatusTimer?.cancel();
    _playlistCheckTimer?.cancel();

    // Отменяем подписку на connectivity
    _connectivitySubscription?.cancel();

    // ВАЖНО: Останавливаем аудиосервис АСИНХРОННО и ждем завершения
    debugPrint('[ScheduleService] Stopping audio service...');
    await audioService.stop();
    // Очищаем все треки из аудиосервиса при logout
    audioService.clearAllTracks();
    debugPrint(
      '[ScheduleService] Audio service stopped and cleared successfully',
    );

    // Останавливаем CommercialService
    if (_commercialService != null) {
      debugPrint('[ScheduleService] Stopping CommercialService...');
      await _commercialService!.clearCache();
      _commercialsInitialized = false;
    }

    // Очищаем кеш треков при logout
    try {
      debugPrint('[ScheduleService] Clearing cache during logout...');
      await _cacheService.clearCache();
      debugPrint('[ScheduleService] Cache cleared successfully');
    } catch (e) {
      debugPrint('[ScheduleService] Error clearing cache: $e');
    }

    // НЕ закрываем контроллеры здесь - они могут понадобиться после logout
    // Закрываем только при dispose()
    // _downloadProgressController.close();
    // _notificationController.close();

    debugPrint('[ScheduleService] All processes stopped, logout completed');
    notifyListeners();
  }

  Future<void> loadFromCache() async {
    debugPrint('[ScheduleService] loadFromCache called');
    _playlists = await _cacheService.getCachedPlaylists();
    debugPrint(
      '[ScheduleService] Loaded ${_playlists.length} playlists from cache',
    );

    // Устанавливаем активный плейлист по расписанию
    final now = getNowSynced();
    final activePlaylist = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .firstOrNull;

    if (activePlaylist != null) {
      _currentActivePlaylist = activePlaylist;
      // Обновляем список активных плейлистов в AudioPlayerService
      _audioService.updateActivePlaylists([activePlaylist]);
      debugPrint(
        '[ScheduleService] Set active playlist from cache: ${activePlaylist.name}',
      );

      // Проверяем готовность активного плейлиста
      await _checkPlaylistReadiness(activePlaylist);
    }

    notifyListeners();
  }

  /// Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) async {
    if (playlist.tracks.isEmpty) return true;

    int downloadedCount = 0;
    for (final track in playlist.tracks) {
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        // Проверяем, что файл действительно существует
        final file = File(track.localPath!);
        if (await file.exists() && await file.length() > 0) {
          downloadedCount++;
        }
      }
    }

    return downloadedCount == playlist.tracks.length;
  }

  /// Возвращает только полностью скачанные плейлисты
  Future<List<Playlist>> getFullyDownloadedPlaylists() async {
    List<Playlist> result = [];
    for (final playlist in _playlists) {
      if (await isPlaylistFullyDownloaded(playlist)) {
        result.add(playlist);
      }
    }
    return result;
  }

  Future<void> syncNtpTime() async {
    try {
      final localTime = DateTime.now();
      final localUtc = localTime.toUtc();

      // Получаем «сырое» время от NTP и принудительно переводим его в UTC,
      // чтобы исключить влияние локального часового пояса устройства.
      final ntpRaw = await NTP.now();
      final ntpUtcTime = ntpRaw.toUtc();

      // Сохраняем дельту между локальным UTC и NTP UTC
      _serverTimeDelta = ntpUtcTime.difference(localUtc);

      // Для логов отображаем текущее серверное время (Алматы, UTC+5).
      final serverLocalTime = ntpUtcTime.add(
        Duration(hours: TimezoneService.serverUtcOffset),
      );
      debugPrint('[NTP] Local device time: $localTime');
      debugPrint('[NTP] Local device time (UTC): $localUtc');
      debugPrint('[NTP] NTP raw time: $ntpRaw (isUtc=${ntpRaw.isUtc})');
      debugPrint('[NTP] Interpreted UTC time: $ntpUtcTime');
      debugPrint(
        '[NTP] Server local time (UTC+${TimezoneService.serverUtcOffset}): $serverLocalTime',
      );
      debugPrint('[NTP] Delta (server - local): $_serverTimeDelta');
      debugPrint('[NTP] Synced UTC time: ${localUtc.add(_serverTimeDelta!)}');

      TimezoneService.logTimezoneInfo();
    } catch (e) {
      debugPrint('[NTP] Error syncing time: $e');
      _serverTimeDelta = null;
    }
  }

  DateTime getNowSynced() {
    final localTime = DateTime.now();
    final localUtc = localTime.toUtc();

    // Если NTP синхронизация не удалась, используем TimezoneService
    if (_serverTimeDelta == null) {
      final serverTime = TimezoneService.getServerTime();
      debugPrint(
        '[ScheduleService] Using TimezoneService: local=$localTime, server=$serverTime',
      );
      return serverTime;
    }

    // Используем NTP синхронизированное время
    final syncedUtc = localUtc.add(_serverTimeDelta!);
    final serverTime = syncedUtc.add(
      Duration(hours: TimezoneService.serverUtcOffset),
    );
    debugPrint(
      '[ScheduleService] Using NTP synced time: local=$localTime, localUtc=$localUtc, delta=$_serverTimeDelta, syncedServer=$serverTime',
    );
    return serverTime;
  }

  // Запуск предварительной загрузки в фоне (не блокирует UI)
  void _preloadAllPlaylistsInBackground() {
    // Запускаем в фоне, не ждем завершения
    preloadAllPlaylists().catchError((error) {
      debugPrint('[ScheduleService] Background preload error: $error');
    });
  }

  // Предварительная загрузка первых 2 треков ВСЕХ плейлистов (не только активных)
  Future<void> preloadAllPlaylists() async {
    if (_isDisposed) {
      debugPrint('[ScheduleService] Cannot preload - service is disposed');
      return;
    }

    debugPrint(
      '[ScheduleService] Starting preload of ALL playlists (2 tracks each)...',
    );

    // Проверяем интернет
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[ScheduleService] No internet connection, cannot preload');
      return;
    }

    // ВАЖНО: Загружаем первые 2 трека для ВСЕХ плейлистов (не только активных)
    // чтобы при переключении плейлиста по расписанию там уже были треки
    // ВАЖНО: НЕ устанавливаем _isDownloading, чтобы не блокировать последовательное скачивание
    for (final playlist in _playlists) {
      // ВАЖНО: Проверяем интернет перед каждой итерацией цикла
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] Internet connection lost during preload, stopping preload',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        break; // Прерываем цикл, но продолжаем воспроизведение из кеша
      }

      if (playlist.tracks.isEmpty) {
        debugPrint('[ScheduleService] Skipping ${playlist.name} - no tracks');
        continue;
      }

      try {
        await _preloadPlaylistFirstTracksForAll(playlist);
        // Обновляем прогресс скачивания для плейлиста
        await _updatePlaylistDownloadProgress(playlist.id);
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${playlist.name}: $e');
      }
    }

    debugPrint('[ScheduleService] Preload completed for all playlists');

    // ВАЖНО: Гарантируем, что флаги скачивания сброшены после предзагрузки
    // чтобы последовательное скачивание могло начаться
    _isDownloading = false;
    _currentDownloadingPlaylist = null;
    debugPrint(
      '[ScheduleService] Reset download flags after preload completion',
    );

    // Обновляем мега-плейлист после предзагрузки
    try {
      await _updateMegaPlaylist();
      debugPrint(
        '[ScheduleService] Mega playlist updated after preload: ${_megaPlaylistTracks.length} tracks',
      );
    } catch (e) {
      debugPrint(
        '[ScheduleService] Error updating mega playlist after preload: $e',
      );
    }
  }

  // Предварительная загрузка первых 2 треков конкретного плейлиста (для ВСЕХ плейлистов)
  Future<void> _preloadPlaylistFirstTracksForAll(Playlist playlist) async {
    if (playlist.tracks.isEmpty) {
      debugPrint('[ScheduleService] Playlist ${playlist.name} has no tracks');
      return;
    }

    debugPrint(
      '[ScheduleService] Preloading first 2 tracks for ${playlist.name} (all playlists mode)',
    );

    // Перемешиваем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // ВАЖНО: Скачиваем ровно 2 НОВЫХ трека (не пропускаем уже скачанные)
    // Сначала проверяем, сколько уже скачано
    await _updatePlaylistDownloadProgress(playlist.id);
    final alreadyDownloaded = _playlistDownloadedCount[playlist.id] ?? 0;
    final needToDownload = (2 - alreadyDownloaded).clamp(0, 2);

    debugPrint(
      '[ScheduleService] Already downloaded: $alreadyDownloaded, need to download: $needToDownload',
    );

    if (needToDownload <= 0) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} already has 2+ tracks, skipping preload',
      );
      return;
    }

    // Скачиваем только недостающие треки (пропускаем уже скачанные)
    int downloadedCount = 0;
    int trackIndex = 0;

    while (downloadedCount < needToDownload &&
        trackIndex < shuffledTracks.length) {
      // ВАЖНО: Проверяем интернет перед каждой итерацией скачивания
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] Internet connection lost during preload, stopping preload for ${playlist.name}',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        break; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      final track = shuffledTracks[trackIndex];
      trackIndex++;

      // Проверяем, не скачан ли уже трек
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        debugPrint(
          '[ScheduleService] Track ${track.title} already cached, skipping',
        );
        continue;
      }

      try {
        debugPrint(
          '[ScheduleService] Preloading track ${downloadedCount + 1}/$needToDownload: ${track.title}',
        );
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null) {
          downloadedCount++;
          debugPrint(
            '[ScheduleService] Successfully preloaded: ${track.title} ($downloadedCount/$needToDownload)',
          );

          // Обновляем локальный путь в треке
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Обновляем трек в списке по индексу
          final actualIndex = shuffledTracks.indexOf(track);
          if (actualIndex != -1) {
            shuffledTracks[actualIndex] = updatedTrack;
          }
        } else {
          debugPrint('[ScheduleService] Failed to preload: ${track.title}');
        }
      } catch (e) {
        debugPrint('[ScheduleService] Error preloading ${track.title}: $e');
      }
    }

    // Обновляем прогресс загрузки
    await _updatePlaylistDownloadProgress(playlist.id);

    // ВАЖНО: Если плейлист активен, обновляем мега-плейлист
    // чтобы новые треки были доступны для воспроизведения
    final now = getNowSynced();
    if (playlist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Preload completed for active playlist ${playlist.name}, updating mega playlist',
      );
      _updateMegaPlaylist().then((_) {
        if (_megaPlaylistTracks.isNotEmpty) {
          _audioService.setShuffledTracks(_megaPlaylistTracks);
        }
      }).catchError((e) {
        debugPrint(
          '[ScheduleService] Error updating mega playlist after preload: $e',
        );
      });
    }

    debugPrint('[ScheduleService] Preload completed for ${playlist.name}');
  }

  // Новая логика прогрессивной загрузки
  Future<void> startProgressiveDownload(Playlist playlist) async {
    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot start download - service is disposed',
      );
      return;
    }

    debugPrint(
      '[ScheduleService] startProgressiveDownload called for ${playlist.name}',
    );

    // Сбрасываем флаг готовности плейлиста при начале новой загрузки
    _playlistReadyToPlay[playlist.id] = false;
    debugPrint(
      '[ScheduleService] Reset playlist readiness flag for ${playlist.name}',
    );

    // Проверяем интернет перед началом загрузки
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint(
        '[ScheduleService] No internet connection, cannot start download',
      );
      _notificationController.add('internet_lost');
      return;
    }

    debugPrint(
      '[ScheduleService] Начинаем прогрессивную загрузку для ${playlist.name}',
    );

    // ВАЖНО: Проверяем кеш перед началом скачивания
    await _updatePlaylistDownloadProgress(playlist.id);
    final cachedCount = _playlistDownloadedCount[playlist.id] ?? 0;

    if (cachedCount >= 2) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} already has $cachedCount cached tracks, skipping download',
      );

      // Помечаем плейлист как готовый к воспроизведению
      _playlistReadyToPlay[playlist.id] = true;

      // ВАЖНО: Если плейлист активен, обновляем мега-плейлист
      final now = getNowSynced();
      if (playlist.isActiveAt(now)) {
        debugPrint(
          '[ScheduleService] Active playlist ${playlist.name} has cached tracks, updating mega playlist',
        );
        _updateMegaPlaylist().then((_) {
          if (_megaPlaylistTracks.isNotEmpty) {
            _audioService.setShuffledTracks(_megaPlaylistTracks);
          }
        }).catchError((e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist for cached playlist: $e',
          );
        });
      }

      // Вызываем callback для AppProvider о готовности
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback (cached tracks)',
      );
      onPlaylistReadyWithTwoTracks?.call();

      return;
    }

    debugPrint(
      '[ScheduleService] Only $cachedCount cached tracks, starting progressive download from server',
    );

    // Рандомизируем треки плейлиста
    final shuffledTracks = List<Track>.from(playlist.tracks);
    shuffledTracks.shuffle();
    _playlistShuffledTracks[playlist.id] = shuffledTracks;

    // Передаем перемешанные треки в AudioPlayerService
    _audioService.setShuffledTracks(shuffledTracks);

    _currentDownloadingPlaylist = playlist;
    _currentDownloadingTrackIndex = 0;
    _isDownloading = true;
    _isDownloadPaused = false;

    // Уведомляем AppProvider о начале загрузки
    onDownloadStarted?.call();

    notifyListeners();

    // Если плейлист еще не готов, скачиваем первые 2 трека
    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    debugPrint('[ScheduleService] Current downloaded count: $downloadedCount');

    if (downloadedCount < 2) {
      debugPrint(
        '[ScheduleService] Need to download ${2 - downloadedCount} more tracks',
      );
      // Скачиваем недостающие треки
      for (int i = 0; i < 2 - downloadedCount; i++) {
        if (_currentDownloadingTrackIndex < shuffledTracks.length) {
          await _downloadNextTrack(playlist.id);
        }
      }
    } else {
      debugPrint(
        '[ScheduleService] Playlist already has enough tracks to start',
      );

      // Устанавливаем флаг готовности, так как плейлист уже готов
      _playlistReadyToPlay[playlist.id] = true;
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is ready with $downloadedCount tracks',
      );

      // Уведомляем что плейлист готов
      debugPrint('[ScheduleService] Adding playlist_ready notification');

      // Проверяем, не закрыт ли контроллер
      if (_notificationController.isClosed) {
        debugPrint(
          '[ScheduleService] _notificationController is closed, skipping notification',
        );
      } else {
        try {
          _notificationController.add('playlist_ready');
          debugPrint(
            '[ScheduleService] playlist_ready notification added successfully',
          );
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error adding playlist_ready notification: $e',
          );
        }
      }

      // Вызываем callback для AppProvider о готовности с 2 треками
      // ВАЖНО: вызываем всегда когда плейлист готов
      debugPrint(
        '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback',
      );

      // Проверяем, что сервис не закрыт
      if (_isDisposed) {
        debugPrint(
          '[ScheduleService] Service disposed, skipping onPlaylistReadyWithTwoTracks callback',
        );
        return;
      }

      // Проверяем, что callback не равен null
      if (onPlaylistReadyWithTwoTracks == null) {
        debugPrint(
          '[ScheduleService] onPlaylistReadyWithTwoTracks callback is null, skipping',
        );
        return;
      }

      try {
        debugPrint(
          '[ScheduleService] About to call onPlaylistReadyWithTwoTracks callback',
        );
        onPlaylistReadyWithTwoTracks?.call();
        debugPrint(
          '[ScheduleService] onPlaylistReadyWithTwoTracks callback called successfully',
        );
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error calling onPlaylistReadyWithTwoTracks: $e',
        );
      }

      notifyListeners();
    }
  }

  // Скачивание треков вперед для поддержания буфера
  // Скачивает до 4 треков вперед от текущего воспроизводимого трека
  // ВАЖНО: Работает независимо от последовательного скачивания, не блокирует его
  Future<void> _downloadTrackAhead(int playlistId, int currentTrackId) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Ahead download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    final shuffledTracks = _playlistShuffledTracks[playlistId];
    if (shuffledTracks == null) {
      debugPrint(
        '[ScheduleService] Shuffled tracks not found for playlist $playlistId',
      );
      return;
    }

    // Находим индекс текущего трека в перемешанном списке
    int currentTrackIndex = -1;
    for (int i = 0; i < shuffledTracks.length; i++) {
      if (shuffledTracks[i].id == currentTrackId) {
        currentTrackIndex = i;
        break;
      }
    }

    if (currentTrackIndex == -1) {
      debugPrint('[ScheduleService] Current track not found in shuffled list');
      return;
    }

    // ВАЖНО: Скачиваем несколько треков вперед (2-4 трека), чтобы поддерживать буфер
    // Пока играет 1 трек, должны быть скачаны еще несколько треков
    const tracksAheadToDownload = 4; // Скачиваем до 4 треков вперед
    int downloadedAhead = 0;

    for (int offset = 1; offset <= tracksAheadToDownload; offset++) {
      final targetTrackIndex = currentTrackIndex + offset;

      // Проверяем, не выходим ли за границы списка
      if (targetTrackIndex >= shuffledTracks.length) {
        debugPrint(
          '[ScheduleService] Target track index $targetTrackIndex exceeds playlist length ${shuffledTracks.length}, stopping ahead download',
        );
        break;
      }

      final track = shuffledTracks[targetTrackIndex];

      // ВАЖНО: Проверяем, не скачан ли уже трек через CacheService
      // Это более надежная проверка, которая учитывает валидность файла
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        downloadedAhead++;
        debugPrint(
          '[ScheduleService] Track ${track.title} (index $targetTrackIndex) already cached and valid',
        );
        continue;
      }

      // Также проверяем локальный путь для обратной совместимости
      bool isAlreadyDownloaded = false;
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        final file = File(track.localPath!);
        if (await file.exists()) {
          final fileSize = await file.length();
          // ВАЖНО: Файл должен быть минимум 10 KB (защита от неполных файлов)
          if (fileSize >= 10240) {
            isAlreadyDownloaded = true;
            debugPrint(
              '[ScheduleService] Track ${track.title} (index $targetTrackIndex) already downloaded (size: $fileSize bytes)',
            );
          } else {
            debugPrint(
              '[ScheduleService] Track ${track.title} (index $targetTrackIndex) file too small (incomplete): $fileSize bytes, will re-download',
            );
          }
        }
      }

      // Если трек уже скачан, считаем его в буфере и продолжаем
      if (isAlreadyDownloaded) {
        downloadedAhead++;
        continue;
      }

      // Скачиваем трек только если он еще не скачан
      debugPrint(
        '[ScheduleService] Downloading track ahead ($offset/$tracksAheadToDownload): ${targetTrackIndex + 1}/${shuffledTracks.length}: ${track.title} (current: ${currentTrackIndex + 1})',
      );

      try {
        // ВАЖНО: Проверяем интернет перед скачиванием
        if (!_isOnline) {
          debugPrint(
            '[ScheduleService] No internet connection, stopping ahead download',
          );
          break;
        }

        // Скачиваем трек
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null) {
          downloadedAhead++;
          debugPrint(
            '[ScheduleService] Track ahead downloaded successfully: ${track.title} ($downloadedAhead/$tracksAheadToDownload)',
          );

          // ВАЖНО: Обновляем локальный путь в треке через copyWith
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Заменяем трек в перемешанном списке
          shuffledTracks[targetTrackIndex] = updatedTrack;
          _playlistShuffledTracks[playlistId] = shuffledTracks;

          debugPrint(
            '[ScheduleService] Updated local path for track ahead: ${track.title}',
          );

          // ВАЖНО: Обновляем также трек в основном плейлисте, чтобы _updatePlaylistDownloadProgress правильно пересчитал
          final playlistIndex = _playlists.indexWhere(
            (p) => p.id == playlistId,
          );
          if (playlistIndex != -1) {
            final mainPlaylist = _playlists[playlistIndex];
            final trackIndexInPlaylist = mainPlaylist.tracks.indexWhere(
              (t) => t.id == track.id,
            );
            if (trackIndexInPlaylist != -1) {
              // Обновляем трек в основном плейлисте
              final updatedMainTracks = List<Track>.from(mainPlaylist.tracks);
              updatedMainTracks[trackIndexInPlaylist] = updatedTrack;
              _playlists[playlistIndex] = Playlist(
                id: mainPlaylist.id,
                name: mainPlaylist.name,
                startTime: mainPlaylist.startTime,
                endTime: mainPlaylist.endTime,
                days: mainPlaylist.days,
                startDate: mainPlaylist.startDate,
                endDate: mainPlaylist.endDate,
                tracks: updatedMainTracks,
              );
              debugPrint(
                '[ScheduleService] Updated track in main playlist: ${track.title}',
              );
            }
          }

          // Уведомляем об обновлении сразу после скачивания трека
          notifyListeners();
        } else {
          debugPrint(
            '[ScheduleService] Failed to download track ahead: ${track.title}',
          );
          // Продолжаем скачивание других треков даже если один не скачался
        }
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error downloading track ahead: ${track.title}, error: $e',
        );
        // Продолжаем скачивание других треков даже если один не скачался
      }
    }

    // ВАЖНО: Обновляем прогресс после скачивания всех треков вперед (один раз)
    // Это пересчитает количество скачанных треков и обновит счетчик
    await _updatePlaylistDownloadProgress(playlistId);

    // Уведомляем об обновлении прогресса
    if (!_downloadProgressController.isClosed) {
      _downloadProgressController.add(Map.from(_playlistDownloadedCount));
    }

    final finalDownloadedCount = _playlistDownloadedCount[playlistId] ?? 0;
    debugPrint(
      '[ScheduleService] ✅ Downloaded $downloadedAhead tracks ahead for playlist $playlistId (current track index: $currentTrackIndex, total downloaded: $finalDownloadedCount)',
    );

    notifyListeners();
  }

  // Последовательное скачивание треков из плейлиста (не блокирует другие процессы)
  // ВАЖНО: Этот метод работает независимо и не прерывает другие скачивания
  Future<void> _downloadTracksSequentially(
    Playlist playlist,
    int tracksToDownload,
  ) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Sequential download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    final playlistId = playlist.id;
    final totalCount = playlist.tracks.length;

    // ВАЖНО: Проверяем, не идет ли уже скачивание для этого плейлиста
    // Если идет - ждем немного и проверяем снова, или просто выходим
    if (_isDownloading &&
        !_isDownloadPaused &&
        _currentDownloadingPlaylist?.id == playlistId) {
      debugPrint(
        '[ScheduleService] Download already in progress for ${playlist.name}, waiting before starting new download...',
      );
      // Ждем немного и проверяем снова
      await Future.delayed(const Duration(seconds: 1));
      if (_isDownloading &&
          !_isDownloadPaused &&
          _currentDownloadingPlaylist?.id == playlistId) {
        debugPrint(
          '[ScheduleService] Download still in progress for ${playlist.name}, skipping new download',
        );
        return; // Все еще идет скачивание, не запускаем новое
      }
    }

    int downloadedThisCycle = 0;

    // Устанавливаем флаги только если скачивание не идет
    final wasDownloading = _isDownloading;
    final previousDownloadingPlaylist = _currentDownloadingPlaylist;

    if (!wasDownloading) {
      _currentDownloadingPlaylist = playlist;
      _isDownloading = true;
      _isDownloadPaused = false;
      onDownloadStarted?.call();
    }

    try {
      for (int i = 0; i < tracksToDownload; i++) {
        // ВАЖНО: Проверяем интернет перед каждой итерацией скачивания
        if (!_isOnline) {
          debugPrint(
            '[ScheduleService] Internet connection lost during sequential download, stopping',
          );
          _isDownloadPaused = true;
          _wasDownloadingWhenOffline = true;
          break;
        }

        // Проверяем, не прервали ли нас
        if (_isDisposed) {
          debugPrint(
            '[ScheduleService] Sequential download interrupted - disposed',
          );
          break;
        }

        // Проверяем, не изменился ли плейлист для скачивания (только если мы установили флаги)
        if (!wasDownloading && _currentDownloadingPlaylist?.id != playlistId) {
          debugPrint(
            '[ScheduleService] Download playlist changed during sequential download, stopping',
          );
          break;
        }

        // Обновляем прогресс перед скачиванием
        await _updatePlaylistDownloadProgress(playlistId);
        final currentDownloadedCount =
            _playlistDownloadedCount[playlistId] ?? 0;
        final remaining = totalCount - currentDownloadedCount;

        if (remaining <= 0) {
          debugPrint(
            '[ScheduleService] All tracks downloaded for ${playlist.name}, stopping',
          );
          break;
        }

        debugPrint(
          '[ScheduleService] Downloading track ${i + 1}/$tracksToDownload from ${playlist.name} (sequential, $currentDownloadedCount/$totalCount downloaded, remaining: $remaining)',
        );

        // Скачиваем первый нескачанный трек из текущего плейлиста
        final countBefore = _playlistDownloadedCount[playlistId] ?? 0;
        await _downloadFirstUndownloadedTrack(playlistId);
        downloadedThisCycle++;

        // Обновляем прогресс после каждого скачанного трека
        await _updatePlaylistDownloadProgress(playlistId);
        final newDownloadedCount = _playlistDownloadedCount[playlistId] ?? 0;
        debugPrint(
          '[ScheduleService] Progress updated: ${playlist.name} now has $newDownloadedCount/$totalCount downloaded (was $countBefore)',
        );

        // ВАЖНО: Уведомляем UI после каждого скачанного трека
        if (!_downloadProgressController.isClosed) {
          _downloadProgressController.add(Map.from(_playlistDownloadedCount));
        }
        notifyListeners();
      }

      debugPrint(
        '[ScheduleService] Sequential download cycle completed: downloaded $downloadedThisCycle/$tracksToDownload tracks from ${playlist.name}',
      );

      // Обновляем мега-плейлист после скачивания треков
      try {
        await _updateMegaPlaylist();
        // Обновляем треки в плеере, если нужно
        if (!_audioService.playing) {
          await _audioService.refreshDownloadedTracks();
        }
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error updating mega playlist after sequential download: $e',
        );
      }

      // ВАЖНО: Уведомляем UI об обновлении прогресса после скачивания
      await _updatePlaylistDownloadProgress(playlistId);
      if (!_downloadProgressController.isClosed) {
        _downloadProgressController.add(Map.from(_playlistDownloadedCount));
      }
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[ScheduleService] Error in sequential download for ${playlist.name}: $e',
      );
    } finally {
      // Сбрасываем флаги только если мы их устанавливали
      if (!wasDownloading) {
        _isDownloading = false;
        _currentDownloadingPlaylist = previousDownloadingPlaylist;
      }
    }
  }

  // Скачивание первого нескачанного трека из плейлиста (для балансировки)
  Future<void> _downloadFirstUndownloadedTrack(int playlistId) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    // ВАЖНО: Проверяем интернет перед скачиванием
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, pausing download for playlist $playlistId',
      );
      _isDownloadPaused = true;
      _wasDownloadingWhenOffline = true;
      return;
    }

    // Инициализируем shuffledTracks, если они еще не инициализированы
    var shuffledTracks = _playlistShuffledTracks[playlistId];
    if (shuffledTracks == null || shuffledTracks.isEmpty) {
      debugPrint(
        '[ScheduleService] Shuffled tracks not found for playlist $playlistId, initializing...',
      );
      // Находим плейлист и инициализируем его треки
      final playlist = _playlists.firstWhere(
        (p) => p.id == playlistId,
        orElse: () => Playlist(
          id: -1,
          name: '',
          startTime: '',
          endTime: '',
          days: [],
          startDate: '',
          endDate: '',
          tracks: [],
        ),
      );

      if (playlist.id == -1) {
        debugPrint(
          '[ScheduleService] Playlist $playlistId not found, cannot download',
        );
        return;
      }

      // Инициализируем перемешанные треки
      shuffledTracks = List<Track>.from(playlist.tracks);
      shuffledTracks.shuffle();
      _playlistShuffledTracks[playlistId] = shuffledTracks;
      debugPrint(
        '[ScheduleService] Initialized shuffled tracks for playlist ${playlist.name} (${shuffledTracks.length} tracks)',
      );
    }

    // Находим первый нескачанный трек
    for (int i = 0; i < shuffledTracks.length; i++) {
      final track = shuffledTracks[i];

      // Проверяем, не скачан ли уже трек
      final isCached = await _cacheService.isTrackCached(track.id);
      if (isCached) {
        continue;
      }

      // ВАЖНО: Проверяем интернет перед скачиванием
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] No internet connection, stopping download attempt for ${track.title}',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        return; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      // Нашли нескачанный трек - скачиваем его
      debugPrint(
        '[ScheduleService] Downloading first undownloaded track: ${track.title} (index $i)',
      );

      try {
        final cachedTrack = await _cacheService.downloadSingleTrack(track);

        if (cachedTrack != null && await cachedTrack.hasAudio()) {
          debugPrint(
            '[ScheduleService] Track ${track.title} successfully downloaded for balance',
          );

          // Обновляем прогресс
          await _updatePlaylistDownloadProgress(playlistId);
          if (!_downloadProgressController.isClosed) {
            _downloadProgressController.add(Map.from(_playlistDownloadedCount));
          }

          // Обновляем локальный путь в треке
          final updatedTrack = track.copyWith(
            localPath: cachedTrack.audioPath,
            localCoverPath: cachedTrack.coverPath,
          );

          // Заменяем трек в списке
          shuffledTracks[i] = updatedTrack;

          // ВАЖНО: Если это трек из активного плейлиста, обновляем мега-плейлист
          // чтобы новые треки были доступны для воспроизведения
          final now = getNowSynced();
          final activePlaylists = getAllActivePlaylists(now);
          final isActivePlaylist = activePlaylists.any((p) => p.id == playlistId);
          
          if (isActivePlaylist) {
            debugPrint(
              '[ScheduleService] Track downloaded for active playlist $playlistId, updating mega playlist',
            );
            // Обновляем мега-плейлист в фоне, не блокируя скачивание
            _updateMegaPlaylist().then((_) {
              // Обновляем треки в аудиосервисе после обновления мега-плейлиста
              if (_megaPlaylistTracks.isNotEmpty) {
                _audioService.setShuffledTracks(_megaPlaylistTracks);
              }
            }).catchError((e) {
              debugPrint(
                '[ScheduleService] Error updating mega playlist after track download: $e',
              );
            });
          }

          notifyListeners();
          return; // Успешно скачали один трек
        } else {
          debugPrint(
            '[ScheduleService] Failed to download track ${track.title}',
          );
          // Продолжаем искать следующий нескачанный трек
        }
      } catch (e) {
        debugPrint(
          '[ScheduleService] Error downloading track ${track.title}: $e',
        );
        // Продолжаем искать следующий нескачанный трек
      }
    }

    debugPrint(
      '[ScheduleService] No undownloaded tracks found in playlist $playlistId',
    );
  }

  // Скачивание следующего трека
  Future<void> _downloadNextTrack(int playlistId) async {
    if (_isDisposed || _isDownloadPaused) {
      debugPrint(
        '[ScheduleService] Download cancelled - disposed: $_isDisposed, paused: $_isDownloadPaused',
      );
      return;
    }

    // ВАЖНО: Проверяем интернет перед скачиванием
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, pausing download for playlist $playlistId',
      );
      _isDownloadPaused = true;
      _wasDownloadingWhenOffline = true;
      return;
    }

    // Проверяем, что загрузка действительно для этого плейлиста
    if (_currentDownloadingPlaylist?.id != playlistId) {
      debugPrint('[ScheduleService] Download playlist mismatch, skipping');
      return;
    }

    final shuffledTracks = _playlistShuffledTracks[playlistId];
    if (shuffledTracks == null ||
        _currentDownloadingTrackIndex >= shuffledTracks.length) {
      debugPrint('[ScheduleService] Все треки плейлиста $playlistId скачаны');
      _isDownloading = false;
      _currentDownloadingPlaylist = null;
      notifyListeners();
      return;
    }

    final track = shuffledTracks[_currentDownloadingTrackIndex];

    // Проверяем, не скачан ли уже трек
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      final file = File(track.localPath!);
      if (await file.exists() && await file.length() > 0) {
        debugPrint('[ScheduleService] Трек ${track.title} уже скачан');
        _currentDownloadingTrackIndex++;
        // Не увеличиваем счетчик, так как трек уже был учтен
        // Но обновляем прогресс для корректного отображения
        await _updatePlaylistDownloadProgress(playlistId);
        notifyListeners();
        return;
      }
    }

    debugPrint(
      '[ScheduleService] Скачиваем трек ${_currentDownloadingTrackIndex + 1}/${shuffledTracks.length}: ${track.title}',
    );
    debugPrint(
      '[ScheduleService] Current downloaded count before download: ${_playlistDownloadedCount[playlistId] ?? 0}',
    );

    // ВАЖНО: Проверяем интернет перед скачиванием
    if (!_isOnline) {
      debugPrint(
        '[ScheduleService] No internet connection, stopping download for ${track.title}',
      );
      _isDownloadPaused = true;
      _wasDownloadingWhenOffline = true;
      return; // Прерываем скачивание, но продолжаем воспроизведение из кеша
    }

    // Скачиваем трек по требованию (новая логика)
    CachedTrack? cachedTrack;
    try {
      cachedTrack = await _cacheService.downloadSingleTrack(track);

      if (cachedTrack != null && await cachedTrack.hasAudio()) {
        debugPrint(
          '[ScheduleService] Трек ${track.title} успешно скачан по требованию',
        );
      } else {
        debugPrint(
          '[ScheduleService] Не удалось скачать трек ${track.title} по требованию',
        );
        cachedTrack = null;
      }
    } catch (e) {
      debugPrint(
        '[ScheduleService] Ошибка скачивания трека ${track.title} по требованию: $e',
      );
      cachedTrack = null;
    }

    if (cachedTrack == null) {
      debugPrint(
        '[ScheduleService] Не удалось скачать трек ${track.title}, переходим к следующему',
      );
    } else {
      // Увеличиваем счетчик только при успешном скачивании
      _playlistDownloadedCount[playlistId] =
          (_playlistDownloadedCount[playlistId] ?? 0) + 1;
      debugPrint(
        '[ScheduleService] Successfully downloaded track, new count: ${_playlistDownloadedCount[playlistId]}',
      );
    }

    _currentDownloadingTrackIndex++;
    debugPrint(
      '[ScheduleService] Moving to next track index: $_currentDownloadingTrackIndex',
    );

    // Обновляем плейлист с новыми локальными путями
    await _updatePlaylistDownloadProgress(playlistId);

    // Уведомляем об обновлении прогресса
    if (!_downloadProgressController.isClosed) {
      _downloadProgressController.add(Map.from(_playlistDownloadedCount));
    }

    notifyListeners();

    // Проверяем готовность плейлиста после скачивания трека
    final playlist = _playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: -1,
        name: '',
        startTime: '',
        endTime: '',
        days: [],
        startDate: '',
        endDate: '',
        tracks: [],
      ),
    );

    if (playlist.id != -1) {
      final downloadedCount = _playlistDownloadedCount[playlistId] ?? 0;

      // Проверяем готовность плейлиста (минимум 2 трека)
      final isReady = downloadedCount >= 2;

      if (isReady) {
        debugPrint(
          '[ScheduleService] Playlist ${playlist.name} is ready with $downloadedCount tracks',
        );
        _playlistReadyToPlay[playlistId] = true;

        // Устанавливаем плейлист в аудиосервис если это активный плейлист
        if (_currentActivePlaylist?.id == playlistId) {
          await _audioService.setPlaylist(playlist, useExistingShuffle: true);
        }

        // Инициализируем рекламу после готовности плеера
        initializeCommercialsIfReady();

        // Уведомляем что плейлист готов
        _notificationController.add('playlist_ready');

        // Вызываем callback для AppProvider о готовности с 2 треками
        // ВАЖНО: вызываем всегда когда плейлист готов, не только при изменении состояния
        debugPrint(
          '[ScheduleService] Calling onPlaylistReadyWithTwoTracks callback',
        );

        // Проверяем, что сервис не закрыт
        if (_isDisposed) {
          debugPrint(
            '[ScheduleService] Service disposed, skipping onPlaylistReadyWithTwoTracks callback',
          );
          return;
        }

        try {
          onPlaylistReadyWithTwoTracks?.call();
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error calling onPlaylistReadyWithTwoTracks: $e',
          );
        }

        notifyListeners();
      }
    }
  }

  // Приостановка загрузки
  void pauseDownload() {
    _isDownloadPaused = true;
    debugPrint('[ScheduleService] Загрузка приостановлена');
  }

  // Возобновление загрузки
  void resumeDownload() {
    _isDownloadPaused = false;
    debugPrint('[ScheduleService] Загрузка возобновлена');
  }

  // Найти плейлист по ID трека
  Playlist? findPlaylistByTrackId(int trackId) {
    for (final playlist in _playlists) {
      if (playlist.tracks.any((track) => track.id == trackId)) {
        return playlist;
      }
    }
    return null;
  }

  // Удаляет трек из мега-плейлиста (например, при добавлении в черный список)
  void removeTrackFromMegaPlaylist(int trackId) {
    final initialLength = _megaPlaylistTracks.length;
    _megaPlaylistTracks.removeWhere((track) => track.id == trackId);
    final removed = initialLength - _megaPlaylistTracks.length;
    
    if (removed > 0) {
      debugPrint(
        '[ScheduleService] Removed track $trackId from mega playlist (${_megaPlaylistTracks.length} tracks remaining)',
      );
      
      // Обновляем треки в аудиосервисе безопасно
      if (_megaPlaylistTracks.isNotEmpty) {
        _safeUpdateMegaPlaylist(_megaPlaylistTracks);
      }
      
      notifyListeners();
    } else {
      debugPrint(
        '[ScheduleService] Track $trackId not found in mega playlist, nothing to remove',
      );
    }
  }

  // Безопасное обновление мега-плейлиста без пауз
  // Если плеер играет - сохраняет в pending, иначе применяет сразу
  void _safeUpdateMegaPlaylist(List<Track> newTracks) {
    if (newTracks.isEmpty) {
      debugPrint(
        '[ScheduleService] Cannot update mega playlist - tracks list is empty',
      );
      return;
    }

    // ВАЖНО: Если плеер играет, сохраняем обновление в pending
    // чтобы не вызывать паузы во время воспроизведения
    if (_audioService.playing || _audioService.currentTrack != null) {
      debugPrint(
        '[ScheduleService] Player is playing, saving mega playlist update to pending (${newTracks.length} tracks)',
      );
      _pendingMegaPlaylistTracks = List<Track>.from(newTracks);
      debugPrint(
        '[ScheduleService] Pending update saved, will be applied on next track start or completion',
      );
    } else {
      // Плеер не играет - применяем обновление сразу
      debugPrint(
        '[ScheduleService] Player is not playing, applying mega playlist update immediately (${newTracks.length} tracks)',
      );
      _audioService.setShuffledTracks(newTracks);
    }
  }

  // Обработка начала воспроизведения трека
  Future<void> onTrackStarted(int trackId) async {
    // ВАЖНО: Игнорируем обработку начала трека во время восстановления после рекламы
    // чтобы не вызывать переключение трека или обновление плейлиста
    if (_audioService.isResumingAfterCommercial) {
      debugPrint(
        '[ScheduleService] Ignoring track started during commercial resume: $trackId',
      );
      return;
    }

    // Если есть отложенное обновление мега‑плейлиста — применяем его ТОЛЬКО сейчас,
    // когда новый трек действительно стартовал
    if (_pendingMegaPlaylistTracks != null &&
        _pendingMegaPlaylistTracks!.isNotEmpty) {
      debugPrint(
        '[ScheduleService] Applying pending mega playlist update on track started (${_pendingMegaPlaylistTracks!.length} tracks)',
      );
      _audioService.setShuffledTracks(_pendingMegaPlaylistTracks!);
      _pendingMegaPlaylistTracks = null;
    }
    if (_isDisposed) {
      debugPrint(
        '[ScheduleService] Cannot process track started - service is disposed',
      );
      return;
    }
    if (_authCode != null) {
      // Отправляем current_song только когда плеер действительно начал воспроизведение
      // и только если не отправляли этот id недавно (дедупликация)
      _sendCurrentSongWhenPlaying(trackId);
    }
    await initializeCommercialsIfReady();

    // Новый блок вместо старого поиска плейлиста (делаем это функцией)
    final playlist = findPlaylistByTrackId(trackId);
    if (playlist == null) {
      debugPrint('[ScheduleService] Playlist not found for track $trackId');
      return;
    }
    debugPrint('[ScheduleService] Track started for playlist ${playlist.name}');

    // Проверить что именно этот плейлист активен прямо сейчас
    final now = getNowSynced();
    if (!playlist.isActiveAt(now)) {
      debugPrint(
        '[ScheduleService] Playlist ${playlist.name} is not active now, skipping download',
      );
      return;
    }

    // ВАЖНО: Логика скачивания - при воспроизведении каждого трека скачиваем 2 трека последовательно
    // Не нужно скачивать много треков вперед - достаточно по 2 трека на каждый воспроизводимый трек

    // ВАЖНО: ПОСЛЕДОВАТЕЛЬНАЯ ЛОГИКА - всегда скачиваем из плейлиста текущего трека
    // Это должно работать параллельно со скачиванием вперед
    // Обновляем прогресс для текущего плейлиста
    await _updatePlaylistDownloadProgress(playlist.id);

    final downloadedCount = _playlistDownloadedCount[playlist.id] ?? 0;
    final totalCount = playlist.tracks.length;
    debugPrint(
      '[ScheduleService] Sequential download: ${playlist.name} has $downloadedCount/$totalCount downloaded',
    );

    // ВАЖНО: Проверяем, не идет ли уже скачивание для этого плейлиста
    // Если идет - не прерываем его, просто выходим
    final isCurrentlyDownloadingThisPlaylist =
        _isDownloading &&
        !_isDownloadPaused &&
        _currentDownloadingPlaylist?.id == playlist.id;

    if (isCurrentlyDownloadingThisPlaylist) {
      debugPrint(
        '[ScheduleService] Download already in progress for ${playlist.name}, skipping new download request',
      );
      return; // Не прерываем текущее скачивание
    }

    // Балансировочная загрузка между активными плейлистами
    // Раньше скачивали только из текущего, теперь выбираем наименее загруженный активный
    final activePlaylists = getAllActivePlaylists(now);

    // Обновляем прогресс для всех активных плейлистов
    for (final activePlaylist in activePlaylists) {
      await _updatePlaylistDownloadProgress(activePlaylist.id);
    }

    // Находим плейлист для скачивания:
    // 1) минимальное количество скачанных треков (не полностью скачан)
    // 2) при равенстве — минимальный процент прогресса
    // 3) при равенстве — больший остаток
    Playlist? playlistToDownloadFrom;
    int bestRemaining = -1;

    for (final activePlaylist in activePlaylists) {
      final count = _playlistDownloadedCount[activePlaylist.id] ?? 0;
      final total = activePlaylist.tracks.length;

      // Пропускаем полностью скачанные
      if (count >= total) continue;

      final percent = (count / total) * 100;
      final remaining = total - count;

      bool shouldSelect = false;
      if (playlistToDownloadFrom == null) {
        shouldSelect = true;
      } else {
        final currentCount =
            _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
        final currentTotal = playlistToDownloadFrom.tracks.length;
        final currentPercent = (currentCount / currentTotal) * 100;
        final currentRemaining = currentTotal - currentCount;

        // Выбираем с меньшим процентом, при равенстве — с большим остатком
        if (percent < currentPercent ||
            (percent == currentPercent && remaining > currentRemaining)) {
          shouldSelect = true;
        }
      }

      if (shouldSelect) {
        bestRemaining = remaining;
        playlistToDownloadFrom = activePlaylist;
      }

      debugPrint(
        '[ScheduleService] Balance check: ${activePlaylist.name} has $count/$total downloaded (${percent.toStringAsFixed(1)}%, $remaining remaining)',
      );
    }

    if (playlistToDownloadFrom != null) {
      final selectedCount =
          _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
      final selectedTotal = playlistToDownloadFrom.tracks.length;
      final selectedPercent = (selectedCount / selectedTotal) * 100;
      debugPrint(
        '[ScheduleService] Download target: ${playlistToDownloadFrom.name} ($selectedCount/$selectedTotal, ${selectedPercent.toStringAsFixed(1)}%, remaining: $bestRemaining)',
      );

      // ВАЖНО: Проверяем интернет перед началом скачивания
      if (!_isOnline) {
        debugPrint(
          '[ScheduleService] No internet connection, skipping download for ${playlistToDownloadFrom.name}. Continuing playback from cache.',
        );
        _isDownloadPaused = true;
        _wasDownloadingWhenOffline = true;
        return; // Прерываем скачивание, но продолжаем воспроизведение из кеша
      }

      final targetDownloadedCount =
          _playlistDownloadedCount[playlistToDownloadFrom.id] ?? 0;
      final targetTotalCount = playlistToDownloadFrom.tracks.length;

      if (targetDownloadedCount < targetTotalCount) {
        _currentDownloadingPlaylist = playlistToDownloadFrom;
        _isDownloading = true;
        _isDownloadPaused = false;
        onDownloadStarted?.call();

        // ВАЖНО: Скачиваем ВСЕГДА 2 трека из выбранного плейлиста
        final remaining = targetTotalCount - targetDownloadedCount;
        final needToDownload = remaining > 0
            ? (remaining < 2 ? remaining : 2)
            : 0;

        debugPrint(
          '[ScheduleService] Need to download $needToDownload tracks for ${playlistToDownloadFrom.name} (current: $targetDownloadedCount, total: $targetTotalCount, remaining: $remaining)',
        );

        if (needToDownload > 0) {
          for (int i = 0; i < needToDownload; i++) {
            // ВАЖНО: Проверяем интернет перед каждой итерацией скачивания
            if (!_isOnline) {
              debugPrint(
                '[ScheduleService] Internet connection lost during sequential download, stopping',
              );
              _isDownloadPaused = true;
              _wasDownloadingWhenOffline = true;
              break; // Прерываем скачивание, но продолжаем воспроизведение из кеша
            }

            debugPrint(
              '[ScheduleService] Downloading track ${i + 1}/$needToDownload from ${playlistToDownloadFrom.name}',
            );
            // Всегда скачиваем первый нескачанный трек из выбранного плейлиста
            await _downloadFirstUndownloadedTrack(playlistToDownloadFrom.id);
          }
        } else {
          debugPrint(
            '[ScheduleService] No tracks to download for ${playlistToDownloadFrom.name} (all downloaded)',
          );
        }

        // ВАЖНО: Обновляем мега-плейлист даже во время воспроизведения,
        // но безопасно, чтобы новые треки были доступны для следующего переключения
        // Используем безопасное обновление через setShuffledTracks, которое не прерывает воспроизведение
        try {
          // Обновляем мега-плейлист, чтобы новые треки были доступны
          await _updateMegaPlaylist();

          // Если плеер не играет, обновляем треки через refreshDownloadedTracks
          if (!_audioService.playing) {
            await _audioService.refreshDownloadedTracks();
          } else {
            // Во время воспроизведения просто обновляем список треков через setShuffledTracks
            // Это безопасно и не прерывает текущее воспроизведение
            debugPrint(
              '[ScheduleService] Updating tracks list during playback (safe update)',
            );
            // setShuffledTracks уже вызывается в _updateMegaPlaylist, если нужно
          }
        } catch (e) {
          debugPrint(
            '[ScheduleService] Error updating mega playlist/audio after sequential download: $e',
          );
        }
        _isDownloading = false;
        _currentDownloadingPlaylist = null;
        debugPrint(
          '[ScheduleService] Sequential download completed for $needToDownload track(s) from ${playlistToDownloadFrom.name}',
        );
        notifyListeners();
      } else {
        debugPrint(
          '[ScheduleService] Selected playlist ${playlistToDownloadFrom.name} is fully downloaded',
        );
      }
    } else {
      debugPrint('[ScheduleService] All playlists are fully downloaded');
    }

    // ВАЖНО: Уведомляем UI о начале реального воспроизведения — теперь трек гарантированно готов
    try {
      debugPrint(
        '[ScheduleService] Notifying UI: track started (id: $trackId)',
      );
      notifyListeners();
    } catch (_) {}
  }

  // Публичный метод для проверки готовности плейлиста
  Future<void> checkPlaylistReadiness(Playlist playlist) async {
    await _checkPlaylistReadiness(playlist);
  }

  // Методы switchToPlaylist и resetUserSelection удалены - плейлисты переключаются только по расписанию

  // Завершение инициализации - теперь можно переключать плейлисты автоматически
  void finishInitialization() {
    debugPrint(
      '[ScheduleService] Finishing initialization - enabling automatic playlist switching',
    );
    _isInitializing = false;
    // Теперь можно проверить и переключиться на активный плейлист
  }

  // Убираем метод clearCacheAndSync - он больше не нужен
  // Future<void> clearCacheAndSync() async { ... }
}
