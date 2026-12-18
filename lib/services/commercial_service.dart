import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../utils/app_directories.dart';
import 'package:path/path.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import '../models/commercial.dart';
import 'api_service.dart';
import '../exceptions/api_exceptions.dart';
import 'timezone_service.dart';

class CommercialService extends ChangeNotifier {
  final ApiService _apiService = ApiService();
  List<Commercial> _commercials = [];
  Timer? _checkTimer;
  bool _isCheckingCommercials = false;
  bool _isDownloadingCommercials = false;
  String? _authCode; // Сохраняем код авторизации для запросов

  // Очередь рекламных слотов для обработки пересекающихся времен
  List<Commercial> _commercialQueue = [];
  bool _isPlayingCommercials = false;

  // Guard для GET /schedule/commercials — раз в 3 минуты максимум.
  // Локальный тик расписания идёт каждую минуту (для точного попадания
  // в нужную минуту по расписанию), но трафика на сервер не больше 20/час.
  DateTime? _lastCommercialsFetchedAt;
  static const int _commercialsFetchGuardMinutes = 3;

  /// Тот же класс бага, что и ScheduleService.shouldSkipPlaylistRefresh() /
  /// isSongRandomStale() — если системные часы уходят НАЗАД после
  /// lastFetchedAt, `Duration.inMinutes` даёт отрицательное число, которое
  /// никогда не >= guardMinutes, так что без явной проверки isNegative
  /// реклама переставала бы обновляться с сервера на всё время отката часов.
  @visibleForTesting
  static bool shouldFetchCommercials(
    DateTime? lastFetchedAt,
    DateTime now,
    int guardMinutes,
  ) {
    if (lastFetchedAt == null) return true;
    final elapsed = now.difference(lastFetchedAt);
    return elapsed.isNegative || elapsed.inMinutes >= guardMinutes;
  }

  // Счетчик времени последнего проигрывания рекламы (по имени рекламы)
  // Ключ: имя рекламы, Значение: DateTime последнего проигрывания
  Map<String, DateTime> _lastPlayTime = {};

  // Callback для получения синхронизированного времени (NTP)
  DateTime Function()? getNowSynced;

  // Callback для уведомления о необходимости проиграть рекламу.
  // Должен вернуть true если реклама реально проигралась, false если
  // пропущена (пауза, navigation). lastPlayTime сохраняется только при true.
  Future<bool> Function(List<CommercialTrack>, String commercialName)?
  onCommercialShouldPlay;

  // Callback для проверки текущего состояния плеера.
  // Если возвращает false (на паузе) — проверка расписания не запускается:
  // не дёргаем сервер, не пытаемся проиграть, не помечаем как сыграно.
  bool Function()? isPlayerActive;

  // Callback для обработки ошибок авторизации
  void Function()? onUnauthorized;

  List<Commercial> get commercials => _commercials;

  DateTime _getSyncedTime({bool log = false}) {
    final localTime = DateTime.now();
    if (getNowSynced != null) {
      final serverTime = getNowSynced!();
      if (log) {
        debugPrint(
          '[CommercialService] Synced time via ScheduleService: local=$localTime, server=$serverTime',
        );
      }
      return serverTime;
    }

    final fallback = TimezoneService.toServerTime(localTime);
    if (log) {
      debugPrint(
        '[CommercialService] Synced time via TimezoneService fallback: local=$localTime, server=$fallback',
      );
    }
    return fallback;
  }

  /// Запуск таймера проверки рекламы (вызывается после готовности плеера)
  void startTimer() {
    debugPrint('[CommercialService] Starting periodic check timer...');
    _startPeriodicCheckTimer();
  }

  /// Немедленная проверка расписания (без ожидания таймера)
  Future<void> checkNow() async {
    debugPrint('[CommercialService] Manual checkNow() invoked');
    await _checkAndPlayCommercials();
  }

  /// Немедленно восстанавливает рекламный цикл после появления сети.
  /// Сбрасываем guard последнего запроса: ошибка DNS/TLS не должна считаться
  /// успешным обновлением и блокировать повторную загрузку на 3 минуты.
  Future<void> handleNetworkRestored() async {
    if (_authCode == null || _commercials.isEmpty) return;
    debugPrint('[CommercialService] Network restored — restarting commercial cycle');
    _lastCommercialsFetchedAt = null;
    _startPeriodicCheckTimer();
    await _checkAndPlayCommercials();
  }

