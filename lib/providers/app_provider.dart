import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/schedule_service.dart' hide debugPrint;
import '../services/api_service.dart';
import '../services/blacklist_service.dart';
import '../services/commercial_service.dart';
import '../models/playlist.dart';
import 'package:just_audio/just_audio.dart';
import 'dart:io'; // Added for File
import 'dart:async'; // Added for Timer
import 'package:connectivity_plus/connectivity_plus.dart';

// Этапы загрузки при старте (онбординг)
enum LoadingStage {
  none, // Нет загрузки
  checkingPlaylists, // "Смотрим какие плейлисты активны"
  downloadingTracks, // "Скачиваем первые песни" с прогресс-баром
  mixingTracks, // "Смешиваем треки"
  ready, // Готово, показываем плеер
}

class AppProvider extends ChangeNotifier {
  final CommercialService _commercialService = CommercialService();
  late final ScheduleService _scheduleService;
  final BlacklistService _blacklistService = BlacklistService();
  // final BackgroundAudioHandler _backgroundHandler = BackgroundAudioHandler();  // Удалено
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;
  String? _authCode;
  bool _isLoading = false; // Только для ожидания загрузки первых треков
  bool _isAuthorized = false; // Состояние авторизации
  String? _errorMessage;

  // Флаг для отслеживания пользовательского выбора
  // Удален флаг _isUserSelectedPlaylist - плейлисты переключаются только по расписанию

  // Новые флаги для разных состояний загрузки
  bool _isInitialLoading = true; // Первоначальная загрузка (splash screen)
  bool _isApiLoading = false; // Загрузка с API
  bool _isSkeletonLoading = false; // Фиксированный скелетон на 5 секунд
  bool _isPlaylistSwitching = false; // Переключение плейлистов
  bool _isRefreshingPlaylists = false; // Обновление плейлистов (шторка)
  bool _isMegaPlaylistRefreshing = false; // Ручное обновление мега-плейлиста
  bool _isAddingToBlacklist = false; // Добавление в черный список
  bool _hasEmptyPlaylists =
      false; // Флаг для пустых плейлистов (нет плейлистов с сервера)
  bool _hasNoActivePlaylists =
      false; // Флаг для отсутствия активных плейлистов (только если плейлистов нет с сервера)
  bool _isLoadingFirstTracks = false; // Флаг для загрузки первых 2 треков
  int _firstTracksDownloaded =
      0; // Количество загруженных первых треков (максимум 2)
  int _firstTracksTotal = 2; // Всего нужно загрузить первых треков
  bool _isWaitingForServerResponse =
      false; // Ожидание ответа от сервера (splash screen)
  int _lastMegaPlaylistTracksCount =
      0; // Последнее известное количество треков в мега-плейлисте

  LoadingStage _currentLoadingStage = LoadingStage.none;

  // Переменные для отслеживания времени показа экранов
  DateTime? _splashStartTime;
  DateTime? _skeletonStartTime;

  // Таймер для скелетона и ожидания загрузки треков
  Timer? _skeletonTimer;
  Timer? _switchingTimer;
  Timer? _trackLoadingTimer; // Таймер ожидания загрузки 2 треков
  Timer?
  _blacklistLimitCheckTimer; // Таймер для проверки разблокировки лимита черного списка
  Timer? _previousButtonLoaderTimer;
  Function()? _pendingPreviousCallback;

  bool _isPreviousButtonLoading = false;

  AppProvider() {
    debugPrint('[AppProvider] 🏗️ AppProvider CONSTRUCTOR CALLED');

    // Инициализируем ScheduleService
    _scheduleService = ScheduleService();

    // Настраиваем централизованную обработку UnauthorizedException
    _setupUnauthorizedHandler();

    // Подписываемся на изменения в ScheduleService
    _scheduleService.addListener(_onScheduleServiceChanged);
    // Подписываемся на изменения в BlacklistService
    _blacklistService.addListener(_onBlacklistServiceChanged);
    // Подписываемся на изменения в CommercialService
    _commercialService.addListener(_onCommercialServiceChanged);

    // Запускаем периодическую проверку разблокировки лимита черного списка
    _startBlacklistLimitCheckTimer();

    // Подписываемся на уведомления
    _scheduleService.notificationStream.listen(_onNotificationReceived);

    // Устанавливаем сервис черного списка в аудиосервис
    _scheduleService.audioService.setBlacklistService(_blacklistService);

    // Устанавливаем связь между ScheduleService и CommercialService
    _scheduleService.setCommercialService(_commercialService);
    debugPrint('[AppProvider] CommercialService wired into ScheduleService');

    // Устанавливаем сервис кеша в аудиосервис
    _scheduleService.audioService.setCacheService(
      _scheduleService.cacheService,
    );

    // Устанавливаем фоновый обработчик (удалено)
    // _scheduleService.audioService.setBackgroundHandler(_backgroundHandler);

    // Устанавливаем callback для обработки ситуации когда все треки заблокированы
    _scheduleService.audioService.onAllTracksBlacklisted =
        _onAllTracksBlacklisted;

    // Устанавливаем callback для получения оригинального плейлиста
    _scheduleService.audioService.onGetOriginalPlaylist = (playlistId) {
      try {
        // Возвращаем виртуальный мега‑плейлист, чтобы refreshDownloadedTracks мог подтянуть новые треки
        if (playlistId == -1) {
          final megaTracks = _scheduleService.megaPlaylistTracks;
          return Playlist(
            id: -1,
            name: 'Mega Playlist',
            startTime: '00:00',
            endTime: '23:59',
            days: [1, 2, 3, 4, 5, 6, 7],
            startDate: '',
            endDate: '',
            tracks: megaTracks,
          );
        }
        return playlists.firstWhere((p) => p.id == playlistId);
      } catch (e) {
        return null;
      }
    };

    // Устанавливаем callback для уведомления об изменении трека (включая рекламу)
    _scheduleService.audioService.onTrackChanged = () {
      debugPrint('[AppProvider] Track changed, notifying listeners');
      // ВАЖНО: Сбрасываем все этапы загрузки при переключении треков во время обычной работы
      // Этапы загрузки показываются ТОЛЬКО при начальной загрузке приложения
      if (_currentLoadingStage != LoadingStage.none && !_isInitialLoading) {
        debugPrint(
          '[AppProvider] Resetting loading stage on track change (not initial loading)',
        );
        _currentLoadingStage = LoadingStage.none;
        _isLoadingFirstTracks = false;
      }

      // ВАЖНО: Скрываем skeleton когда плеер готов и идет воспроизведение
      final audioService = _scheduleService.audioService;
      if (_isSkeletonLoading && audioService.playing) {
        final playerState = audioService.playerState;
        final isTrackReady = audioService.currentTrack != null &&
            (playerState.processingState == ProcessingState.ready ||
                playerState.processingState == ProcessingState.buffering);
        
        if (isTrackReady) {
          _isSkeletonLoading = false;
          _setLoading(false);
          if (_skeletonStartTime != null) {
            final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
            debugPrint(
              '[AppProvider] 🦴 SKELETON SCREEN ENDED (player ready and playing) - Duration: ${skeletonDuration.inMilliseconds}ms',
            );
            _skeletonStartTime = null;
          }
        }
      }

      final stageHidden = _hideDownloadingTracksStageIfReady(
        'track changed callback',
      );

      if (!stageHidden) {
        notifyListeners();
      }
    };

    // Подписываемся на прогресс загрузки треков для отображения прогресс-бара
    _scheduleService.downloadProgressStream.listen((progressMap) {
      // ВАЖНО: Обновляем прогресс ВСЕГДА, если показывается этап загрузки
      // не только когда _isLoadingFirstTracks, но и когда currentLoadingStage == downloadingTracks
      if (_currentLoadingStage == LoadingStage.downloadingTracks ||
          (_isLoadingFirstTracks && _firstTracksTotal > 0)) {
        // Считаем общее количество загруженных треков из всех активных плейлистов
        int totalDownloaded = 0;
        progressMap.forEach((playlistId, count) {
          totalDownloaded += count;
        });

        // ВАЖНО: Если этап downloadingTracks активен, обновляем прогресс из реальных данных
        // даже если _isLoadingFirstTracks еще не установлен
        if (_currentLoadingStage == LoadingStage.downloadingTracks) {
          _isLoadingFirstTracks = true;
          if (_firstTracksTotal == 0) {
            _firstTracksTotal = 2;
          }
        }

        // Обновляем прогресс первых треков (максимум 2)
        _firstTracksDownloaded = totalDownloaded.clamp(0, _firstTracksTotal);

        debugPrint(
          '[AppProvider] Real-time download progress: $_firstTracksDownloaded/$_firstTracksTotal',
        );

        final stageHidden = _hideDownloadingTracksStageIfReady(
          'download progress update',
        );

        if (!stageHidden) {
          notifyListeners();
        }
      }
    });

    // Устанавливаем callback для уведомления о переключении плейлиста по расписанию
    _scheduleService.onPlaylistSwitchedBySchedule = () {
      debugPrint('[AppProvider] onPlaylistSwitchedBySchedule callback STARTED');
      try {
        // Показываем skeleton при переключении плейлиста по расписанию
        if (!_isSkeletonLoading) {
          _isSkeletonLoading = true;
          _skeletonStartTime = DateTime.now();
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN STARTED (playlist switch by schedule) at $_skeletonStartTime',
          );
          notifyListeners();
          
          // Скрываем skeleton через 2 секунды после переключения или когда трек начнет играть
          Timer(const Duration(seconds: 2), () {
            final audioService = _scheduleService.audioService;
            if (_isSkeletonLoading && audioService.playing) {
              final playerState = audioService.playerState;
              final isTrackReady = audioService.currentTrack != null &&
                  (playerState.processingState == ProcessingState.ready ||
                      playerState.processingState == ProcessingState.buffering);
              
              if (isTrackReady) {
                _isSkeletonLoading = false;
                _setLoading(false);
                if (_skeletonStartTime != null) {
                  final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
                  debugPrint(
                    '[AppProvider] 🦴 SKELETON SCREEN ENDED (playlist switch, player ready) - Duration: ${skeletonDuration.inMilliseconds}ms',
                  );
                  _skeletonStartTime = null;
                }
                notifyListeners();
              }
            }
          });
        }
      } catch (e) {
        debugPrint(
          '[AppProvider] Error in onPlaylistSwitchedBySchedule callback: $e',
        );
      }
    };

    // Устанавливаем callback для уведомления о готовности плейлиста с 2 треками
    _scheduleService.onPlaylistReadyWithTwoTracks = () {
      debugPrint('[AppProvider] onPlaylistReadyWithTwoTracks callback STARTED');
      try {
        debugPrint(
          '[AppProvider] Playlist ready with 2 tracks, updating progress and hiding skeleton',
        );
        debugPrint(
          '[AppProvider] Current skeleton loading state: $_isSkeletonLoading',
        );

        // Проверяем, что приложение еще не закрыто
        if (!_isAuthorized) {
          debugPrint(
            '[AppProvider] User already logged out, skipping skeleton hide',
          );
          return;
        }

        // Обновляем прогресс - все 2 трека готовы
        _firstTracksDownloaded = _firstTracksTotal;
        _isLoadingFirstTracks = false;

        // ВАЖНО: Проверяем, готов ли трек к показу в плеере
        // Показываем этапы загрузки до тех пор, пока трек не инициализирован
        final audioService = _scheduleService.audioService;
        final currentTrack = audioService.currentTrack;
        final playerState = audioService.playerState;
        final isTrackReady =
            currentTrack != null &&
            (playerState.processingState == ProcessingState.ready ||
                playerState.processingState == ProcessingState.completed ||
                playerState.processingState == ProcessingState.buffering);

        // ВАЖНО: Не показываем экраны онбординга если онбординг уже завершен
        // (т.е. если loading stage уже none или если плеер уже играет)
        final isOnboardingComplete = _currentLoadingStage == LoadingStage.none;
        final isPlayerPlaying = audioService.playing;

        if (isOnboardingComplete || (isPlayerPlaying && isTrackReady)) {
          debugPrint(
            '[AppProvider] Onboarding already completed or player playing with ready track, hiding loading stages',
          );
          // Просто обновляем прогресс, не показываем экраны онбординга
          _currentLoadingStage = LoadingStage.none;
        } else if (!isTrackReady && _isInitialLoading) {
          // Трек еще не готов - продолжаем показывать "смешиваем треки"
          // или ждем инициализации трека
          debugPrint(
            '[AppProvider] Track not ready yet (currentTrack: ${currentTrack?.title}, processingState: ${playerState.processingState}), keeping mixingTracks stage',
          );
          // Оставляем текущий этап (mixingTracks), он будет скрыт когда трек готов
          // Ждем инициализации трека (максимум 5 секунд)
          Future(() async {
            int waitAttempts = 0;
            const maxWaitAttempts = 50; // 50 попыток * 100ms = 5 секунд

            while (waitAttempts < maxWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));

              final track = audioService.currentTrack;
              final state = audioService.playerState;
              final ready =
                  track != null &&
                  (state.processingState == ProcessingState.ready ||
                      state.processingState == ProcessingState.completed ||
                      state.processingState == ProcessingState.buffering);

              if (ready) {
                debugPrint(
                  '[AppProvider] Track ready after wait: ${track.title} (processingState: ${state.processingState})',
                );
                // Трек готов - скрываем этапы загрузки
                _currentLoadingStage = LoadingStage.none;
                notifyListeners();
                break;
              }

              waitAttempts++;
            }

            // Если трек так и не готов - все равно скрываем этапы (чтобы не зависнуть)
            if (_currentLoadingStage != LoadingStage.none) {
              debugPrint(
                '[AppProvider] Track initialization timeout, hiding loading stages anyway',
              );
              _currentLoadingStage = LoadingStage.none;
              notifyListeners();
            }
          });
        } else {
          // Трек готов или это не начальная загрузка - скрываем этапы
          debugPrint(
            '[AppProvider] Track ready or not initial loading, hiding loading stages',
          );
          _currentLoadingStage = LoadingStage.none;
          notifyListeners();
        }