  /// Инициализация сервиса
  Future<void> initialize(String code) async {
    debugPrint('[CommercialService] Initializing...');

    // Сохраняем код авторизации
    _authCode = code;

    // Загружаем из кеша (включая время последнего проигрывания)
    await _loadFromCache();

    // Загружаем с сервера
    await loadCommercials(code);

    // ВАЖНО: Загружаем время последнего проигрывания, если оно не было загружено из кеша
    if (_lastPlayTime.isEmpty) {
      await _loadLastPlayTimes();
    }

    // ВАЖНО: Скачиваем рекламу в фоне сразу после инициализации
    // (loadCommercials уже запускает скачивание, но на всякий случай запускаем еще раз)
    if (_commercials.isNotEmpty) {
      debugPrint(
        '[CommercialService] Starting background download of commercials after initialization...',
      );
      _downloadAllCommercials().catchError((e) {
        debugPrint(
          '[CommercialService] Error downloading commercials in background: $e',
        );
      });
    } else {
      // Если реклама пустая после загрузки, таймер не запустится
      debugPrint(
        '[CommercialService] No commercials available after initialization',
      );
    }

    // ВАЖНО: Таймер будет запущен:
    // 1. В loadCommercials() после загрузки с сервера
    // 2. В _downloadAllCommercials() после скачивания
    // 3. В startTimer() если вызывается извне
    debugPrint(
      '[CommercialService] Initialized with ${_commercials.length} commercials',
    );
  }

  /// Загрузка рекламы с сервера
  Future<bool> loadCommercials(String code) async {
    try {
      debugPrint('[CommercialService] Loading commercials from API...');

      // Сохраняем код авторизации
      _authCode = code;

      final commercials = await _apiService.getCommercials(code);
      _commercials = commercials;

      debugPrint(
        '[CommercialService] Loaded ${_commercials.length} commercials',
      );

      // Сохраняем в кеш
      await _saveToCache();

      // ВАЖНО: Скачиваем рекламу в фоне сразу после загрузки с сервера
      // Таймер запустится автоматически после скачивания в _downloadAllCommercials()
      debugPrint(
        '[CommercialService] Starting background download of commercials after load...',
      );
      _downloadAllCommercials().catchError((e) {
        debugPrint(
          '[CommercialService] Error downloading commercials in background: $e',
        );
        // Если скачивание не удалось, все равно запускаем таймер для проверки расписания
        _startPeriodicCheckTimer();
      });

      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('[CommercialService] Error loading commercials: $e');
      return false;
    }
  }

  /// Обновление рекламы с сервера (для периодической проверки)
  Future<bool> _updateCommercialsFromServer(String code) async {
    try {
      debugPrint('[CommercialService] Updating commercials from server...');

      // Сохраняем старые данные для сравнения
      final oldCommercials = List<Commercial>.from(_commercials);

      // Загружаем новые данные с сервера
      final newCommercials = await _apiService.getCommercials(
        code,
        checkAuth: true,
      );

      debugPrint(
        '[CommercialService] Server returned ${newCommercials.length} commercials',
      );

      // Проверяем изменения
      final hasChanges = _compareCommercials(oldCommercials, newCommercials);

      if (hasChanges) {
        debugPrint(
          '[CommercialService] Commercials changed, updating cache and downloading new tracks',
        );

        // Обновляем список рекламы
        _commercials = newCommercials;

        // Сохраняем в кеш
        await _saveToCache();

        // Докачиваем только НОВЫЕ треки
        await _downloadNewTracks(oldCommercials, newCommercials);

        // Уведомляем слушателей
        notifyListeners();

        debugPrint('[CommercialService] Commercials updated successfully');
      } else {
        debugPrint('[CommercialService] No changes in commercials');
      }
      return true;
    } catch (e) {
      debugPrint('[CommercialService] Error updating commercials: $e');

      // Если это ошибка авторизации, вызываем callback
      if (e is UnauthorizedException) {
        debugPrint(
          '[CommercialService] Unauthorized access detected - triggering logout',
        );
        onUnauthorized?.call();
        return false;
      }

      // При других ошибках продолжаем работать с кешированными данными
      return false;
    }
  }