        // Отменяем таймер ожидания загрузки треков
        _trackLoadingTimer?.cancel();

        // Скрываем скелетон только если он был показан при начальной загрузке
        // ВАЖНО: При переключении плейлиста по расписанию skeleton скрывается отдельно
        if (_isSkeletonLoading && _isInitialLoading) {
          _isSkeletonLoading = false;
          _setLoading(false);

          if (_skeletonStartTime != null) {
            final skeletonDuration = DateTime.now().difference(
              _skeletonStartTime!,
            );
            debugPrint(
              '[AppProvider] 🦴 SKELETON SCREEN ENDED (initial loading) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
            _skeletonStartTime = null;
          }
        }

        debugPrint(
          '[AppProvider] After processing - skeleton loading: $_isSkeletonLoading, loading: $_isLoading',
        );

        // АВТОЗАПУСК: автоматически запускаем плеер после готовности первых треков
        // ВАЖНО: Только после того, как splash screen скрыт и трек инициализирован
        // Запускаем автозапуск только если есть активные плейлисты и пользователь не поставил на паузу
        if (!_hasNoActivePlaylists &&
            !_scheduleService.audioService.isPausedByUser) {
          Future(() async {
            // Ждем скрытия splash screen
            int waitAttempts = 0;
            const maxWaitAttempts =
                300; // 300 попыток * 100ms = 30 секунд максимум

            while (_isWaitingForServerResponse &&
                waitAttempts < maxWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              waitAttempts++;

              if (waitAttempts % 50 == 0) {
                debugPrint(
                  '[AppProvider] Waiting for splash screen to hide... (${waitAttempts * 100}ms)',
                );
              }
            }

            if (_isWaitingForServerResponse) {
              debugPrint(
                '[AppProvider] Splash screen timeout (${waitAttempts * 100}ms), proceeding anyway',
              );
            }

            // Теперь ждем инициализации трека в плеере
            if (_currentPlaylist != null) {
              try {
                debugPrint(
                  '[AppProvider] Splash screen hidden, checking track initialization...',
                );

                // Проверяем, что трек инициализирован в плеере
                final audioService = _scheduleService.audioService;

                // Ждем до 5 секунд инициализации трека
                int trackWaitAttempts = 0;
                const maxTrackWaitAttempts =
                    50; // 50 попыток * 100ms = 5 секунд

                while (audioService.currentTrack == null &&
                    trackWaitAttempts < maxTrackWaitAttempts) {
                  await Future.delayed(const Duration(milliseconds: 100));
                  trackWaitAttempts++;
                }

                if (audioService.currentTrack != null) {
                  debugPrint(
                    '[AppProvider] Track initialized in player: ${audioService.currentTrack?.title}',
                  );

                  // ВАЖНО: Проверяем, что экран загрузки скрыт перед автозапуском
                  if (_currentLoadingStage != LoadingStage.none) {
                    debugPrint(
                      '[AppProvider] Loading stage still active ($_currentLoadingStage), waiting before auto-start...',
                    );
                    // Ждем, пока экран загрузки не скрыт
                    int loadingWaitAttempts = 0;
                    const maxLoadingWaitAttempts = 50; // 5 секунд максимум

                    while (_currentLoadingStage != LoadingStage.none &&
                        loadingWaitAttempts < maxLoadingWaitAttempts) {
                      await Future.delayed(const Duration(milliseconds: 100));
                      loadingWaitAttempts++;
                    }

                    if (_currentLoadingStage != LoadingStage.none) {
                      debugPrint(
                        '[AppProvider] Loading stage still active after ${loadingWaitAttempts * 100}ms, skipping auto-start',
                      );
                      return;
                    }
                  }

                  // ВАЖНО: Проверяем, что пользователь все еще не поставил на паузу перед запуском
                  if (!audioService.isPausedByUser) {
                    // Запускаем плеер
                    await audioService.play();
                    debugPrint(
                      '[AppProvider] Player auto-started successfully after tracks ready and splash screen hidden',
                    );
                    notifyListeners();
                  } else {
                    debugPrint(
                      '[AppProvider] User paused playback, skipping auto-start',
                    );
                  }
                } else {
                  debugPrint(
                    '[AppProvider] Track not initialized in player after ${trackWaitAttempts * 100}ms, skipping auto-start',
                  );
                }
              } catch (e) {
                debugPrint(
                  '[AppProvider] Error auto-starting player after tracks ready: $e',
                );
              }
            } else {
              debugPrint(
                '[AppProvider] Current playlist is null, skipping auto-start',
              );
            }
          });
        } else {
          debugPrint(
            '[AppProvider] Skipping auto-start: hasNoActivePlaylists=$_hasNoActivePlaylists, isPausedByUser=${_scheduleService.audioService.isPausedByUser}',
          );
        }

        try {
          notifyListeners();
        } catch (e) {
          debugPrint(
            '[AppProvider] Error calling notifyListeners in onPlaylistReadyWithTwoTracks: $e',
          );
        }
      } catch (e) {
        debugPrint(
          '[AppProvider] Error in onPlaylistReadyWithTwoTracks callback: $e',
        );
        // Принудительно скрываем скелетон даже при ошибке
        _isSkeletonLoading = false;
        _setLoading(false);

        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(
            _skeletonStartTime!,
          );
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (ERROR) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }
        try {
          notifyListeners();
        } catch (e2) {
          debugPrint(
            '[AppProvider] Error calling notifyListeners in catch block: $e2',
          );
        }
      }
      debugPrint(
        '[AppProvider] onPlaylistReadyWithTwoTracks callback FINISHED',
      );
    };

    // Устанавливаем callback для уведомления о начале загрузки
    _scheduleService.onDownloadStarted = () {
      debugPrint('[AppProvider] Download started, setting loading to true');
      _setLoading(true);
    };
  }

  /// Настройка централизованной обработки UnauthorizedException
  void _setupUnauthorizedHandler() {
    // Получаем ApiService из ScheduleService
    final apiService = _scheduleService.apiService;

    // Устанавливаем callback для автоматического logout
    apiService.onUnauthorized = () {
      debugPrint(
        '[AppProvider] Unauthorized access detected - performing automatic logout',
      );
      _performAutomaticLogout();
    };

    debugPrint('[AppProvider] Unauthorized handler configured');
  }

  /// Автоматический logout при получении 401/403/404
  Future<void> _performAutomaticLogout() async {
    debugPrint(
      '[AppProvider] Performing automatic logout due to unauthorized access',
    );

    try {
      // Останавливаем все процессы
      await _scheduleService.logout();

      // Останавливаем фоновую загрузку в кеш-сервисе
      _scheduleService.cacheService.stopBackgroundDownload();

      // Очищаем рекламный сервис
      await _commercialService.clearCache();

      // Очищаем состояние AppProvider
      _isAuthorized = false;
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;
      // Переключение по расписанию

      // Отменяем все таймеры
      _trackLoadingTimer?.cancel();
      _skeletonTimer?.cancel();

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Очищаем предыдущие ошибки
      _clearError();

      // Удаляем сохраненный код
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');

      // Устанавливаем сообщение об ошибке для UI
      _setError(
        'Код доступа был сброшен на сервере. Пожалуйста, авторизуйтесь заново.',
      );

      notifyListeners();

      debugPrint('[AppProvider] Automatic logout completed');
    } catch (e) {
      debugPrint('[AppProvider] Error during automatic logout: $e');
      _setError('Ошибка при выходе из системы');
    }
  }

  @override
  void dispose() {
    _skeletonTimer?.cancel();
    _switchingTimer?.cancel();
    _trackLoadingTimer?.cancel();
    _blacklistLimitCheckTimer?.cancel();
    _previousButtonLoaderTimer?.cancel();
    _pendingPreviousCallback = null;
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _blacklistService.removeListener(_onBlacklistServiceChanged);
    _commercialService.removeListener(_onCommercialServiceChanged);
    super.dispose();
  }

  // Запуск таймера для проверки разблокировки лимита черного списка
  void _startBlacklistLimitCheckTimer() {
    _blacklistLimitCheckTimer?.cancel();
    // Проверяем каждую минуту, чтобы кнопка разблокировалась сразу после истечения часа
    _blacklistLimitCheckTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      // Проверяем, был ли лимит заблокирован и разблокировался ли он
      // isBlockedByLimit() вызывает _cleanOldTimestamps() внутри, поэтому проверяем дважды
      final wasBlocked = _blacklistService.isBlockedByLimit();
      // Подождать немного, чтобы _cleanOldTimestamps успел обновиться
      Future.delayed(const Duration(milliseconds: 100), () {
        final isBlocked = _blacklistService.isBlockedByLimit();

        // Если лимит разблокировался, обновляем UI
        if (wasBlocked && !isBlocked) {
          debugPrint('[AppProvider] Blacklist limit unblocked, updating UI');
          notifyListeners();
        }
      });
    });
  }

  // Запуск лоадера перед переключением на предыдущий трек с задержкой в 5 секунд
  void triggerPreviousButtonLoader(Function() onComplete) {
    // Если уже идет задержка, отменяем предыдущий таймер и callback
    if (_isPreviousButtonLoading) {
      debugPrint(
        '[AppProvider] Previous button loader already active, cancelling previous and starting new',
      );
      _previousButtonLoaderTimer?.cancel();
      _previousButtonLoaderTimer = null;
      _pendingPreviousCallback = null;
    }

    // Сохраняем callback для вызова после задержки
    _pendingPreviousCallback = onComplete;

    // Устанавливаем флаг загрузки и обновляем UI
    _isPreviousButtonLoading = true;
    notifyListeners();

    debugPrint(
      '[AppProvider] Starting 5 second delay before calling previous()',
    );

    // Запускаем таймер на 5 секунд
    _previousButtonLoaderTimer = Timer(const Duration(seconds: 5), () {
      debugPrint(
        '[AppProvider] 5 second delay completed, calling previous() callback',
      );

      // Вызываем сохраненный callback (previous())
      final callback = _pendingPreviousCallback;
      _pendingPreviousCallback = null;
      _previousButtonLoaderTimer = null;

      // Сбрасываем флаг загрузки
      if (_isPreviousButtonLoading) {
        _isPreviousButtonLoading = false;
        notifyListeners();
      }

      // Вызываем callback для переключения на предыдущий трек
      if (callback != null) {
        callback();
      }
    });
  }

  // Отмена ожидания переключения на предыдущий трек (если нужно)
  void cancelPreviousButtonLoader() {
    if (_isPreviousButtonLoading) {
      debugPrint('[AppProvider] Cancelling previous button loader');
      _previousButtonLoaderTimer?.cancel();
      _previousButtonLoaderTimer = null;
      _pendingPreviousCallback = null;
      _isPreviousButtonLoading = false;
      notifyListeners();
    }
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;

    // Обновляем текущий плейлист из ScheduleService
    final newActivePlaylist = _scheduleService.currentActivePlaylist;

    // ВАЖНО: Проверяем не только наличие активных плейлистов,
    // но и наличие треков в мега-плейлисте (минимум 2)
    // чтобы не показывать схлопнутый плеер без данных
    final megaPlaylistTracks = _scheduleService.megaPlaylistTracks;
    final currentTracksCount = megaPlaylistTracks.length;
    final hasActivePlaylists = newActivePlaylist != null;
    final hasEnoughTracks = currentTracksCount >= 2;
    final hasActiveNow = hasActivePlaylists && hasEnoughTracks;

    // ВАЖНО: Отслеживаем изменение количества треков для обновления состояния кнопки черного списка
    // Если количество треков изменилось и пересекло порог 15, принудительно обновляем UI
    final tracksCountChanged =
        currentTracksCount != _lastMegaPlaylistTracksCount;
    final previousCanAdd = _lastMegaPlaylistTracksCount > 15;
    final currentCanAdd = currentTracksCount > 15;
    final blacklistButtonStateChanged = previousCanAdd != currentCanAdd;

    debugPrint(
      '[AppProvider] Schedule changed: hasActivePlaylists=$hasActivePlaylists, hasEnoughTracks=$hasEnoughTracks (${currentTracksCount} tracks), hasActiveNow=$hasActiveNow',
    );
    debugPrint(
      '[AppProvider] Tracks count changed: $tracksCountChanged, blacklist button state changed: $blacklistButtonStateChanged (was: $_lastMegaPlaylistTracksCount, now: $currentTracksCount)',
    );

    // Сохраняем новое количество треков
    _lastMegaPlaylistTracksCount = currentTracksCount;

    // Если появились активные плейлисты И есть треки, сбрасываем флаг
    // НЕ сбрасываем флаг пока нет треков, чтобы не показывать пустой плеер
    if (hasActiveNow && _hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] Active playlists with tracks detected, resetting hasNoActivePlaylists flag',
      );
      _hasNoActivePlaylists = false;
      // Убеждаемся, что текущий плейлист обновлен
      if (_currentPlaylist == null ||
          _currentPlaylist!.id != newActivePlaylist.id) {
        _currentPlaylist = newActivePlaylist;
        debugPrint(
          '[AppProvider] Updated current playlist to: ${newActivePlaylist.name}',
        );
      }
    } else if (!hasActivePlaylists && _playlists.isNotEmpty) {
      // Если есть плейлисты с сервера, но нет активных - это нормально
      final wasNoActivePlaylists = _hasNoActivePlaylists;
      _hasNoActivePlaylists = true;
      debugPrint(
        '[AppProvider] No active playlists by schedule - setting no active playlists flag',
      );
      
      // ВАЖНО: Скрываем skeleton когда показалось, что нет активных плейлистов
      if (!wasNoActivePlaylists && _isSkeletonLoading) {
        _isSkeletonLoading = false;
        _setLoading(false);
        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (no active playlists shown) - Duration: ${skeletonDuration.inMilliseconds}ms',
          );
          _skeletonStartTime = null;
        }
      }
    } else if (hasActivePlaylists && !hasEnoughTracks) {
      // Если есть активные плейлисты, но еще нет треков - не сбрасываем флаг
      // чтобы не показывать схлопнутый плеер
      debugPrint(
        '[AppProvider] Active playlists detected but not enough tracks (${megaPlaylistTracks.length} < 2), keeping hasNoActivePlaylists flag',
      );
      // Оставляем _hasNoActivePlaylists как есть (не меняем)
    }

    // Обновляем текущий плейлист
    _currentPlaylist = newActivePlaylist;

    // ВАЖНО: Всегда вызываем notifyListeners() для обновления UI,
    // особенно если изменилось состояние кнопки черного списка
    notifyListeners();

    // Дополнительно уведомляем, если изменилось состояние кнопки черного списка
    // Это гарантирует обновление кнопки даже если другие изменения не произошли
    if (blacklistButtonStateChanged) {
      debugPrint(
        '[AppProvider] Blacklist button state changed, forcing UI update',
      );
      // Небольшая задержка для гарантированного обновления UI
      Future.delayed(const Duration(milliseconds: 100), () {
        notifyListeners();
      });
    }
  }

  bool _hideDownloadingTracksStageIfReady(String reason) {
    final bool stageActive =
        _currentLoadingStage == LoadingStage.downloadingTracks ||
        _isLoadingFirstTracks;

    if (!stageActive) {
      return false;
    }

    final bool playerReady = _scheduleService.audioService.playing;
    final bool tracksReady =
        _firstTracksDownloaded >= _firstTracksTotal && _firstTracksTotal > 0;
    final bool megaPlaylistReady =
        _scheduleService.megaPlaylistTracks.length >= 2;

    if (playerReady || tracksReady || megaPlaylistReady) {
      debugPrint(
        '[AppProvider] Hiding "Downloading first tracks" stage ($reason). playerReady=$playerReady, tracksReady=$tracksReady, megaPlaylistReady=$megaPlaylistReady',
      );
      _currentLoadingStage = LoadingStage.none;
      _isLoadingFirstTracks = false;
      if (_firstTracksDownloaded < _firstTracksTotal && _firstTracksTotal > 0) {
        _firstTracksDownloaded = _firstTracksTotal;
      }
      notifyListeners();
      return true;
    }

    return false;
  }

  void _onBlacklistServiceChanged() {
    // ВАЖНО: При работе с черным списком НИКОГДА не показываем экраны онбординга
    // Принудительно устанавливаем loading stage в none перед обработкой изменения черного списка
    if (_currentLoadingStage != LoadingStage.none && !_isInitialLoading) {
      debugPrint(
        '[AppProvider] Blacklist changed: forcing loading stage to none (was: $_currentLoadingStage)',
      );
      _currentLoadingStage = LoadingStage.none;
    }

    // Перефильтровываем треки в текущем плейлисте при изменении черного списка
    // Только если онбординг не идет (isInitialLoading = false)
    if (_currentPlaylist != null && !_isInitialLoading) {
      debugPrint('[AppProvider] Blacklist changed, refiltering playlist');
      _scheduleService.audioService.refilterCurrentPlaylist();
    } else {
      debugPrint(
        '[AppProvider] Blacklist changed, but skipping refilter (initial loading: $_isInitialLoading, playlist: ${_currentPlaylist != null})',
      );
    }

    // Уведомляем об изменениях в черном списке
    notifyListeners();
  }

  void _onCommercialServiceChanged() {
    // Уведомляем об изменениях в рекламном сервисе
    debugPrint('[AppProvider] Commercial service changed, updating UI');
    notifyListeners();
  }

  // Метод _checkPlaylistReadinessAfterSetup удален - плейлисты переключаются только по расписанию

  void _onNotificationReceived(String notification) {
    switch (notification) {
      case 'internet_lost':
        // Не показываем ошибку "нет интернета" если есть треки в кеше
        if (!_hasCachedTracks()) {
          _setError('Нет подключения к интернету');
        }
        break;
      case 'internet_restored':
        _clearError();
        break;
      case 'no_cached_tracks':
        _setError('Нет скачанных треков для воспроизведения');
        break;
      case 'playlist_ready':
        _clearError(); // Убираем любые ошибки когда плейлист готов
        debugPrint('[AppProvider] Playlist is ready to play');
        break;
      case 'playlists_empty':
        debugPrint(
          '[AppProvider] Received empty playlists notification - checking if auth code is invalid',
        );
        // Устанавливаем флаг пустых плейлистов
        _hasEmptyPlaylists = true;
        _currentPlaylist = null;
        notifyListeners();
        break;
      case 'unauthorized':
        debugPrint(
          '[AppProvider] Unauthorized access detected - performing logout',
        );
        // Выполняем автоматический logout при недействительности кода
        _performAutomaticLogout();
        break;
      case 'playlist_switched':
        debugPrint('[AppProvider] Playlist switched notification received');
        // Уведомляем UI об изменении плейлиста
        notifyListeners();
        break;
      // Удален случай 'auth_code_invalidated' - теперь автоматический logout
      // происходит только при явных ошибках авторизации (401/403/404 или "Unauthorized" в ответе)
    }
  }

  // Проверяем, есть ли треки в кеше
  bool _hasCachedTracks() {
    if (_currentPlaylist == null) return false;

    // Проверяем через ScheduleService, есть ли скачанные треки
    final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
      _currentPlaylist!.id,
    );
    return downloadedCount > 0;
  }

  // Обработка ситуации когда все треки в плейлисте заблокированы
  void _onAllTracksBlacklisted(Playlist? currentPlaylist) {
    debugPrint(
      '[AppProvider] All tracks blacklisted in playlist: ${currentPlaylist?.name}',
    );

    if (currentPlaylist == null) return;

    // Ищем следующий доступный плейлист
    Playlist? nextPlaylist = _findNextAvailablePlaylist(currentPlaylist);

    if (nextPlaylist != null) {
      debugPrint(
        '[AppProvider] Switching to next available playlist: ${nextPlaylist.name}',
      );

      // Переключаемся на следующий плейлист
      updateCurrentPlaylist(force: nextPlaylist);
    } else {
      debugPrint(
        '[AppProvider] No available playlists found, all tracks might be blacklisted',
      );
      // Показываем уведомление пользователю
      _setError('Все треки во всех плейлистах заблокированы');
    }
  }

  // Поиск следующего доступного плейлиста (с незаблокированными треками)
  Playlist? _findNextAvailablePlaylist(Playlist currentPlaylist) {
    if (_playlists.isEmpty) return null;

    debugPrint('[AppProvider] Looking for next available playlist...');
    debugPrint('[AppProvider] Current playlist: ${currentPlaylist.name}');

    // 1. Сначала ищем активный плейлист по расписанию
    Playlist? activeBySchedule = _getActivePlaylistBySchedule();
    if (activeBySchedule != null) {
      debugPrint(
        '[AppProvider] Found active playlist by schedule: ${activeBySchedule.name}',
      );

      if (activeBySchedule.id != currentPlaylist.id &&
          _hasAvailableTracks(activeBySchedule)) {
        debugPrint(
          '[AppProvider] Active playlist has available tracks, switching to it',
        );
        return activeBySchedule;
      } else if (activeBySchedule.id == currentPlaylist.id) {
        debugPrint(
          '[AppProvider] Active playlist is the same as current, looking for alternatives',
        );
      } else {
        debugPrint(
          '[AppProvider] Active playlist has no available tracks, looking for alternatives',
        );
      }
    } else {
      debugPrint('[AppProvider] No active playlist by schedule found');
    }

    // 2. Если активного по расписанию нет или он недоступен, ищем следующий по расписанию
    Playlist? nextBySchedule = getNextPlaylist();
    if (nextBySchedule != null &&
        nextBySchedule.id != currentPlaylist.id &&
        _hasAvailableTracks(nextBySchedule)) {
      debugPrint(
        '[AppProvider] Found next playlist by schedule: ${nextBySchedule.name}',
      );
      return nextBySchedule;
    }

    // 3. Если нет активных по расписанию, ищем любой доступный (но не текущий)
    debugPrint('[AppProvider] Looking for any available playlist...');
    for (Playlist playlist in _playlists) {
      // debugPrint(
      //   '[AppProvider] Checking playlist: ${playlist.name} (ID: ${playlist.id})',
      // );
      // debugPrint(
      //   '[AppProvider] Is different from current: ${playlist.id != currentPlaylist.id}',
      // );
      // debugPrint(
      //   '[AppProvider] Has available tracks: ${_hasAvailableTracks(playlist)}',
      // );

      if (playlist.id != currentPlaylist.id && _hasAvailableTracks(playlist)) {
        debugPrint('[AppProvider] Found available playlist: ${playlist.name}');
        return playlist;
      }
    }

    debugPrint('[AppProvider] No available playlists found');
    return null;
  }

  // Получение активного плейлиста по расписанию
  Playlist? _getActivePlaylistBySchedule() {
    // Используем синхронизированное время из ScheduleService
    final now = _scheduleService.getNowSynced();
    debugPrint(
      '[AppProvider] Checking for active playlist at: ${now.toString()}',
    );

    // Получаем все активные плейлисты
    final activePlaylists = _playlists
        .where((playlist) => playlist.isActiveAt(now))
        .toList();

    if (activePlaylists.isEmpty) {
      debugPrint('[AppProvider] No active playlists found');
      return null;
    }

    debugPrint(
      '[AppProvider] Found ${activePlaylists.length} active playlists',
    );

    // Возвращаем первый активный плейлист
    final selectedPlaylist = activePlaylists.first;
    debugPrint(
      '[AppProvider] Selected active playlist: ${selectedPlaylist.name}',
    );
    return selectedPlaylist;
  }

  // Проверка есть ли в плейлисте незаблокированные треки
  bool _hasAvailableTracks(Playlist playlist) {
    List<Track> availableTracks = _blacklistService.filterPlaylistTracks(
      playlist.tracks,
    );
    final hasTracks = availableTracks.isNotEmpty;
    debugPrint(
      '[AppProvider] Playlist ${playlist.name} has ${availableTracks.length} available tracks out of ${playlist.tracks.length}',
    );
    return hasTracks;
  }

  // Геттеры
  bool get isLoading =>
      _isLoading; // Только для ожидания загрузки первых треков
  bool get isAuthorized => _isAuthorized; // Состояние авторизации
  bool get isInitialLoading => _isInitialLoading;
  bool get isApiLoading => _isApiLoading;
  bool get isPlaylistLoading => _isSkeletonLoading; // Используем новый флаг
  bool get isPlaylistSwitching => _isPlaylistSwitching; // Новый геттер
  bool get isRefreshingPlaylists =>
      _isRefreshingPlaylists; // Обновление плейлистов
  bool get isMegaPlaylistRefreshing => _isMegaPlaylistRefreshing;
  bool get isAuthenticated => _isAuthorized;
  String? get authCode => _authCode;
  String? get errorMessage => _errorMessage;
  List<Playlist> get playlists => _playlists;
  List<Track> get megaPlaylistTracks =>
      List.unmodifiable(_scheduleService.megaPlaylistTracks);
  Future<void> refreshMegaPlaylist() async {
    if (_isMegaPlaylistRefreshing) {
      debugPrint(
        '[AppProvider] Mega playlist refresh already in progress, skipping manual request',
      );
      return;
    }

    _isMegaPlaylistRefreshing = true;
    notifyListeners();

    try {
      debugPrint('[AppProvider] Manual mega playlist refresh started');
      await _scheduleService.refreshMegaPlaylistManually();
      await _scheduleService.audioService.refreshDownloadedTracks();
      debugPrint(
        '[AppProvider] Manual mega playlist refresh completed (${_scheduleService.megaPlaylistTracks.length} tracks)',
      );
    } catch (e, stackTrace) {
      debugPrint('[AppProvider] Error refreshing mega playlist manually: $e');
      debugPrint(stackTrace.toString());
    } finally {
      _isMegaPlaylistRefreshing = false;
      notifyListeners();
    }
  }

  List<Track> get playbackHistory {
    final historyIds = _scheduleService.audioService.playedTracksHistoryIds;
    final historyPosition =
        _scheduleService.audioService.currentHistoryPosition;

    if (historyIds.isEmpty) return const <Track>[];

    // ВАЖНО: Возвращаем историю в обратном порядке (последние треки первыми)
    // и не фильтруем повторяющиеся треки - каждый раз когда трек играл,
    // он должен быть отдельной записью в истории
    final historyTracks = <Track>[];

    for (final trackId in historyIds.reversed) {
      final track = _scheduleService.getTrackById(trackId);
      if (track != null) {
        // Добавляем все треки, включая повторяющиеся - это реальная история воспроизведения
        historyTracks.add(track);
      }
    }

    final currentTrack = _scheduleService.audioService.currentTrack;
    final hasActiveHistoryNavigation = historyPosition != null;

    // ВАЖНО: Текущий трек добавляем только если мы не в режиме навигации по истории
    // и только если он еще не был добавлен в историю через playedTracksHistoryIds
    if (currentTrack != null && !hasActiveHistoryNavigation) {
      // Проверяем, был ли текущий трек уже добавлен в историю
      // (он должен быть первым в истории, если только что начал играть)
      final isCurrentAlreadyInHistory =
          historyTracks.isNotEmpty && historyTracks.first.id == currentTrack.id;

      if (!isCurrentAlreadyInHistory) {
        // Добавляем текущий трек в начало истории только если его там еще нет
        historyTracks.insert(0, currentTrack);
      }
    }

    return List.unmodifiable(historyTracks);
  }

  // Получение только активных плейлистов (для интерфейса)
  List<Playlist> get activePlaylists {
    final now = _scheduleService.getNowSynced();
    return _playlists.where((playlist) => playlist.isActiveAt(now)).toList();
  }

  Playlist? get currentPlaylist => _currentPlaylist;
  Track? get currentTrack => _scheduleService.audioService.currentTrack;

  // Получение названия текущего плейлиста с поддержкой множественных плейлистов
  String get currentPlaylistName =>
      _scheduleService.audioService.currentPlaylistName;
  ScheduleService get scheduleService => _scheduleService;
  BlacklistService get blacklistService => _blacklistService;
  CommercialService get commercialService => _commercialService;
  // Удален геттер isUserSelectedPlaylist - плейлисты переключаются только по расписанию
  bool get isSkeletonLoading => _isSkeletonLoading;
  bool get isAddingToBlacklist => _isAddingToBlacklist;
  bool get hasEmptyPlaylists => _hasEmptyPlaylists;
  bool get hasNoActivePlaylists => _hasNoActivePlaylists;
  bool get isLoadingFirstTracks => _isLoadingFirstTracks;
  int get firstTracksDownloaded => _firstTracksDownloaded;
  int get firstTracksTotal => _firstTracksTotal;
  bool get isPreviousButtonLoading => _isPreviousButtonLoading;
  bool get isWaitingForServerResponse => _isWaitingForServerResponse;
  LoadingStage get currentLoadingStage => _currentLoadingStage;

  // Получение количества треков в мега-плейлисте (для проверки возможности добавления в черный список)
  int get megaPlaylistTracksCount {
    return _scheduleService.megaPlaylistTracks.length;
  }

  // Проверка, можно ли добавлять в черный список (нужно больше 15 треков в мега-плейлисте)
  // Проверяем мега-плейлист, так как это основной источник треков
  // Также проверяем лимит добавлений за час
  bool get canAddToBlacklist {
    const minTracksRequired = 15;
    final hasEnoughTracks = megaPlaylistTracksCount > minTracksRequired;
    final isNotBlockedByLimit = !_blacklistService.isBlockedByLimit();
    return hasEnoughTracks && isNotBlockedByLimit;
  }

  // Получение сообщения об ошибке лимита (для отображения в UI)
  String? get blacklistLimitMessage {
    if (_blacklistService.isBlockedByLimit()) {
      return _blacklistService.getLimitErrorMessage();
    }
    return null;
  }

  // Геттер для проверки загрузки
  bool get isDownloading => _scheduleService.isDownloading;

  // Геттеры для рекламы
  int get commercialsCount => _commercialService.commercials.length;
  bool get areCommercialsDownloaded =>
      _commercialService.areAllCommercialsDownloaded();

  // Получить количество скачанных рекламных треков
  int get downloadedCommercialTracksCount {
    int count = 0;
    for (final commercial in _commercialService.commercials) {
      for (final track in commercial.tracks) {
        if (track.localPath != null) {
          final file = File(track.localPath!);
          if (file.existsSync()) {
            count++;
          }
        }
      }
    }
    return count;
  }

  // Получить общее количество рекламных треков
  int get totalCommercialTracksCount {
    int count = 0;
    for (final commercial in _commercialService.commercials) {
      count += commercial.tracks.length;
    }
    return count;
  }

  // Публичный метод для проверки авторизации
  Future<bool> checkAuthorization(String code) async {
    try {
      debugPrint('[AppProvider] Checking authorization for code: $code');

      // Очищаем предыдущие ошибки
      _clearError();

      // Устанавливаем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (checkAuthorization) at ${_splashStartTime}',
      );
      notifyListeners();

      // Создаем временный ApiService для проверки авторизации
      final apiService = ApiService();

      // Пытаемся загрузить плейлисты - если успешно, значит код валидный
      // Включаем проверку авторизации для ручного ввода кода
      final playlists = await apiService.getPlaylists(code, checkAuth: true);

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      debugPrint(
        '[AppProvider] Authorization successful, found ${playlists.length} playlists',
      );
      return true;
    } catch (e) {
      debugPrint('[AppProvider] Authorization failed: $e');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Детальная обработка различных типов ошибок
      String errorMessage;

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа') ||
          e.toString().contains('Unauthorized')) {
        errorMessage = 'Неверный код доступа';
        debugPrint('[AppProvider] Invalid code detected');
      } else if (e.toString().contains('timeout') ||
          e.toString().contains('TimeoutException') ||
          e.toString().contains('connection timeout')) {
        errorMessage =
            'Превышено время ожидания. Проверьте интернет соединение';
        debugPrint('[AppProvider] Timeout error detected');
      } else if (e.toString().contains('SocketException') ||
          e.toString().contains('connection') ||
          e.toString().contains('network')) {
        errorMessage = 'Нет подключения к интернету. Проверьте соединение';
        debugPrint('[AppProvider] Network error detected');
      } else if (e.toString().contains('500') ||
          e.toString().contains('Internal Server Error')) {
        errorMessage = 'Ошибка сервера. Попробуйте позже';
        debugPrint('[AppProvider] Server error detected');
      } else {
        errorMessage = 'Ошибка авторизации. Проверьте код и соединение';
        debugPrint('[AppProvider] Unknown error: $e');
      }

      // Устанавливаем сообщение об ошибке
      _setError(errorMessage);

      return false;
    }
  }

  // Инициализация с сохраненным кодом (без проверки авторизации)
  Future<void> initializeWithSavedCode(String code) async {
    try {
      debugPrint('[AppProvider] Initializing with saved code: $code');

      // Очищаем предыдущие ошибки
      _clearError();

      _setLoading(true);
      _isInitialLoading = true;

      // Устанавливаем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (initializeWithSavedCode) at ${_splashStartTime}',
      );
      notifyListeners();

      // Пытаемся инициализировать ScheduleService с сохраненным кодом
      // БЕЗ проверки авторизации через API
      bool playlistsLoaded = false;
      bool splashHidden = false;
      const minSplashDuration = Duration(seconds: 3); // Минимум 3 секунды
      Timer? minSplashTimer;

      final success = await _scheduleService.initialize(
        code,
        checkAuth: false,
        onPlaylistsLoaded: () {
          // ВАЖНО: Скрываем splash screen после загрузки плейлистов
          // но не раньше чем через 3 секунды после начала
          if (!playlistsLoaded) {
            playlistsLoaded = true;

            final elapsed = _splashStartTime != null
                ? DateTime.now().difference(_splashStartTime!)
                : Duration.zero;

            final remaining = minSplashDuration - elapsed;

            if (remaining.inMilliseconds > 0 && !splashHidden) {
              // Ждем минимальное время показа splash screen
              minSplashTimer = Timer(remaining, () {
                if (!splashHidden) {
                  splashHidden = true;
                  _isWaitingForServerResponse = false;
                  if (_splashStartTime != null) {
                    final splashDuration = DateTime.now().difference(
                      _splashStartTime!,
                    );
                    debugPrint(
                      '[AppProvider] ✅ SPLASH SCREEN ENDED (MIN TIME REACHED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
                    );
                  }
                  notifyListeners();
                }
              });
            } else {
              // Минимальное время уже прошло, скрываем сразу
              if (!splashHidden) {
                splashHidden = true;
                _isWaitingForServerResponse = false;
                if (_splashStartTime != null) {
                  final splashDuration = DateTime.now().difference(
                    _splashStartTime!,
                  );
                  debugPrint(
                    '[AppProvider] ✅ SPLASH SCREEN ENDED (PLAYLISTS LOADED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
                  );
                }
                notifyListeners();
              }
            }
          }
        },
      );

      // Максимальное время показа splash screen - 10 секунд
      Timer(const Duration(seconds: 10), () {
        if (!splashHidden) {
          splashHidden = true;
          minSplashTimer?.cancel();
          _isWaitingForServerResponse = false;
          if (_splashStartTime != null) {
            final splashDuration = DateTime.now().difference(_splashStartTime!);
            debugPrint(
              '[AppProvider] ✅ SPLASH SCREEN ENDED (MAX TIME REACHED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
          }
          notifyListeners();
        }
      });

      if (success) {
        // Устанавливаем состояние авторизации
        _authCode = code;
        _isAuthorized = true;
        _playlists = _scheduleService.playlists;

        // Завершаем инициализацию ScheduleService
        _scheduleService.finishInitialization();

        // Если splash screen еще не скрыт (callback не сработал), скрываем его
        if (!playlistsLoaded) {
          final elapsed = _splashStartTime != null
              ? DateTime.now().difference(_splashStartTime!)
              : Duration.zero;

          final remaining = minSplashDuration - elapsed;

          if (remaining.inMilliseconds > 0) {
            // Ждем минимальное время
            await Future.delayed(remaining);
          }

          if (!splashHidden) {
            splashHidden = true;
            _isWaitingForServerResponse = false;
            if (_splashStartTime != null) {
              final splashDuration = DateTime.now().difference(
                _splashStartTime!,
              );
              debugPrint(
                '[AppProvider] ✅ SPLASH SCREEN ENDED (INIT COMPLETE) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
              );
            }
            notifyListeners();
          }
        }

        await Future.delayed(
          const Duration(milliseconds: 100),
        ); // Даем UI время обновиться

        // Переходим к настройке плеера (скелетон будет показан внутри)
        // ВАЖНО: Это происходит ПОСЛЕ скрытия splash screen
        await _setupPlayerAfterAuth();

        notifyListeners();
        debugPrint('[AppProvider] Initialization with saved code successful');
      } else {
        // Если инициализация не удалась, показываем экран авторизации
        debugPrint(
          '[AppProvider] Initialization with saved code failed, showing auth screen',
        );
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);

        // Сбрасываем флаг ожидания ответа от сервера при неудаче
        _isWaitingForServerResponse = false;

        notifyListeners();
      }
    } catch (e) {
      debugPrint('[AppProvider] Error in initializeWithSavedCode: $e');
      debugPrint('[AppProvider] Error type: ${e.runtimeType}');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Проверяем, является ли это ошибкой закрытия приложения
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        debugPrint(
          '[AppProvider] App disposal error in initializeWithSavedCode, not showing to user: $e',
        );
        return;
      }

      // Проверяем, является ли ошибка связанной с недействительным кодом
      if (e.toString().contains('401') ||
          e.toString().contains('403') ||
          e.toString().contains('404') ||
          e.toString().contains('Неверный код') ||
          e.toString().contains('код доступа')) {
        debugPrint(
          '[AppProvider] Saved code is invalid, clearing it and showing auth screen',
        );

        // Очищаем сохраненный код
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('auth_code');

        // Показываем экран авторизации
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);
        _setError('Код доступа недействителен, введите новый код');
        notifyListeners();
      } else {
        // Для других ошибок (сеть, сервер) показываем экран авторизации
        _isAuthorized = false;
        _isInitialLoading = false;
        _setLoading(false);
        _setError(
          'Ошибка загрузки данных, проверьте интернет и попробуйте войти заново',
        );
        notifyListeners();
      }
    }
  }

  // Инициализация приложения
  Future<void> initialize() async {
    debugPrint('[AppProvider] 🚀 INITIALIZE METHOD CALLED');
    debugPrint('[AppProvider] ===== INITIALIZE STARTED =====');
    debugPrint('[AppProvider] INITIALIZE STARTED');

    // Очищаем все ошибки при инициализации
    _clearError();

    // ВАЖНО: Проверяем сохраненный код ДО установки _isAuthorized = false
    // чтобы не показывать экран авторизации, если код есть
    final prefs = await SharedPreferences.getInstance();
    final savedCode = prefs.getString('auth_code');
    
    if (savedCode != null) {
      // Есть сохраненный код - временно устанавливаем авторизацию как true
      // и включаем splash screen, чтобы не показывать экран авторизации во время проверки
      _isAuthorized = true;
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint('[AppProvider] Found saved code, temporarily setting isAuthorized = true and showing splash screen');
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (initialize) at $_splashStartTime',
      );
      notifyListeners(); // Уведомляем UI, чтобы показать splash screen вместо auth screen
    } else {
      // Нет сохраненного кода - показываем экран авторизации
      _isAuthorized = false;
      debugPrint('[AppProvider] No saved code, setting isAuthorized = false');
    }
    
    _isInitialLoading = true;

    debugPrint('[AppProvider] Starting initialization...');

    // Скелетон будет управляться через таймер ожидания загрузки треков

    try {
      debugPrint('[AppProvider] Starting _performInitialization...');
      await _performInitialization();
      debugPrint('[AppProvider] _performInitialization completed successfully');
    } catch (e) {
      debugPrint('[AppProvider] Exception in initialize: $e');
      debugPrint('[AppProvider] Exception type: ${e.runtimeType}');

      // Проверяем, является ли это ошибкой, которую нужно показать пользователю
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        // Это ошибки, связанные с закрытием приложения - не показываем их пользователю
        debugPrint('[AppProvider] App disposal error, not showing to user: $e');
      } else {
        // Только для реальных ошибок показываем сообщение
        _setError('Ошибка инициализации: $e');
      }
    } finally {
      debugPrint('[AppProvider] Initialization completed');
      // _isInitialLoading будет установлен в false в _performInitialization()
      // после проверки сохраненного кода
    }
    debugPrint('[AppProvider] ===== INITIALIZE FINISHED =====');
  }

  Future<void> _performInitialization() async {
    debugPrint('[AppProvider] 🔧 _PERFORM_INITIALIZATION METHOD CALLED');
    debugPrint('[AppProvider] ===== _PERFORM_INITIALIZATION STARTED =====');
    debugPrint('[AppProvider] _performInitialization started');
    debugPrint('[AppProvider] Loading blacklist...');
    // Загружаем черный список
    await _blacklistService.loadBlacklist();
    debugPrint('[AppProvider] Blacklist loaded successfully');

    debugPrint('[AppProvider] Syncing NTP time...');
    try {
      // Добавляем таймаут для NTP синхронизации (10 секунд)
      await _scheduleService.syncNtpTime().timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          debugPrint('[AppProvider] NTP sync timeout - using device time');
          throw TimeoutException(
            'NTP sync timeout',
            const Duration(seconds: 10),
          );
        },
      );
    } catch (e) {
      debugPrint('[AppProvider] NTP sync failed: $e');
      // Продолжаем работу с системным временем
      debugPrint('[AppProvider] Continuing with device time');
    }
    debugPrint('[AppProvider] NTP sync completed');
    debugPrint('[AppProvider] Getting SharedPreferences...');
    final prefs = await SharedPreferences.getInstance();
    debugPrint('[AppProvider] SharedPreferences obtained');
    final savedCode = prefs.getString('auth_code');
    debugPrint(
      '[AppProvider] Saved code retrieved: ${savedCode != null ? 'EXISTS' : 'NULL'}',
    );

    if (savedCode != null) {
      debugPrint('[AppProvider] Found saved code: $savedCode');

      // Устанавливаем splash screen для инициализации с сохраненным кодом
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (_performInitialization) at ${_splashStartTime}',
      );
      notifyListeners();

      // Проверяем интернет
      debugPrint('[AppProvider] Checking internet connection...');
      try {
        final connectivity = await Connectivity().checkConnectivity();
        final hasInternet = !connectivity.contains(ConnectivityResult.none);
        debugPrint('[AppProvider] Internet connection result: $hasInternet');

        if (!hasInternet) {
          // Нет интернета - не пускаем в плеер, требуем авторизацию
          debugPrint(
            '[AppProvider] No internet connection, requiring authentication',
          );
          _setError(
            'Нет интернет подключения, проверьте интернет чтобы авторизоваться',
          );
          _isAuthorized = false;
          _currentPlaylist = null;
          _isInitialLoading = false;

          // Сбрасываем splash screen при отсутствии интернета
          _isWaitingForServerResponse = false;
          if (_splashStartTime != null) {
            final splashDuration = DateTime.now().difference(_splashStartTime!);
            debugPrint(
              '[AppProvider] ✅ SPLASH SCREEN ENDED (NO INTERNET) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
          }

          return;
        }
      } catch (e) {
        debugPrint('[AppProvider] Internet connection check failed: $e');
        // Если проверка интернета не удалась, продолжаем авторизацию
        debugPrint(
          '[AppProvider] Continuing with authentication despite connectivity check failure',
        );
      }

      // Пропускаем проверку скорости интернета - позволяем авторизации работать с любым интернетом
      debugPrint(
        '[AppProvider] Skipping internet speed check - allowing authentication with any connection',
      );

      // Интернет быстрый - выполняем инициализацию с сохраненным кодом
      debugPrint('[AppProvider] Starting initialization with saved code...');
      await initializeWithSavedCode(savedCode);
    } else {
      // Нет сохраненного кода - показываем экран авторизации
      debugPrint('[AppProvider] No saved code, showing auth screen');
      debugPrint('[AppProvider] Setting _isInitialLoading = false');
      _isInitialLoading = false;
      debugPrint('[AppProvider] _isInitialLoading is now: $_isInitialLoading');
      debugPrint('[AppProvider] Calling notifyListeners()...');
      notifyListeners();
      debugPrint('[AppProvider] notifyListeners() completed');
    }

    debugPrint('[AppProvider] _performInitialization completed');

    // ВАЖНО: Убеждаемся, что сплеш-скрин сброшен в конце инициализации
    if (_isWaitingForServerResponse) {
      debugPrint(
        '[AppProvider] Force resetting splash screen at end of initialization',
      );
      _isWaitingForServerResponse = false;
      if (_splashStartTime != null) {
        final splashDuration = DateTime.now().difference(_splashStartTime!);
        debugPrint(
          '[AppProvider] ✅ SPLASH SCREEN ENDED (FORCE RESET) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }
      notifyListeners();
    }

    debugPrint('[AppProvider] ===== _PERFORM_INITIALIZATION FINISHED =====');
    return;
  }

  // Инициализация с кодом безопасности
  Future<bool> initializeWithCode(String code, {bool showErrors = true}) async {
    // Очищаем предыдущие ошибки перед началом инициализации
    _clearError();

    _setLoading(true);
    _isInitialLoading = true;

    try {
      debugPrint('[AppProvider] Starting initialization with code: $code');

      // Сначала проверяем авторизацию через API
      final isAuthorized = await checkAuthorization(code);

      if (!isAuthorized) {
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }

      // Устанавливаем флаг ожидания ответа от сервера для инициализации ScheduleService
      _isWaitingForServerResponse = true;
      _splashStartTime = DateTime.now();
      debugPrint(
        '[AppProvider] 🚀 SPLASH SCREEN STARTED (initializeWithCode) at ${_splashStartTime}',
      );

      // ВАЖНО: Показываем этап "Скачиваем первые песни" СРАЗУ после авторизации,
      // ДО начала скачивания в initialize(), чтобы видеть реальный прогресс
      // НО только если плеер еще не играет
      if (!_scheduleService.audioService.playing) {
        _currentLoadingStage = LoadingStage.downloadingTracks;
        _isLoadingFirstTracks = true;
        _firstTracksDownloaded = 0;
        _firstTracksTotal = 2;
        
        // Показываем skeleton при инициализации плеера
        if (!_isSkeletonLoading) {
          _isSkeletonLoading = true;
          _skeletonStartTime = DateTime.now();
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN STARTED (initialization) at $_skeletonStartTime',
          );
        }
        
        debugPrint(
          '[AppProvider] 🎯 STAGE: Downloading first tracks (showing BEFORE initialize)...',
        );
        notifyListeners();
        _hideDownloadingTracksStageIfReady(
          'initializeWithCode immediate availability check',
        );
      } else {
        debugPrint(
          '[AppProvider] Player already playing, skipping "Downloading first tracks" screen',
        );
        _currentLoadingStage = LoadingStage.none;
        _isLoadingFirstTracks = false;
        _firstTracksDownloaded = _firstTracksTotal;
      }

      // Инициализируем ScheduleService, но скроем splash screen сразу после загрузки плейлистов
      // Для этого передаем callback для скрытия splash screen
      bool playlistsLoaded = false;
      bool splashHidden = false;
      const minSplashDuration = Duration(seconds: 3); // Минимум 3 секунды

      // Запускаем таймер для гарантированного минимума показа splash screen
      Timer? minSplashTimer;

      final success = await _scheduleService.initialize(
        code,
        checkAuth: true,
        onPlaylistsLoaded: () {
          // ВАЖНО: Скрываем splash screen СРАЗУ после загрузки плейлистов
          // но не раньше чем через 3 секунды после начала
          if (!playlistsLoaded) {
            playlistsLoaded = true;

            final elapsed = _splashStartTime != null
                ? DateTime.now().difference(_splashStartTime!)
                : Duration.zero;

            final remaining = minSplashDuration - elapsed;

            if (remaining.inMilliseconds > 0 && !splashHidden) {
              // Ждем минимальное время показа splash screen
              minSplashTimer = Timer(remaining, () {
                if (!splashHidden) {
                  splashHidden = true;
                  _isWaitingForServerResponse = false;
                  if (_splashStartTime != null) {
                    final splashDuration = DateTime.now().difference(
                      _splashStartTime!,
                    );
                    debugPrint(
                      '[AppProvider] ✅ SPLASH SCREEN ENDED (MIN TIME REACHED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
                    );
                  }
                  notifyListeners();
                }
              });
            } else {
              // Минимальное время уже прошло, скрываем сразу
              if (!splashHidden) {
                splashHidden = true;
                _isWaitingForServerResponse = false;
                if (_splashStartTime != null) {
                  final splashDuration = DateTime.now().difference(
                    _splashStartTime!,
                  );
                  debugPrint(
                    '[AppProvider] ✅ SPLASH SCREEN ENDED (PLAYLISTS LOADED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
                  );
                }
                notifyListeners();
              }
            }
          }
        },
      );

      // Максимальное время показа splash screen - 10 секунд
      Timer(const Duration(seconds: 10), () {
        if (!splashHidden) {
          splashHidden = true;
          minSplashTimer?.cancel();
          _isWaitingForServerResponse = false;
          if (_splashStartTime != null) {
            final splashDuration = DateTime.now().difference(_splashStartTime!);
            debugPrint(
              '[AppProvider] ✅ SPLASH SCREEN ENDED (MAX TIME REACHED) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
          }
          notifyListeners();
        }
      });

      // Если плейлисты уже загружены, но callback не сработал
      if (!playlistsLoaded) {
        final elapsed = _splashStartTime != null
            ? DateTime.now().difference(_splashStartTime!)
            : Duration.zero;

        final remaining = minSplashDuration - elapsed;

        if (remaining.inMilliseconds > 0) {
          // Ждем минимальное время
          await Future.delayed(remaining);
        }

        if (!splashHidden) {
          splashHidden = true;
          _isWaitingForServerResponse = false;
          if (_splashStartTime != null) {
            final splashDuration = DateTime.now().difference(_splashStartTime!);
            debugPrint(
              '[AppProvider] ✅ SPLASH SCREEN ENDED (INIT COMPLETE) - Duration: ${splashDuration.inMilliseconds}ms (${(splashDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
            );
          }
          notifyListeners();
        }
      }

      await Future.delayed(
        const Duration(milliseconds: 100),
      ); // Даем UI время обновиться

      if (success) {
        // Только устанавливаем состояние авторизации
        _authCode = code;
        _isAuthorized = true;
        _playlists = _scheduleService.playlists;

        // Сохраняем код
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);

        // Завершаем инициализацию ScheduleService
        _scheduleService.finishInitialization();

        // Переходим к настройке плеера (скелетон будет показан внутри)
        // ВАЖНО: Это происходит ПОСЛЕ скрытия splash screen
        await _setupPlayerAfterAuth();

        notifyListeners();
        return true;
      } else {
        // Показываем ошибку только при ручном вводе кода
        if (showErrors) {
          _setError('Не удалось загрузить плейлисты, проверьте подключение');
        }
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }
    } catch (e) {
      debugPrint('[AppProvider] Ошибка инициализации: $e');
      debugPrint('[AppProvider] Тип ошибки: ${e.runtimeType}');

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Проверяем, является ли это ошибкой закрытия приложения
      if (e.toString().contains(
            'Bad state: Cannot add new events after calling close',
          ) ||
          e.toString().contains('StateError') ||
          e.toString().contains('disposed') ||
          e.toString().contains('closed')) {
        debugPrint(
          '[AppProvider] App disposal error in initializeWithCode, not showing to user: $e',
        );
        _isInitialLoading = false;
        _setLoading(false);
        return false;
      }

      // Устанавливаем общую ошибку инициализации только для реальных ошибок
      if (showErrors) {
        _setError('Ошибка инициализации приложения. Попробуйте позже');
      }

      _isInitialLoading = false;
      _setLoading(false);
      return false;
    }
  }

  // Настройка плеера после инициализации
  Future<void> _setupPlayerAfterAuth() async {
    // Завершаем начальную загрузку
    // ВАЖНО: НЕ сбрасываем _isInitialLoading здесь - он сбрасывается после завершения всех этапов загрузки
    // Этапы загрузки должны показываться только при начальной загрузке

    // ВАЖНО: Этап downloadingTracks уже установлен в initializeWithCode ДО начала скачивания
    // Если он еще не установлен (на всякий случай), устанавливаем его
    // НО только при начальной загрузке и если плеер еще не играет
    if (_isInitialLoading &&
        _currentLoadingStage != LoadingStage.downloadingTracks &&
        !_scheduleService.audioService.playing) {
      _currentLoadingStage = LoadingStage.downloadingTracks;
      _isLoadingFirstTracks = true;
      _firstTracksDownloaded = 0;
      _firstTracksTotal = 2;
      notifyListeners();
      debugPrint(
        '[AppProvider] 🎯 STAGE: Downloading first tracks (ensuring it\'s set)...',
      );
      _hideDownloadingTracksStageIfReady(
        'setupPlayerAfterAuth immediate availability check',
      );
    } else if (_scheduleService.audioService.playing) {
      debugPrint(
        '[AppProvider] Player already playing, skipping "Downloading first tracks" screen',
      );
      _currentLoadingStage = LoadingStage.none;
      _isLoadingFirstTracks = false;
      _firstTracksDownloaded = _firstTracksTotal;
    }

    // Показываем skeleton при загрузке первых треков после авторизации
    if (_isInitialLoading && !_scheduleService.audioService.playing) {
      if (!_isSkeletonLoading) {
        _isSkeletonLoading = true;
        _skeletonStartTime = DateTime.now();
        debugPrint(
          '[AppProvider] 🦴 SKELETON SCREEN STARTED (first tracks loading) at $_skeletonStartTime',
        );
        notifyListeners();
      }
    }

    // Находим и устанавливаем плейлист (это инициирует скачивание, если нужно)
    // Делаем это СРАЗУ, не дожидаясь других этапов
    await _selectAndSetupPlaylist();

    final bool playerPlayingAfterSelect = _scheduleService.audioService.playing;

    // ВАЖНО: Этапы загрузки показываем ТОЛЬКО при начальной загрузке приложения
    if (_isInitialLoading && !playerPlayingAfterSelect) {
      // Показываем этап "Смотрим какие плейлисты активны" параллельно с загрузкой
      // (но не блокируем загрузку этим этапом)
      _currentLoadingStage = LoadingStage.checkingPlaylists;
      notifyListeners();
      debugPrint(
        '[AppProvider] 🎯 STAGE: Checking active playlists (parallel with download)...',
      );

      // Показываем этап "Смотрим какие плейлисты активны" на короткое время (1-2 секунды)
      // но не блокируем загрузку этим этапом
      await Future.delayed(const Duration(milliseconds: 1500)); // 1.5 секунды

      // Возвращаемся к этапу загрузки, если треки еще скачиваются
      if (_firstTracksDownloaded < _firstTracksTotal) {
        _currentLoadingStage = LoadingStage.downloadingTracks;
        notifyListeners();
        debugPrint(
          '[AppProvider] 🎯 Returning to download stage (tracks still downloading)...',
        );
      }
    } else {
      // Если это не начальная загрузка или плеер уже играет - не показываем этапы
      debugPrint(
        '[AppProvider] Skipping loading stages (not initial loading or player already playing)',
      );
      _hideDownloadingTracksStageIfReady(
        'not initial loading or player already playing',
      );
    }

    // Ждем, пока первые 2 трека будут скачаны (или уже есть в кеше)
    // Прогресс обновляется через _selectAndSetupPlaylist() и downloadProgressStream
    // Проверяем каждые 200ms, пока не достигнем 2 треков или максимум 30 секунд
    int waitAttempts = 0;
    const maxWaitAttempts = 150; // 150 попыток * 200ms = 30 секунд максимум

    // ВАЖНО: Проверяем сразу, не дожидаясь первой задержки
    int totalDownloaded = 0;
    if (_currentPlaylist != null) {
      final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
        _currentPlaylist!.id,
      );
      totalDownloaded = downloadedCount;
    } else {
      // Если плейлист еще не установлен, проверяем активные плейлисты
      final activePlaylists = _playlists
          .where(
            (playlist) => playlist.isActiveAt(_scheduleService.getNowSynced()),
          )
          .toList();
      for (final playlist in activePlaylists) {
        totalDownloaded += _scheduleService.getPlaylistDownloadedCount(
          playlist.id,
        );
        if (totalDownloaded >= 2) break;
      }
    }

    _firstTracksDownloaded = totalDownloaded.clamp(0, _firstTracksTotal);

    // ВАЖНО: Если треки уже готовы, сразу выходим из цикла
    if (_firstTracksDownloaded >= _firstTracksTotal) {
      debugPrint(
        '[AppProvider] First tracks already ready ($_firstTracksDownloaded/$_firstTracksTotal), skipping wait loop',
      );
      _isLoadingFirstTracks = false;
      notifyListeners();
      _hideDownloadingTracksStageIfReady(
        'first tracks already cached before wait loop',
      );
    } else {
      // Треки еще скачиваются, ждем
      while (_firstTracksDownloaded < _firstTracksTotal &&
          waitAttempts < maxWaitAttempts) {
        await Future.delayed(const Duration(milliseconds: 200));

        // Обновляем прогресс из реальных скачанных треков
        // (это может быть обновлено через downloadProgressStream, но проверяем на всякий случай)
        totalDownloaded = 0;
        if (_currentPlaylist != null) {
          final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
            _currentPlaylist!.id,
          );
          totalDownloaded = downloadedCount;
        } else {
          // Если плейлист еще не установлен, проверяем активные плейлисты
          final activePlaylists = _playlists
              .where(
                (playlist) =>
                    playlist.isActiveAt(_scheduleService.getNowSynced()),
              )
              .toList();
          for (final playlist in activePlaylists) {
            totalDownloaded += _scheduleService.getPlaylistDownloadedCount(
              playlist.id,
            );
            if (totalDownloaded >= 2) break;
          }
        }

        _firstTracksDownloaded = totalDownloaded.clamp(0, _firstTracksTotal);
        final stageHidden = _hideDownloadingTracksStageIfReady(
          'setupPlayerAfterAuth wait loop',
        );
        if (!stageHidden) {
          notifyListeners();
        }
        waitAttempts++;

        if (waitAttempts % 25 == 0) {
          debugPrint(
            '[AppProvider] Still downloading first tracks... ${_firstTracksDownloaded}/$_firstTracksTotal (${waitAttempts * 200}ms)',
          );
        }
      }
    }

    debugPrint(
      '[AppProvider] First tracks download check completed: $_firstTracksDownloaded/$_firstTracksTotal',
    );

    // Обновляем флаг загрузки
    _isLoadingFirstTracks = _firstTracksDownloaded < _firstTracksTotal;
    _hideDownloadingTracksStageIfReady('after first tracks download check');

    // ВАЖНО: Этап 3 "Смешиваем треки" показываем ТОЛЬКО при начальной загрузке приложения
    if (_isInitialLoading) {
      // Этап 3: "Смешиваем треки" - показываем пока трек инициализируется в плеере
      _currentLoadingStage = LoadingStage.mixingTracks;
      _isLoadingFirstTracks = false;
      notifyListeners();

      debugPrint(
        '[AppProvider] 🎯 STAGE 3: Mixing tracks (waiting for track initialization)...',
      );

      // ВАЖНО: Ждем, пока трек инициализирован в плеере, но не более 10 секунд
      // Показываем "смешиваем треки" пока трек не готов
      final audioService = _scheduleService.audioService;
      int waitAttempts = 0;
      const maxWaitAttempts = 100; // 100 попыток * 100ms = 10 секунд максимум

      while (waitAttempts < maxWaitAttempts) {
        // Проверяем, готов ли трек (есть currentTrack и плеер в состоянии ready или готов к воспроизведению)
        final currentTrack = audioService.currentTrack;
        final playerState = audioService.playerState;
        final isTrackReady =
            currentTrack != null &&
            (playerState.processingState == ProcessingState.ready ||
                playerState.processingState == ProcessingState.completed);

        if (isTrackReady) {
          debugPrint(
            '[AppProvider] Track initialized in player: ${currentTrack.title} (processingState: ${playerState.processingState})',
          );
          break;
        }

        await Future.delayed(const Duration(milliseconds: 100));
        waitAttempts++;

        if (waitAttempts % 20 == 0) {
          debugPrint(
            '[AppProvider] Still waiting for track initialization... (${waitAttempts * 100}ms)',
          );
        }
      }

      // Минимальная задержка для показа экрана "смешиваем треки" (минимум 2 секунды)
      // Но если трек уже готов, показываем еще 1 секунду для плавности
      await Future.delayed(const Duration(milliseconds: 1000));

      debugPrint(
        '[AppProvider] STAGE 3 completed, track initialization check finished',
      );

      // НЕ сбрасываем loading stage здесь - он будет сброшен в onPlaylistReadyWithTwoTracks
      // после того, как трек действительно готов и инициализирован
    } else {
      // Если это не начальная загрузка - просто сбрасываем состояние
      // Этапы загрузки не показываются во время обычной работы плеера
      _currentLoadingStage = LoadingStage.none;
      _isLoadingFirstTracks = false;
      notifyListeners();
      debugPrint(
        '[AppProvider] Skipping mixing tracks stage (not initial loading)',
      );
    }

    // ВАЖНО: Сбрасываем флаг начальной загрузки после завершения всех этапов
    // Этапы загрузки больше не будут показываться во время обычной работы плеера
    if (_isInitialLoading) {
      _isInitialLoading = false;
      debugPrint(
        '[AppProvider] Initial loading completed, setting _isInitialLoading = false',
      );
    }

    // Если плейлистов нет или нет активных по расписанию, завершаем онбординг
    if (_hasEmptyPlaylists || _hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] No playlists or no active playlists, ending onboarding',
      );
      _isSkeletonLoading = false;

      if (_skeletonStartTime != null) {
        final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
        debugPrint(
          '[AppProvider] 🦴 SKELETON SCREEN ENDED (NO PLAYLISTS) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }

      notifyListeners();
      return;
    }

    // После этапа "Смешиваем треки" проверяем, был ли вызван callback готовности
    // Если плейлист уже установлен и треки готовы, но callback еще не вызван, вызываем его
    if (_currentPlaylist != null) {
      final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
        _currentPlaylist!.id == -1
            ? _currentPlaylist!.id
            : _currentPlaylist!.id,
      );

      // Если это мега-плейлист, проверяем общее количество треков
      if (_currentPlaylist!.id == -1) {
        final megaTracks = _scheduleService.megaPlaylistTracks;
        if (megaTracks.isNotEmpty && megaTracks.length >= 2) {
          debugPrint(
            '[AppProvider] Mega playlist ready after mixing stage (${megaTracks.length} tracks), checking if callback needed',
          );
          // Callback должен был быть вызван автоматически из ScheduleService
          // Но если он еще не вызван, ждем немного (он должен вызваться)
          await Future.delayed(const Duration(milliseconds: 500));
        }
      } else if (downloadedCount >= 2) {
        debugPrint(
          '[AppProvider] Playlist ready after mixing stage ($downloadedCount tracks), checking if callback needed',
        );
        // Callback должен был быть вызван автоматически из ScheduleService
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }

    // ВАЖНО: Проверяем готовность плейлиста сразу после настройки
    if (_currentPlaylist != null) {
      final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
        _currentPlaylist!.id,
      );
      // debugPrint(
      //   '[AppProvider] Checking playlist readiness: $downloadedCount tracks downloaded',
      // );

      if (downloadedCount >= 2) {
        debugPrint(
          '[AppProvider] Playlist already ready with $downloadedCount tracks, hiding skeleton and auto-starting',
        );

        // Отменяем таймер ожидания загрузки треков
        _trackLoadingTimer?.cancel();

        // Сразу скрываем скелетон
        _isSkeletonLoading = false;
        _setLoading(false);

        if (_skeletonStartTime != null) {
          final skeletonDuration = DateTime.now().difference(
            _skeletonStartTime!,
          );
          debugPrint(
            '[AppProvider] 🦴 SKELETON SCREEN ENDED (ALREADY READY) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
          );
        }

        // ВАЖНО: Автозапуск плеера, если плейлист уже готов и есть активные плейлисты
        if (!_hasNoActivePlaylists &&
            !_scheduleService.audioService.isPausedByUser) {
          Future(() async {
            // Ждем скрытия splash screen
            int waitAttempts = 0;
            const maxWaitAttempts = 300;

            while (_isWaitingForServerResponse &&
                waitAttempts < maxWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              waitAttempts++;
            }

            // Ждем инициализации трека в плеере
            final audioService = _scheduleService.audioService;
            int trackWaitAttempts = 0;
            const maxTrackWaitAttempts = 50;

            while (audioService.currentTrack == null &&
                trackWaitAttempts < maxTrackWaitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              trackWaitAttempts++;
            }

            if (audioService.currentTrack != null) {
              debugPrint(
                '[AppProvider] Auto-starting player after playlist ready (already had 2+ tracks)',
              );
              try {
                await audioService.play();
                debugPrint(
                  '[AppProvider] Player auto-started successfully after playlist ready',
                );
                notifyListeners();
              } catch (e) {
                debugPrint('[AppProvider] Error auto-starting player: $e');
              }
            } else {
              debugPrint(
                '[AppProvider] Track not initialized, skipping auto-start',
              );
            }
          });
        }

        notifyListeners();
        return;
      }
    }

    // Запускаем таймер ожидания загрузки 2 треков (максимум 10 секунд)
    _trackLoadingTimer?.cancel();
    _trackLoadingTimer = Timer(const Duration(seconds: 10), () async {
      // Если плейлист не готов за 10 секунд, принудительно скрываем скелетон
      debugPrint(
        '[AppProvider] Track loading timeout (10s), forcing skeleton hide',
      );
      _isSkeletonLoading = false;

      if (_skeletonStartTime != null) {
        final skeletonDuration = DateTime.now().difference(_skeletonStartTime!);
        debugPrint(
          '[AppProvider] 🦴 SKELETON SCREEN ENDED (TIMEOUT) - Duration: ${skeletonDuration.inMilliseconds}ms (${(skeletonDuration.inMilliseconds / 1000).toStringAsFixed(1)}s)',
        );
      }

      debugPrint('[AppProvider] Track loading timeout after 1 minute');

      // Проверяем, не был ли пользователь разлогинен
      if (!_isAuthorized) {
        debugPrint(
          '[AppProvider] User already logged out, skipping timeout error',
        );
        return;
      }

      // Проверяем, есть ли треки в кеше
      if (_currentPlaylist != null) {
        final downloadedCount = _scheduleService.getPlaylistDownloadedCount(
          _currentPlaylist!.id,
        );
        if (downloadedCount == 0) {
          _setError('Попробуйте перезапустить плеер');
        } else {
          // Если есть скачанные треки, запускаем плеер вместо показа ошибки
          debugPrint(
            '[AppProvider] Timeout but have $downloadedCount tracks, starting player anyway',
          );
          try {
            await _scheduleService.audioService.play();
          } catch (e) {
            debugPrint('[AppProvider] Error starting player after timeout: $e');
            _setError('Время ожидания истекло, попробуйте перезапустить плеер');
          }
        }
      } else {
        _setError('Нет интернета или попробуйте перезапустить плеер');
      }

      notifyListeners();
    });
  }

  // Выбор и настройка плейлиста (теперь используем мега-плейлист)
  Future<void> _selectAndSetupPlaylist() async {
    debugPrint('[AppProvider] ===== SETTING UP MEGA PLAYLIST =====');

    if (_playlists.isNotEmpty) {
      // Сбрасываем флаги
      _hasEmptyPlaylists = false;
      // ВАЖНО: НЕ ставим _hasNoActivePlaylists = false здесь, потому что
      // если есть плейлисты с сервера, но они не активны по расписанию - это нормально
      // _hasNoActivePlaylists должен быть true ТОЛЬКО если плейлистов нет с сервера вообще

      // Проверяем, есть ли активные плейлисты
      final activePlaylists = _playlists
          .where(
            (playlist) => playlist.isActiveAt(_scheduleService.getNowSynced()),
          )
          .toList();

      if (activePlaylists.isEmpty) {
        // Если нет активных по расписанию, устанавливаем флаг
        // Это нормальная ситуация - плейлисты есть с сервера, но не активны сейчас по расписанию
        _hasNoActivePlaylists = true;
        debugPrint(
          '[AppProvider] No active playlists by schedule - setting no active playlists flag',
        );
      } else {
        debugPrint(
          '[AppProvider] Found ${activePlaylists.length} active playlists for mega playlist',
        );

        // ВАЖНО: Ждем создания мега-плейлиста сначала
        // Мега-плейлист создается в фоне, поэтому ждем его готовности
        debugPrint('[AppProvider] Waiting for mega playlist creation...');

        // Ждем до 5 секунд, пока мега-плейлист создастся
        int attempts = 0;
        const maxAttempts = 50; // 50 попыток * 100ms = 5 секунд
        List<Track> megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

        while (megaPlaylistTracks.isEmpty && attempts < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
          megaPlaylistTracks = _scheduleService.megaPlaylistTracks;
          attempts++;

          if (attempts % 10 == 0) {
            debugPrint(
              '[AppProvider] Still waiting for mega playlist... (${attempts * 100}ms)',
            );
          }
        }

        // Проверяем, сколько треков уже есть в кеше для активных плейлистов
        // Используем количество треков в мега-плейлисте (они уже проверены на наличие в кеше)
        int totalDownloadedTracks = megaPlaylistTracks.length;

        // Если мега-плейлист пустой, проверяем напрямую через кеш-сервис
        if (totalDownloadedTracks == 0) {
          for (final playlist in activePlaylists) {
            // Проверяем каждый трек плейлиста на наличие в кеше
            int cachedCount = 0;
            for (final track in playlist.tracks) {
              final isCached = await _scheduleService.cacheService
                  .isTrackCached(track.id);
              if (isCached) {
                cachedCount++;
              }
              // Ограничиваем проверку до 2 треков для ускорения
              if (cachedCount >= 2) break;
            }
            totalDownloadedTracks += cachedCount;
            if (totalDownloadedTracks >= 2) break;
          }
        }

        debugPrint(
          '[AppProvider] Total downloaded tracks across all active playlists: $totalDownloadedTracks',
        );

        // Обновляем прогресс загрузки (этап 2 уже активен в _setupPlayerAfterAuth)
        _firstTracksDownloaded = totalDownloadedTracks.clamp(
          0,
          _firstTracksTotal,
        );
        notifyListeners();

        debugPrint(
          '[AppProvider] Track download progress: $totalDownloadedTracks/$_firstTracksTotal',
        );

        // Если уже есть минимум 2 трека в кеше - можем завершить этап загрузки быстрее
        if (totalDownloadedTracks >= 2 && megaPlaylistTracks.isNotEmpty) {
          debugPrint(
            '[AppProvider] Already have $totalDownloadedTracks tracks in cache',
          );
          // Обновляем прогресс на максимум
          _firstTracksDownloaded = _firstTracksTotal;
          _isLoadingFirstTracks = false;
          notifyListeners();
        }

        if (megaPlaylistTracks.isNotEmpty) {
          debugPrint(
            '[AppProvider] Mega playlist has ${megaPlaylistTracks.length} tracks',
          );

          // Создаем виртуальный плейлист для мега-треков
          final megaPlaylist = Playlist(
            id: -1, // Специальный ID для мега-плейлиста
            name: 'Mega Playlist',
            startTime: '00:00',
            endTime: '23:59',
            days: [1, 2, 3, 4, 5, 6, 7], // Все дни
            startDate: '',
            endDate: '',
            tracks: megaPlaylistTracks,
          );

          _currentPlaylist = megaPlaylist;

          // Устанавливаем мега-плейлист в аудиосервис
          debugPrint('[AppProvider] Setting mega playlist in audio service');

          await _scheduleService.audioService.setPlaylist(
            megaPlaylist,
            isInitialization: true,
            useExistingShuffle: true, // Используем уже перемешанные треки
          );

          // ВАЖНО: НЕ запускаем прогрессивную загрузку при инициализации
          // Это будет сделано автоматически через callback onPlaylistReadyWithTwoTracks
          // ВАЖНО: НЕ запускаем плеер здесь - это будет сделано в onPlaylistReadyWithTwoTracks
          // после того, как первые треки будут загружены и трек инициализирован в плеере
          debugPrint(
            '[AppProvider] Playlist set, waiting for first tracks to download and initialize',
          );

          debugPrint(
            '[AppProvider] Mega playlist setup completed with ${megaPlaylistTracks.length} tracks',
          );

          // Если треки уже были в кеше и мы пропустили этап загрузки,
          // сразу переходим к финальному этапу и запускаем плеер
          if (!_isLoadingFirstTracks && totalDownloadedTracks >= 2) {
            debugPrint(
              '[AppProvider] Tracks already in cache ($totalDownloadedTracks tracks), proceeding to player immediately',
            );

            // ВАЖНО: Сразу скрываем экран загрузки, если треки уже в кеше
            _currentLoadingStage = LoadingStage.none;
            _isLoadingFirstTracks = false;
            _firstTracksDownloaded = _firstTracksTotal;
            notifyListeners();
            debugPrint(
              '[AppProvider] Loading screen hidden immediately (tracks from cache)',
            );

            // Ждем инициализации трека в плеере (до 3 секунд)
            debugPrint(
              '[AppProvider] Waiting for track initialization before auto-start...',
            );
            int trackInitAttempts = 0;
            const maxTrackInitAttempts = 30; // 30 попыток * 100ms = 3 секунды

            while (_scheduleService.audioService.currentTrack == null &&
                trackInitAttempts < maxTrackInitAttempts) {
              await Future.delayed(const Duration(milliseconds: 100));
              trackInitAttempts++;
            }

            if (_scheduleService.audioService.currentTrack != null) {
              debugPrint(
                '[AppProvider] Track initialized: ${_scheduleService.audioService.currentTrack?.title}, starting playback...',
              );

              // Проверяем, что splash screen скрыт
              int splashWaitAttempts = 0;
              const maxSplashWaitAttempts = 50; // 5 секунд максимум

              while (_isWaitingForServerResponse &&
                  splashWaitAttempts < maxSplashWaitAttempts) {
                await Future.delayed(const Duration(milliseconds: 100));
                splashWaitAttempts++;
              }

              // Запускаем плеер напрямую
              await _scheduleService.audioService.play();
              debugPrint(
                '[AppProvider] ✅ Player auto-started successfully (tracks from cache)',
              );
              notifyListeners();
            } else {
              debugPrint(
                '[AppProvider] Track not initialized after ${trackInitAttempts * 100}ms, calling callback anyway',
              );
              // Вызываем callback готовности для обработки автозапуска
              _scheduleService.onPlaylistReadyWithTwoTracks?.call();
            }
          }
        } else {
          // Мега-плейлист пустой - проверяем, есть ли треки в кеше
          // Если есть - показываем плеер, если нет - показываем прогресс загрузки
          debugPrint(
            '[AppProvider] Mega playlist is empty, checking cache for tracks...',
          );

          if (totalDownloadedTracks >= 2) {
            // Треки есть в кеше, но мега-плейлист не создался - создаем его заново
            debugPrint(
              '[AppProvider] Found $totalDownloadedTracks tracks in cache, recreating mega playlist...',
            );
            // Принудительно обновляем прогресс плейлистов чтобы мега-плейлист мог обновиться
            // Вызываем refreshAllPlaylistsCacheStatus который обновит все плейлисты
            await _scheduleService.refreshAllPlaylistsCacheStatus();
            // Затем обновляем мега-плейлист через refreshDownloadedTracks
            await _scheduleService.audioService.refreshDownloadedTracks();
            // Даем время на обновление
            await Future.delayed(const Duration(milliseconds: 300));
            megaPlaylistTracks = _scheduleService.megaPlaylistTracks;

            if (megaPlaylistTracks.isNotEmpty) {
              // Создаем виртуальный плейлист для мега-треков
              final megaPlaylist = Playlist(
                id: -1,
                name: 'Mega Playlist',
                startTime: '00:00',
                endTime: '23:59',
                days: [1, 2, 3, 4, 5, 6, 7],
                startDate: '',
                endDate: '',
                tracks: megaPlaylistTracks,
              );

              _currentPlaylist = megaPlaylist;
              await _scheduleService.audioService.setPlaylist(
                megaPlaylist,
                isInitialization: true,
                useExistingShuffle: true,
              );

              // Переходим к финальному этапу
              _currentLoadingStage = LoadingStage.ready;
              notifyListeners();
              await Future.delayed(const Duration(milliseconds: 500));
              _currentLoadingStage = LoadingStage.none;
              notifyListeners();

              // Ждем инициализации трека в плеере (до 3 секунд)
              debugPrint(
                '[AppProvider] Waiting for track initialization before auto-start...',
              );
              int trackInitAttempts = 0;
              const maxTrackInitAttempts = 30; // 30 попыток * 100ms = 3 секунды

              while (_scheduleService.audioService.currentTrack == null &&
                  trackInitAttempts < maxTrackInitAttempts) {
                await Future.delayed(const Duration(milliseconds: 100));
                trackInitAttempts++;
              }

              if (_scheduleService.audioService.currentTrack != null) {
                debugPrint(
                  '[AppProvider] Track initialized: ${_scheduleService.audioService.currentTrack?.title}, starting playback...',
                );

                // Проверяем, что splash screen скрыт
                int splashWaitAttempts = 0;
                const maxSplashWaitAttempts = 50; // 5 секунд максимум

                while (_isWaitingForServerResponse &&
                    splashWaitAttempts < maxSplashWaitAttempts) {
                  await Future.delayed(const Duration(milliseconds: 100));
                  splashWaitAttempts++;
                }

                // Запускаем плеер напрямую
                await _scheduleService.audioService.play();
                debugPrint(
                  '[AppProvider] ✅ Player auto-started successfully (mega playlist recreated)',
                );
                notifyListeners();
              } else {
                debugPrint(
                  '[AppProvider] Track not initialized after ${trackInitAttempts * 100}ms, calling callback anyway',
                );
                // Вызываем callback готовности для обработки автозапуска
                _scheduleService.onPlaylistReadyWithTwoTracks?.call();
              }
            } else {
              // Треки не нашлись даже после пересоздания - продолжаем показывать прогресс
              // Этап downloadingTracks уже установлен в _setupPlayerAfterAuth
              _firstTracksDownloaded = totalDownloadedTracks.clamp(
                0,
                _firstTracksTotal,
              );
              _isLoadingFirstTracks =
                  _firstTracksDownloaded < _firstTracksTotal;
              notifyListeners();
            }
          } else {
            // Треков нет в кеше - продолжаем показывать прогресс загрузки
            // Этап downloadingTracks уже установлен в _setupPlayerAfterAuth
            _firstTracksDownloaded = totalDownloadedTracks.clamp(
              0,
              _firstTracksTotal,
            );
            _isLoadingFirstTracks = _firstTracksDownloaded < _firstTracksTotal;
            notifyListeners();
          }
        }
      }
    } else {
      // Если плейлистов нет, устанавливаем флаг
      _hasEmptyPlaylists = true;
      debugPrint(
        '[AppProvider] No playlists available - setting empty playlists flag',
      );
    }
  }

  // Выход из аккаунта
  Future<void> logout() async {
    _setLoading(true);

    try {
      // Сначала останавливаем все процессы в ScheduleService
      await _scheduleService.logout();

      // Останавливаем фоновую загрузку в кеш-сервисе
      _scheduleService.cacheService.stopBackgroundDownload();

      // Очищаем рекламный сервис
      await _commercialService.clearCache();

      // Очищаем черный список
      try {
        await _blacklistService.clearBlacklist();
        debugPrint('[AppProvider] Blacklist cleared during logout');
      } catch (e) {
        debugPrint('[AppProvider] Error clearing blacklist: $e');
      }

      // Сбрасываем состояние добавления в черный список
      _isAddingToBlacklist = false;

      // Затем очищаем состояние AppProvider
      _isAuthorized = false; // Сбрасываем авторизацию
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;
      // Переключение по расписанию

      // Отменяем все таймеры
      _trackLoadingTimer?.cancel();
      _skeletonTimer?.cancel();

      // Сбрасываем флаг ожидания ответа от сервера
      _isWaitingForServerResponse = false;

      // Очищаем ошибки при logout
      _clearError();

      // Удаляем сохраненный код
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');

      notifyListeners();
    } catch (e) {
      _setError('Ошибка выхода: $e');
    } finally {
      _setLoading(false);
    }
  }

  // Обновление рекламы
  Future<void> refreshCommercials() async {
    if (!_isAuthorized || _authCode == null) return;

    try {
      debugPrint('[AppProvider] Starting commercials refresh...');

      // Загружаем рекламу с сервера и скачиваем в кеш
      await _commercialService.loadCommercials(_authCode!);

      debugPrint(
        '[AppProvider] Commercials refreshed: ${_commercialService.commercials.length} commercials loaded',
      );

      // Запускаем таймер проверки рекламы если он еще не запущен
      _commercialService.startTimer();
      debugPrint('[AppProvider] Commercial timer started after refresh');

      notifyListeners();

      // Показываем уведомление об успехе
      return;
    } catch (e) {
      debugPrint('[AppProvider] Error refreshing commercials: $e');
      _setError('Ошибка обновления рекламы: $e');
    }
  }

  // Обновление плейлистов
  Future<void> refreshPlaylists() async {
    if (!_isAuthorized || _isRefreshingPlaylists) return;

    debugPrint('[AppProvider] ===== REFRESH PLAYLISTS STARTED =====');
    debugPrint('[AppProvider] Current playlists count: ${_playlists.length}');

    _isRefreshingPlaylists = true;
    notifyListeners();

    try {
      debugPrint('[AppProvider] Starting playlist refresh...');

      // Выполняем обновление без таймаута - ждем естественного завершения
      await _performQuickRefresh();

      debugPrint('[AppProvider] Refresh completed successfully');
      debugPrint('[AppProvider] Final playlists count: ${_playlists.length}');
      debugPrint('[AppProvider] ===== REFRESH PLAYLISTS COMPLETED =====');
    } catch (e) {
      debugPrint('[AppProvider] Error during playlist refresh: $e');
      debugPrint('[AppProvider] ===== REFRESH PLAYLISTS FAILED =====');

      // Проверяем тип ошибки для более понятного сообщения
      if (e.toString().contains('Ошибка сети') ||
          e.toString().contains('Тайм-аут подключения') ||
          e.toString().contains('connectionTimeout') ||
          e.toString().contains('connectionError')) {
        _setError('У вас слабое интернет соединение, не можем обновить данные');
      } else {
        _setError('Ошибка обновления: $e');
      }
    } finally {
      // КРИТИЧЕСКИ ВАЖНО: Всегда сбрасываем флаг лоадера
      _isRefreshingPlaylists = false;
      debugPrint('[AppProvider] Refresh completed, hiding loader');
      notifyListeners();
    }
  }

  // Полное обновление данных плейлистов с ожиданием готовности аудио
  Future<void> _performQuickRefresh() async {
    final startTime = DateTime.now();
    debugPrint(
      '[AppProvider] _performQuickRefresh started at ${startTime.toIso8601String()}',
    );

    // Синхронизируем время перед обновлением плейлистов
    try {
      final ntpStart = DateTime.now();
      await _scheduleService.syncNtpTime();
      final ntpDuration = DateTime.now().difference(ntpStart);
      debugPrint(
        '[AppProvider] NTP sync completed in ${ntpDuration.inMilliseconds}ms',
      );
    } catch (e) {
      debugPrint(
        '[AppProvider] NTP sync failed, continuing with local time: $e',
      );
    }

    // Сохраняем текущий плейлист для проверки
    final currentPlaylistId = _currentPlaylist?.id;
    final currentPlaylistName = _currentPlaylist?.name;

    // Используем refreshData для обычного обновления
    try {
      final refreshStart = DateTime.now();
      await _scheduleService.refreshData();
      final refreshDuration = DateTime.now().difference(refreshStart);
      debugPrint(
        '[AppProvider] refreshData completed in ${refreshDuration.inMilliseconds}ms',
      );
      _playlists = _scheduleService.playlists;
    } catch (e) {
      debugPrint('[AppProvider] Error during refreshData: $e');
      // Если обновление не удалось, пробрасываем ошибку вверх
      rethrow;
    }

    debugPrint(
      '[AppProvider] Loaded ${_playlists.length} playlists after refresh',
    );

    // Сбрасываем флаги пустых плейлистов и отсутствия активных, если плейлисты загружены
    if (_playlists.isNotEmpty) {
      _hasEmptyPlaylists = false;
      _hasNoActivePlaylists = false;
      debugPrint(
        '[AppProvider] Reset empty playlists and no active playlists flags - playlists found',
      );
    }

    // Логируем все плейлисты и их расписание для отладки
    for (final playlist in _playlists) {
      debugPrint('[AppProvider] Playlist: ${playlist.name}');
      debugPrint('[AppProvider] - Start: ${playlist.startTime}');
      debugPrint('[AppProvider] - End: ${playlist.endTime}');
      debugPrint(
        '[AppProvider] - Active now: ${playlist.isActiveAt(_scheduleService.getNowSynced())}',
      );
    }

    // Определяем новый текущий плейлист
    _updateCurrentPlaylistAfterRefresh(currentPlaylistId, currentPlaylistName);

    debugPrint(
      '[AppProvider] Playlists refreshed - current playlist: ${_currentPlaylist?.name ?? "None"}',
    );

    // СИНХРОННО обновляем аудиосервис и ждем готовности только если есть активный плейлист
    if (_currentPlaylist != null && !_hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] Setting playlist in audio service: ${_currentPlaylist!.name}',
      );
      final audioStart = DateTime.now();
      await _scheduleService.audioService.setPlaylist(_currentPlaylist!);

      // Ждем пока аудио будет готово к воспроизведению
      await _waitForAudioReady();
      final audioDuration = DateTime.now().difference(audioStart);
      debugPrint(
        '[AppProvider] Audio service setup completed in ${audioDuration.inMilliseconds}ms',
      );
    } else if (_hasNoActivePlaylists) {
      debugPrint(
        '[AppProvider] No active playlist found, skipping audio service setup',
      );
    }

    final totalDuration = DateTime.now().difference(startTime);
    debugPrint(
      '[AppProvider] _performQuickRefresh completed in ${totalDuration.inMilliseconds}ms',
    );
    notifyListeners();
  }

  // Обновление текущего плейлиста после обновления данных
  void _updateCurrentPlaylistAfterRefresh(
    int? currentPlaylistId,
    String? currentPlaylistName,
  ) {
    // Проверяем, существует ли текущий плейлист после обновления
    bool currentPlaylistExists = false;
    Playlist? updatedCurrentPlaylist;
    if (currentPlaylistId != null) {
      updatedCurrentPlaylist = _playlists.firstWhere(
        (playlist) => playlist.id == currentPlaylistId,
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
      currentPlaylistExists = updatedCurrentPlaylist.id != -1;
    }

    if (!currentPlaylistExists && currentPlaylistId != null) {
      debugPrint(
        '[AppProvider] Current playlist "$currentPlaylistName" (ID: $currentPlaylistId) was removed, switching to active playlist',
      );

      // Текущий плейлист был удален, ищем активный по расписанию
      final activePlaylist = getActivePlaylistForTime(
        _scheduleService.getNowSynced(),
      );
      if (activePlaylist != null) {
        debugPrint(
          '[AppProvider] Switching to active playlist: ${activePlaylist.name}',
        );
        _currentPlaylist = activePlaylist;
        // Переключение по расписанию // Автоматический выбор по расписанию
      } else if (_playlists.isNotEmpty) {
        // Если нет активного по расписанию, устанавливаем флаг
        debugPrint(
          '[AppProvider] No active playlist found after refresh, setting no active playlists flag',
        );
        _hasNoActivePlaylists = true;
        _currentPlaylist = null;
        // Переключение по расписанию
      } else {
        // Нет плейлистов вообще
        debugPrint('[AppProvider] No playlists available after refresh');
        _currentPlaylist = null;
        // Переключение по расписанию
      }
    } else if (currentPlaylistExists && updatedCurrentPlaylist != null) {
      debugPrint(
        '[AppProvider] Current playlist "$currentPlaylistName" still exists, updating it with new data',
      );

      // Обновляем текущий плейлист с новыми данными
      _currentPlaylist = updatedCurrentPlaylist;

      debugPrint(
        '[AppProvider] Updated current playlist with new data: ${updatedCurrentPlaylist.name}',
      );
    } else {
      debugPrint('[AppProvider] No current playlist to check');
    }
  }

  // Ожидание готовности аудио к воспроизведению
  Future<void> _waitForAudioReady() async {
    final audioService = _scheduleService.audioService;
    final waitStart = DateTime.now();

    // Проверяем, что есть треки для воспроизведения
    if (audioService.currentShuffledTracks.isEmpty) {
      debugPrint('[AppProvider] No tracks available, audio not ready');
      return;
    }

    // Ждем пока первый трек будет загружен и готов к воспроизведению
    int attempts = 0;
    const maxAttempts = 30; // Максимум 3 секунды (30 * 100ms)

    while (attempts < maxAttempts) {
      // Проверяем состояние плеера
      final playerState = audioService.playerState;
      final hasCurrentTrack = audioService.currentTrack != null;

      debugPrint(
        '[AppProvider] Audio ready check $attempts/$maxAttempts: '
        'playerState=${playerState.processingState}, '
        'hasCurrentTrack=$hasCurrentTrack',
      );

      // Если трек загружен и готов к воспроизведению
      if (hasCurrentTrack &&
          (playerState.processingState == ProcessingState.ready ||
              playerState.processingState == ProcessingState.completed)) {
        final waitDuration = DateTime.now().difference(waitStart);
        debugPrint(
          '[AppProvider] Audio is ready for playback after ${waitDuration.inMilliseconds}ms',
        );
        return;
      }

      // Ждем 100ms перед следующей проверкой
      await Future.delayed(const Duration(milliseconds: 100));
      attempts++;
    }

    final waitDuration = DateTime.now().difference(waitStart);
    debugPrint(
      '[AppProvider] Audio ready timeout after $maxAttempts attempts (${waitDuration.inMilliseconds}ms)',
    );
  }

  // Обновление текущего плейлиста
  Future<void> updateCurrentPlaylist({Playlist? force}) async {
    debugPrint(
      '[AppProvider] updateCurrentPlaylist called with force: ${force?.name}',
    );

    if (force != null) {
      // Ручное переключение плейлиста убрано - плейлисты переключаются только по расписанию
      debugPrint(
        '[AppProvider] Manual playlist switching is disabled - playlists switch only by schedule',
      );
      return;
    } else {
      // Автоматическое обновление только если пользователь не выбрал плейлист
      // Убрана проверка пользовательского выбора - плейлисты переключаются только по расписанию
      if (true) {
        final now = _scheduleService
            .getNowSynced(); // Используем синхронизированное время
        final activePlaylist = getActivePlaylistForTime(now);

        if (activePlaylist != null &&
            activePlaylist.id != _currentPlaylist?.id) {
          _currentPlaylist = activePlaylist;
          await _scheduleService.audioService.setPlaylist(activePlaylist);
          notifyListeners();
        }
      }
    }
  }

  // Методы для работы с черным списком
  Future<void> addToBlacklist(int trackId) async {
    await _blacklistService.addToBlacklist(trackId);
  }

  Future<void> removeFromBlacklist(int trackId) async {
    await _blacklistService.removeFromBlacklist(trackId);
  }

  Future<void> clearBlacklist() async {
    await _blacklistService.clearBlacklist();
  }

  bool isTrackBlacklisted(int trackId) {
    return _blacklistService.isTrackBlacklisted(trackId);
  }

  List<Track> getBlacklistedTracks() {
    List<Track> blacklistedTracks = [];
    for (final playlist in _playlists) {
      blacklistedTracks.addAll(
        _blacklistService.getBlacklistedTracksFromPlaylist(playlist),
      );
    }
    // Убираем дубликаты по ID
    final uniqueTracks = <int, Track>{};
    for (final track in blacklistedTracks) {
      uniqueTracks[track.id] = track;
    }
    return uniqueTracks.values.toList();
  }

  String? _blacklistError; // Сообщение об ошибке при добавлении в черный список

  String? get blacklistError => _blacklistError;

  void clearBlacklistError() {
    _blacklistError = null;
    notifyListeners();
  }

  // Добавление текущего трека в черный список
  Future<bool> addCurrentTrackToBlacklist() async {
    // Очищаем предыдущую ошибку
    _blacklistError = null;

    // Защита от множественных вызовов на уровне AppProvider
    if (_isAddingToBlacklist) {
      debugPrint(
        '[AppProvider] Already adding to blacklist, skipping duplicate call',
      );
      return false;
    }

    _isAddingToBlacklist = true;
    notifyListeners();

    try {
      // ВАЖНО: Запускаем операцию добавления в черный список в фоне
      // Основная работа (переключение трека, fade) происходит быстро,
      // но сбрасываем лоадер только после минимального времени (чтобы пользователь увидел отклик)
      final startTime = DateTime.now();

      await _scheduleService.audioService.addCurrentTrackToBlacklist();

      // Минимальное время показа лоадера (для визуального отклика)
      final elapsed = DateTime.now().difference(startTime);
      if (elapsed.inMilliseconds < 300) {
        await Future.delayed(
          Duration(milliseconds: 300 - elapsed.inMilliseconds),
        );
      }

      // ВАЖНО: Сбрасываем флаг перед обновлением UI, чтобы кнопка вернулась в нормальное состояние
      _isAddingToBlacklist = false;
      
      // ВАЖНО: Немедленно обновляем UI после добавления в черный список
      // чтобы кнопка ЧС обновилась сразу
      notifyListeners();

      return true; // Успешно добавлено
    } on BlacklistLimitExceededException catch (e) {
      // Обрабатываем исключение лимита
      _blacklistError = e.message;
      debugPrint('[AppProvider] Blacklist limit exceeded: ${e.message}');
      notifyListeners();
      return false; // Не удалось добавить из-за лимита
    } on BlacklistNotEnoughTracksException catch (e) {
      // Обрабатываем исключение недостаточного количества треков
      _blacklistError = e.message;
      debugPrint('[AppProvider] Not enough tracks for blacklist: ${e.message}');
      notifyListeners();
      return false; // Не удалось добавить из-за недостатка треков
    } catch (e) {
      _blacklistError = 'Ошибка при добавлении трека в черный список';
      debugPrint('[AppProvider] Error adding track to blacklist: $e');
      notifyListeners();
      return false; // Ошибка
    } finally {
      // Сбрасываем флаг после завершения операции
      _isAddingToBlacklist = false;
      notifyListeners();
    }
  }

  // Метод resetUserSelection удален - плейлисты переключаются только по расписанию

  // Получение активного плейлиста для времени
  Playlist? getActivePlaylistForTime(DateTime time) {
    return _scheduleService.getActivePlaylistForTime(time);
  }

  // Получение следующего плейлиста
  Playlist? getNextPlaylist() {
    return _scheduleService.getNextPlaylist();
  }

  // Проверка валидности кода
  bool isValidCode(String code) {
    return code.length == 6 && RegExp(r'^[A-Z0-9]{6}$').hasMatch(code);
  }

  // Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) {
    return _scheduleService.isPlaylistFullyDownloaded(playlist);
  }

  // Возвращает только полностью скачанные плейлисты
  Future<List<Playlist>> getFullyDownloadedPlaylists() {
    return _scheduleService.getFullyDownloadedPlaylists();
  }

  // Публичный метод для управления состоянием загрузки
  void setLoading(bool loading) {
    _isLoading = loading;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in setLoading: $e',
      );
    }
  }

  // Приватные методы
  void _setLoading(bool loading) {
    _isLoading = loading;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _setLoading: $e',
      );
    }
  }

  void _setError(String error) {
    _errorMessage = error;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _setError: $e',
      );
    }
  }

  void _clearError() {
    _errorMessage = null;
    try {
      notifyListeners();
    } catch (e) {
      debugPrint(
        '[AppProvider] Error calling notifyListeners in _clearError: $e',
      );
    }
  }

  // Публичный метод для очистки ошибок
  void clearError() {
    _clearError();
  }

  // Публичный метод для установки ошибок
  void setError(String error) {
    _setError(error);
  }

  // Добавить публичный метод для реакции на полную загрузку плейлиста
  void onPlaylistFullyDownloaded() {
    updateCurrentPlaylist();
    notifyListeners();
  }

  // Метод playPlaylist удален - плейлисты переключаются только по расписанию

  // Установка скелетона с таймаутом
  // Убираем старые методы - они больше не нужны
} // Добавляем недостающую закрывающую скобку для класса AppProvider