  /// Сравнение старых и новых рекламных данных
  bool _compareCommercials(List<Commercial> oldList, List<Commercial> newList) {
    // Если количество изменилось - точно есть изменения
    if (oldList.length != newList.length) {
      debugPrint(
        '[CommercialService] Commercials count changed: ${oldList.length} -> ${newList.length}',
      );
      return true;
    }

    // Сравниваем каждую рекламу
    for (int i = 0; i < newList.length; i++) {
      final newCommercial = newList[i];

      // Ищем соответствующую рекламу в старом списке
      final oldCommercial = oldList.firstWhere(
        (c) => c.name == newCommercial.name,
        orElse: () => Commercial(
          name: '',
          startDate: '',
          endDate: '',
          startTime: '',
          times: [],
          days: [],
          period: 0,
          live: false,
          tracks: [],
        ),
      );

      // Если не нашли - это новая реклама
      if (oldCommercial.name.isEmpty) {
        debugPrint(
          '[CommercialService] Found new commercial: ${newCommercial.name}',
        );
        return true;
      }

      // Сравниваем параметры
      if (oldCommercial.live != newCommercial.live ||
          oldCommercial.startDate != newCommercial.startDate ||
          oldCommercial.endDate != newCommercial.endDate ||
          oldCommercial.startTime != newCommercial.startTime ||
          oldCommercial.period != newCommercial.period ||
          !_listsEqual(oldCommercial.times, newCommercial.times) ||
          !_listsEqual(oldCommercial.days, newCommercial.days)) {
        debugPrint(
          '[CommercialService] Commercial "${newCommercial.name}" parameters changed',
        );
        return true;
      }

      // Сравниваем количество треков
      if (oldCommercial.tracks.length != newCommercial.tracks.length) {
        debugPrint(
          '[CommercialService] Commercial "${newCommercial.name}" tracks count changed: ${oldCommercial.tracks.length} -> ${newCommercial.tracks.length}',
        );
        return true;
      }

      // Сравниваем ID треков
      for (int j = 0; j < newCommercial.tracks.length; j++) {
        final oldTrackIds = oldCommercial.tracks.map((t) => t.id).toList();
        if (!oldTrackIds.contains(newCommercial.tracks[j].id)) {
          debugPrint(
            '[CommercialService] Found new track ${newCommercial.tracks[j].id} in commercial "${newCommercial.name}"',
          );
          return true;
        }
      }
    }

    return false;
  }

  /// Вспомогательный метод для сравнения списков
  bool _listsEqual<T>(List<T> list1, List<T> list2) {
    if (list1.length != list2.length) return false;
    for (int i = 0; i < list1.length; i++) {
      if (list1[i] != list2[i]) return false;
    }
    return true;
  }

  /// Докачка только новых треков
  Future<void> _downloadNewTracks(
    List<Commercial> oldCommercials,
    List<Commercial> newCommercials,
  ) async {
    debugPrint('[CommercialService] Checking for new tracks to download...');

    // Собираем ID всех старых треков
    final oldTrackIds = <int>{};
    for (final commercial in oldCommercials) {
      for (final track in commercial.tracks) {
        oldTrackIds.add(track.id);
      }
    }

    // Находим новые треки
    final newTracks = <CommercialTrack>[];
    for (final commercial in newCommercials) {
      for (final track in commercial.tracks) {
        if (!oldTrackIds.contains(track.id)) {
          newTracks.add(track);
          debugPrint(
            '[CommercialService] Found new track to download: ${track.id}',
          );
        }
      }
    }

    if (newTracks.isEmpty) {
      debugPrint('[CommercialService] No new tracks to download');
      return;
    }

    debugPrint(
      '[CommercialService] Downloading ${newTracks.length} new tracks in background...',
    );

    // Скачиваем новые треки в фоне
    for (final track in newTracks) {
      await _downloadCommercialTrack(track);
    }

    // Обновляем локальные пути после скачивания
    await _updateLocalPaths();
    await _saveToCache();

    debugPrint(
      '[CommercialService] Finished downloading ${newTracks.length} new tracks',
    );
  }

  /// Загрузка из кеша
  Future<void> _loadFromCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedData = prefs.getString('cached_commercials');

      if (cachedData != null) {
        final List<dynamic> jsonList = jsonDecode(cachedData);
        _commercials = jsonList
            .map((json) => Commercial.fromJson(json))
            .toList();

        debugPrint(
          '[CommercialService] Loaded ${_commercials.length} commercials from cache',
        );

        // Обновляем локальные пути для треков
        await _updateLocalPaths();

        // Загружаем время последнего проигрывания
        await _loadLastPlayTimes();

        // НЕ запускаем таймер здесь - он будет запущен через startTimer() если нужно
        debugPrint(
          '[CommercialService] Commercials loaded from cache, timer will be started manually if needed',
        );

        notifyListeners();
      }
    } catch (e) {
      debugPrint('[CommercialService] Error loading from cache: $e');
    }
  }

  /// Сохранение в кеш
  Future<void> _saveToCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonList = _commercials.map((c) => c.toJson()).toList();
      await prefs.setString('cached_commercials', jsonEncode(jsonList));

      debugPrint(
        '[CommercialService] Saved ${_commercials.length} commercials to cache',
      );
    } catch (e) {
      debugPrint('[CommercialService] Error saving to cache: $e');
    }
  }

  /// Обновление локальных путей для треков
  Future<void> _updateLocalPaths() async {
    try {
      final dir = await getAppCacheDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      // Если папки нет — просто сбрасываем все localPath (файлы недоступны)
      final dirExists = await commercialDir.exists();

      List<Commercial> updatedCommercials = [];

      for (Commercial commercial in _commercials) {
        List<CommercialTrack> updatedTracks = [];

        for (CommercialTrack track in commercial.tracks) {
          if (!dirExists) {
            // Папка не существует — файл точно недоступен, сбрасываем путь
            updatedTracks.add(track.copyWith(localPath: null));
          } else {
            final localPath = join(commercialDir.path, '${track.id}.mp3');
            final file = File(localPath);

            if (await file.exists()) {
              updatedTracks.add(track.copyWith(localPath: localPath));
            } else {
              updatedTracks.add(track.copyWith(localPath: null));
            }
          }
        }

        updatedCommercials.add(
          Commercial(
            name: commercial.name,
            startDate: commercial.startDate,
            endDate: commercial.endDate,
            startTime: commercial.startTime,
            times: commercial.times,
            days: commercial.days,
            period: commercial.period,
            live: commercial.live,
            tracks: updatedTracks,
          ),
        );
      }

      _commercials = updatedCommercials;
    } catch (e) {
      debugPrint('[CommercialService] Error updating local paths: $e');
    }
  }

  /// Скачивание всех рекламных треков в фоне
  Future<void> _downloadAllCommercials() async {
    if (_isDownloadingCommercials) {
      debugPrint('[CommercialService] Already downloading commercials, skipping duplicate call');
      return;
    }
    _isDownloadingCommercials = true;
    try {
    for (Commercial commercial in _commercials) {
      for (CommercialTrack track in commercial.tracks) {
        await _downloadCommercialTrack(track);
        // Обновляем локальные пути и прогресс после каждого трека
        await _updateLocalPaths();
        notifyListeners();
      }
    }

    await _saveToCache();

    // ВАЖНО: Запускаем таймер проверки после скачивания рекламы
    // _startPeriodicCheckTimer() сам отменяет предыдущий таймер, если он есть
    debugPrint(
      '[CommercialService] Starting timer after downloading commercials',
    );
    _startPeriodicCheckTimer();
    // Не ждём следующего минутного тика: загрузка могла завершиться уже
    // внутри текущего рекламного слота, который иначе будет пропущен.
    unawaited(_checkAndPlayCommercials());
    } finally {
      _isDownloadingCommercials = false;
    }
  }

  /// Скачивание одного рекламного трека
  Future<void> _downloadCommercialTrack(CommercialTrack track) async {
    try {
      // Проверяем, не скачан ли уже трек
      if (track.localPath != null) {
        final file = File(track.localPath!);
        if (await file.exists()) {
          debugPrint(
            '[CommercialService] Commercial track ${track.id} already downloaded',
          );
          return;
        }
      }

      final dir = await getAppCacheDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      if (!await commercialDir.exists()) {
        await commercialDir.create(recursive: true);
      }

      final localPath = join(commercialDir.path, '${track.id}.mp3');
      final tempPath = join(commercialDir.path, '${track.id}.mp3.tmp');

      debugPrint(
        '[CommercialService] Downloading commercial track ${track.id}...',
      );

      final tempFile = File(tempPath);
      if (await tempFile.exists()) await tempFile.delete();

      final dio = Dio();
      dio.options.headers['User-Agent'] = ApiService.userAgent;
      await dio.download(
        track.url,
        tempPath,
        onReceiveProgress: (received, total) {
          if (total != -1) {
            // Убираем показ прогресса скачивания рекламы
          }
        },
      );

      // Атомарно переименовываем temp → final
      if (await tempFile.exists() && await tempFile.length() > 0) {
        await tempFile.rename(localPath);
      } else {
        throw Exception('Commercial track ${track.id}: temp file missing or empty');
      }

      debugPrint(
        '[CommercialService] Commercial track ${track.id} downloaded successfully',
      );
    } catch (e) {
      debugPrint(
        '[CommercialService] Error downloading commercial track ${track.id}: $e',
      );
    }
  }

  /// Запуск периодического таймера проверки рекламы
  void _startPeriodicCheckTimer() {
    _checkTimer?.cancel();

    // Если реклама пустая, не запускаем таймер
    if (_commercials.isEmpty) {
      debugPrint(
        '[CommercialService] No commercials available, periodic timer not started',
      );
      return;
    }

    debugPrint(
      '[CommercialService] Starting periodic commercial check timer (every 1 minute)',
    );

    _checkTimer = Timer.periodic(const Duration(minutes: 1), (timer) {
      _checkAndPlayCommercials();
    });
  }

  /// Проверка и воспроизведение рекламы по расписанию
  Future<void> _checkAndPlayCommercials() async {
    if (_isCheckingCommercials) {
      debugPrint('[CommercialService] Commercial check already running, skipping overlap');
      return;
    }
    _isCheckingCommercials = true;
    try {
      await _checkAndPlayCommercialsImpl();
    } finally {
      _isCheckingCommercials = false;
    }
  }

  Future<void> _checkAndPlayCommercialsImpl() async {
    // На паузе вообще не запускаем проверку: не дёргаем сервер,
    // не пытаемся проиграть, не помечаем как сыграно. Когда юзер
    // возобновит — следующий тик подхватит рекламу нормально.
    final playerActive = isPlayerActive?.call() ?? true;
    if (!playerActive) {
      debugPrint(
        '[CommercialService] Player is paused — commercial check skipped entirely',
      );
      return;
    }

    // ВАЖНО: Используем синхронизированное время (NTP) вместо локального времени телефона
    final now = _getSyncedTime(log: true);
    debugPrint(
      '[CommercialService] ===== PERIODIC COMMERCIAL CHECK STARTED =====',
    );
    debugPrint('[CommercialService] Check time: $now');
    debugPrint(
      '[CommercialService] Total commercials in cache: ${_commercials.length}',
    );
    debugPrint(
      '[CommercialService] Auth code: ${_authCode?.substring(0, 3)}***',
    );

    // Если уже играем рекламу, пропускаем проверку
    if (_isPlayingCommercials) {
      debugPrint(
        '[CommercialService] Already playing commercials, skipping check',
      );
      return;
    }

    // Получаем актуальные данные с сервера, но не чаще раза в 3 минуты —
    // расписание меняется редко, тик идёт каждую минуту для точного попадания.
    if (_authCode != null) {
      final last = _lastCommercialsFetchedAt;
      final shouldFetch = shouldFetchCommercials(
        last,
        now,
        _commercialsFetchGuardMinutes,
      );
      if (shouldFetch) {
        final updated = await _updateCommercialsFromServer(_authCode!);
        await _updateLocalPaths();
        // Ошибка сети/DNS/TLS не считается успешным fetch: после восстановления
        // следующий вызов должен повторить запрос немедленно.
        if (updated) {
          _lastCommercialsFetchedAt = now;
        }
      } else {
        debugPrint(
          '[CommercialService] commercials fetch skipped — last fetched '
          // shouldFetch == false only when shouldFetchCommercials() saw a
          // non-null lastFetchedAt (it always returns true for null) —
          // last! is safe here even though the analyzer can't see through
          // that function call.
          '${now.difference(last!).inMinutes}m ago (${_commercialsFetchGuardMinutes}m guard)',
        );
      }
    } else {
      debugPrint('[CommercialService] No auth code, using cached commercials');
      debugPrint(
        '[CommercialService] Auth code is null, stopping commercial checks',
      );
      return;
    }
    // ====================================================

    // Проверяем, не остановлено ли вещание на сервере
    if (_commercials.isEmpty) {
      debugPrint(
        '[CommercialService] Commercials list is empty - broadcasting stopped on server',
      );
      return;
    }

    // Собираем все рекламные блоки, которые должны играть сейчас
    final commercialsToPlay = <Commercial>[];

    for (final commercial in _commercials) {
      if (commercial.shouldPlayAt(now)) {
        // ВАЖНО: Проверяем повторы, но не блокируем разные точные времена в один день
        final lastPlayTime = _lastPlayTime[commercial.name];
        if (lastPlayTime != null) {
            final today = DateTime(now.year, now.month, now.day);
            final lastPlayDay = DateTime(
              lastPlayTime.year,
              lastPlayTime.month,
              lastPlayTime.day,
            );

              final currentMinutes = now.hour * 60 + now.minute;
          final lastPlayMinutes = lastPlayTime.hour * 60 + lastPlayTime.minute;

          // 1) Если заданы точные времена (times не пустой):
          //    Разрешаем проигрывать разные слоты даже если период установлен.
          //    Блокируем только повтор в ту же минуту.
          if (commercial.times.isNotEmpty) {
            if (today == lastPlayDay &&
                (currentMinutes - lastPlayMinutes).abs() < 1) {
                debugPrint(
                '[CommercialService] Skipping "${commercial.name}": already played this exact minute',
                );
                continue;
              }
          }
          // 2) Если times пустой, используем периодичность (period)
          else if (commercial.period > 0) {
            final timeSinceLastPlay = now.difference(lastPlayTime);
            final periodDuration = Duration(minutes: commercial.period);

            if (timeSinceLastPlay < periodDuration) {
              debugPrint(
                '[CommercialService] Skipping "${commercial.name}": played ${timeSinceLastPlay.inMinutes} minutes ago, period is ${commercial.period} minutes',
              );
              continue;
            }
          }
        }

        // CommercialPlaybackManager больше никогда не стримит с
        // commercial.url (см. commercial_playback_manager.dart) — если
        // ролик ещё не докачан, не ставим его в очередь, иначе он "сгорит"
        // как воспроизведённый (обновится lastPlayTime), хотя слушатель
        // ничего не услышал. Следующий тик (через ~1 мин) подхватит его,
        // как только фоновая докачка ниже успеет завершиться.
        if (!isCommercialLocallyAvailable(commercial)) {
          debugPrint(
            '[CommercialService] Commercial "${commercial.name}" is due but not fully downloaded yet — skipping this tick',
          );
          continue;
        }

        commercialsToPlay.add(commercial);
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" will be played',
        );
      }
    }

    // Если есть реклама для воспроизведения, добавляем в очередь
    if (commercialsToPlay.isNotEmpty) {
      debugPrint(
        '[CommercialService] Found ${commercialsToPlay.length} commercials to play',
      );
      _addToQueue(commercialsToPlay);
    } else {
      debugPrint('[CommercialService] No commercials to play at this time');

      // Доп. гарантия: если треки не скачаны, докачаем в фоне
      final allLocal = _areAllCommercialTracksLocal();
      debugPrint('[CommercialService] All commercial tracks local: $allLocal');
      if (!allLocal) {
        debugPrint(
          '[CommercialService] Ensuring commercials are downloaded (background)...',
        );
        try {
          await _downloadAllCommercials();
          await _updateLocalPaths();
          debugPrint('[CommercialService] Commercials ensured locally');
        } catch (e) {
          debugPrint(
            '[CommercialService] Error ensuring commercials locally: $e',
          );
        }
      }
    }

    debugPrint(
      '[CommercialService] ===== PERIODIC COMMERCIAL CHECK COMPLETED =====',
    );
  }

  /// Добавление рекламы в очередь
  void _addToQueue(List<Commercial> commercials) {
    debugPrint(
      '[CommercialService] Adding ${commercials.length} commercials to queue',
    );

    // Добавляем только те рекламы, которых еще нет в очереди
    for (final commercial in commercials) {
      if (!_commercialQueue.any((c) => c.name == commercial.name)) {
        _commercialQueue.add(commercial);
        debugPrint('[CommercialService] Added "${commercial.name}" to queue');
      } else {
        debugPrint(
          '[CommercialService] Commercial "${commercial.name}" already in queue',
        );
      }
    }

    // Если еще не играем рекламу, начинаем обработку очереди
    if (!_isPlayingCommercials && _commercialQueue.isNotEmpty) {
      _processQueue();
    }
  }

  /// Обработка очереди рекламных слотов
  Future<void> _processQueue() async {
    if (_isPlayingCommercials || _commercialQueue.isEmpty) {
      return;
    }

    _isPlayingCommercials = true;
    debugPrint(
      '[CommercialService] Starting queue processing with ${_commercialQueue.length} commercials',
    );

    try {
      // Объединяем все треки рекламного блока, чтобы проигрывать без возврата к музыке
      final List<CommercialTrack> allTracks = [];
      final List<String> names = [];
      for (final commercial in _commercialQueue) {
        // Добавляем только локально доступные треки, чтобы избежать пауз на загрузку
        final localTracks = commercial.tracks
            .where((t) => t.localPath != null)
            .toList();
        if (localTracks.isNotEmpty) {
          allTracks.addAll(localTracks);
          names.add(commercial.name);
        }
      }

      if (allTracks.isEmpty) {
        debugPrint(
          '[CommercialService] No local tracks to play in queue, skipping',
        );
        // ВАЖНО: Не делаем return здесь - finally блок должен сбросить флаг
        // Просто пропускаем вызов onCommercialShouldPlay
      } else {
        final blockName = names.join(' + ');
        debugPrint(
          '[CommercialService] Playing commercial block (${_commercialQueue.length} items): $blockName, tracks=${allTracks.length}',
        );

        // Запускаем единый блок рекламы без промежуточного возврата к музыке.
        // Callback возвращает true только если реклама реально проигралась.
        final played = await onCommercialShouldPlay?.call(allTracks, blockName) ?? false;

        if (played) {
          // Фиксируем время проигрывания только при реальном успехе.
          // Иначе пропуск (пауза/navigation) ложно блокировал бы повторные
          // попытки до истечения period — реклама не сыграла бы никогда.
          final playedAt = _getSyncedTime();
          for (final commercial in _commercialQueue) {
            _lastPlayTime[commercial.name] = playedAt;
            debugPrint(
              '[CommercialService] Saved play time for "${commercial.name}": ${_lastPlayTime[commercial.name]}',
            );
          }
          await _saveLastPlayTimes();
        } else {
          debugPrint(
            '[CommercialService] Commercial block not played — lastPlayTime NOT saved, will retry next tick',
          );
        }
      }
    } catch (e) {
      debugPrint('[CommercialService] Error processing commercial queue: $e');
    } finally {
      // Очищаем очередь и сбрасываем флаг
      _commercialQueue.clear();
      _isPlayingCommercials = false;
      debugPrint('[CommercialService] Queue processing completed');
    }
  }

  /// Обновление событий рекламы (вызывается при обновлении данных)
  void refreshCommercialEvents() {
    debugPrint('[CommercialService] Refreshing commercial events...');
    _startPeriodicCheckTimer();
  }

  /// Получить активные рекламные блоки в данный момент
  List<Commercial> getActiveCommercials(DateTime time) {
    return _commercials.where((c) => c.isActiveAt(time)).toList();
  }

  /// Проверяет, что у конкретного ролика все треки скачаны локально.
  /// Static/pure (не использует состояние экземпляра) — тестируется без
  /// поднятия CommercialService целиком.
  static bool isCommercialLocallyAvailable(Commercial commercial) {
    for (final track in commercial.tracks) {
      if (track.localPath == null) return false;
      if (!File(track.localPath!).existsSync()) return false;
    }
    return true;
  }

  bool _areAllCommercialTracksLocal() {
    if (_commercials.isEmpty) return true;

    for (final commercial in _commercials) {
      for (final track in commercial.tracks) {
        if (track.localPath == null) {
          return false;
        }
        final file = File(track.localPath!);
        if (!file.existsSync()) {
          return false;
        }
      }
    }
    return true;
  }

  /// Получить следующее время проигрывания любой рекламы
  DateTime? getNextCommercialTime() {
    DateTime? nextTime;
    // ВАЖНО: Используем синхронизированное время (NTP) вместо локального времени телефона
    final now = _getSyncedTime();

    for (Commercial commercial in _commercials) {
      final commercialNextTime = commercial.getNextPlayTime(now);
      if (commercialNextTime != null) {
        if (nextTime == null || commercialNextTime.isBefore(nextTime)) {
          nextTime = commercialNextTime;
        }
      }
    }

    return nextTime;
  }

  /// Проверить, все ли рекламные треки скачаны
  bool areAllCommercialsDownloaded() {
    if (_commercials.isEmpty) return true;

    for (Commercial commercial in _commercials) {
      for (CommercialTrack track in commercial.tracks) {
        if (track.localPath == null) {
          return false;
        }

        final file = File(track.localPath!);
        if (!file.existsSync()) {
          return false;
        }
      }
    }

    return true;
  }

  /// Очистка кеша рекламы
  Future<void> clearCache() async {
    try {
      final dir = await getAppCacheDirectory();
      final commercialDir = Directory(join(dir.path, 'commercial_cache'));

      if (await commercialDir.exists()) {
        await commercialDir.delete(recursive: true);
        debugPrint('[CommercialService] Commercial cache cleared');
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('cached_commercials');
      await prefs.remove(
        'commercial_last_play_times',
      ); // Очищаем счетчик рекламы

      _commercials = [];
      _lastPlayTime.clear(); // Очищаем счетчик в памяти
      _authCode = null; // Очищаем код авторизации

      // ВАЖНО: сбрасываем guard-флаги и очередь. Если logout случился прямо
      // во время/сразу после рекламы (гонка с ScheduleService.logout(),
      // который останавливает audioService параллельно), эти флаги могли
      // остаться true навсегда — до этого фикса ничто их здесь не трогало.
      // Застрявший _isPlayingCommercials означает, что
      // _checkAndPlayCommercialsImpl() молча пропускает КАЖДУЮ проверку
      // ("Already playing commercials, skipping") уже в новой сессии после
      // повторного логина — реклама честно докачивается в кэш, но никогда
      // не проигрывается (баг 5).
      _isPlayingCommercials = false;
      _isCheckingCommercials = false;
      _isDownloadingCommercials = false;
      _commercialQueue = [];

      // Останавливаем таймер
      _checkTimer?.cancel();
      _checkTimer = null;

      notifyListeners();
    } catch (e) {
      debugPrint('[CommercialService] Error clearing cache: $e');
    }
  }

  /// Сохранение времени последнего проигрывания рекламы
  Future<void> _saveLastPlayTimes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final Map<String, String> playTimesMap = {};

      _lastPlayTime.forEach((name, dateTime) {
        playTimesMap[name] = dateTime.toIso8601String();
      });

      await prefs.setString(
        'commercial_last_play_times',
        jsonEncode(playTimesMap),
      );
      debugPrint(
        '[CommercialService] Saved ${_lastPlayTime.length} commercial play times',
      );
    } catch (e) {
      debugPrint('[CommercialService] Error saving last play times: $e');
    }
  }

  /// Загрузка времени последнего проигрывания рекламы
  Future<void> _loadLastPlayTimes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final playTimesJson = prefs.getString('commercial_last_play_times');

      if (playTimesJson != null) {
        final Map<String, dynamic> playTimesMap = jsonDecode(playTimesJson);
        _lastPlayTime.clear();

        playTimesMap.forEach((name, dateTimeString) {
          try {
            _lastPlayTime[name] = DateTime.parse(dateTimeString);
          } catch (e) {
            debugPrint(
              '[CommercialService] Error parsing play time for "$name": $e',
            );
          }
        });

        debugPrint(
          '[CommercialService] Loaded ${_lastPlayTime.length} commercial play times',
        );
      }
    } catch (e) {
      debugPrint('[CommercialService] Error loading last play times: $e');
    }
  }

  @override
  void dispose() {
    _checkTimer?.cancel();
    super.dispose();
  }
}
