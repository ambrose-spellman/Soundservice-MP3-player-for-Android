# Архитектура Sound Service

Карта связей и событий плеера. Цель документа — показать, **что ещё сработает**, когда меняешь одно место. Подробности реализации — в коде и его `ВАЖНО:`-комментариях; здесь только связи и сценарии, которые чаще всего ломаются.

## 1. Кто кем владеет

```
main.dart ── ChangeNotifierProvider ──► AppProvider            (UI-состояние, экраны splash/auth/player)
                                          ├─ AuthManager, LoadingStateManager   (providers/managers/)
                                          ├─ CommercialService                   (расписание рекламы, свой таймер 1 мин)
                                          ├─ UpdateService                       (GitHub Releases)
                                          └─ ScheduleService  (ChangeNotifier, AppProvider слушает его)
                                               ├─ ApiService        (dio → soundservice.me/api/v1)
                                               ├─ CacheService      (track_cache/<id>/audio.mp3, SQLite)
                                               ├─ PlaybackQueue     (чистый выбор следующего трека)
                                               └─ AudioPlayerService (audio_service.dart)
                                                    ├─ AudioServiceState (общее состояние контроллеров)
                                                    ├─ TrackSourceResolver, PlaybackHistoryManager,
                                                    │  CommercialPlaybackManager, VolumeFadeController
                                                    └─ SoLoudCrossfadeController → flutter_soloud_fork
```

Правила направления:
- Вниз — прямые вызовы методов. Вверх — **только колбэки** `on*`, которые `ScheduleService` проставляет в своём конструкторе (`schedule_service.dart`, ~строки 780–1020), и `notifyListeners()`.
- UI-виджеты читают только `AppProvider` (`Consumer<AppProvider>` / `context.watch`). Прямые обращения UI к сервисам идут через геттер `AppProvider.scheduleService` (и дальше `.audioService`).
- `CacheService` создаётся в нескольких местах (`ScheduleService`, `main.dart`, отдельные виджеты). Поэтому всё, что должно быть одним на процесс (лимит кэша, счётчик размера, счётчик повторных загрузок), — `static`. **Состояние экземпляра (`_downloadingTracks`) между экземплярами не делится.**

## 2. Источники истины

| Что | Где живёт | Кто вправе менять |
|---|---|---|
| Список плейлистов и расписание | `ScheduleService._playlists` | только синк с сервером (`_updatePlaylistsFromServer`) / загрузка из кеша |
| Текущее время для расписания | `ScheduleService.getNowSynced()` (серверная дельта по заголовку `Date` / NTP) | `_onServerDateReceived`, NTP-фолбэк |
| Какой трек играет / следующий | `PlaybackQueue` (`current`, буфер вперёд, история) | `current` меняется **только** через `advance()`/`previous()`; `reconcile()`/`refill()` трогают лишь будущее |
| Зеркало `[current, next]` для старого кода | `AudioServiceState.currentShuffledTracks` | только с guard `onRequestNextTrack != null` |
| Что скачано | файловая система `track_cache/<id>/` + `metadata.json` | только `CacheService` |
| Пауза пользователя | `AudioServiceState.isPausedByUser` | `pause(isUserAction: true)` ставит; play/старт трека снимает |
| Экран приложения | `AppProvider.currentScreen` | только `AppProvider` |
| Чёрный список | `PlaybackQueue.isBanned` + сервер | `AudioPlayerService.addCurrentTrackToBlacklist/addTrackToBlacklist` |

`_megaPlaylistTracks` в `ScheduleService` — наследие до перехода на очередь; используется для UI-списков и прогресса, **не** для выбора трека.

## 3. Сценарии

### 3.1 Холодный старт / вход по коду
`AppProvider.initialize()` → `_initializeApp` по шагам, каждый пишет `INIT STEP N` в лог:
STEP 2 `ScheduleService.initialize(code)` (плейлисты с API или из кеша, таймеры) → STEP 3 сохранить код → STEP 5 `_setupPlayerAfterAuth()` (A1 мега-плейлист, A2 `_waitForFirstTracks` ждёт первые скачанные треки, A2b `setPlaylist`) → STEP 6 экран player → STEP 7 `_autoStartPlayer()`.
Пока идут STEP 2–5, взведён `ScheduleService.suppressAutoStartOnInit`: иначе `_reconcileQueue()` увидит "трека нет, буфер не пуст" и вызовет `play()` параллельно с `setPlaylist()` → в UI один трек, играет другой.
**Ломается:** любой новый путь, который заново проходит setup (`retryPlayerSetup`, авто-ретрай с экрана "нет треков"), обязан так же держать `suppressAutoStartOnInit` на всё время.

### 3.2 Переход к следующему треку
1. Позиция-таймер (`audio_service.dart` ~600) за ~30 с до конца вызывает `_preloadNextTrackForCrossfade()`: берёт `onPeekNextTrack()` (= `PlaybackQueue.next`). Если файла нет, запускает фоновую загрузку.
2. В окне кроссфейда — `_triggerAutoCrossfade()`: prepare → `executeCrossfade` → **`onRequestNextTrack()` = `PlaybackQueue.advance()`** коммитит переход → `onTrackSwitched` / `onTrackChanged` (UI) → `onTrackCompleted`.
3. Если кроссфейд невозможен, срабатывает обычное завершение → `next()` → тот же `onRequestNextTrack()` → `_setCurrentTrack()`.
4. Когда трек реально заиграл → `onTrackStarted(trackId)` → `ScheduleService.onTrackStarted`: LRU-метка `markTrackPlayed`, инициализация рекламы, **докачка 2 новых треков** из наименее скачанного активного плейлиста.
5. `onTrackCompleted` в `ScheduleService`: проверка, не кончилось ли расписание (если активных нет → `stop()`), `_updateMegaPlaylist`, `refreshDownloadedTracks` (не во время кроссфейда).

**Ломается:** guard-флаги `_isNavigating`, `_autoCrossfadeTriggered`, `isCrossfading`, грейс-период после кроссфейда. Двойной вызов `advance()` = пропуск трека. Изменения в `next()`/`play()`/`previous()` проверяй против всех трёх путей (кроссфейд, обычный конец, кнопка).

### 3.3 Пауза / play
`pause(isUserAction: true)` ставит `isPausedByUser`. Все автоматические возобновления (`_reconcileQueue` canAutoStart, смена плейлиста, восстановление после сна/сети) **обязаны уважать** `isPausedByUser`. `play()` без текущего трека сам берёт его у очереди.
**Ломается:** код, который вызывает `play()` "чтобы продолжить" (после бана трека, после рекламы) и не проверяет, была ли пауза пользовательской и активно ли сейчас расписание.

### 3.4 Смена расписания / правка плейлистов в админке
Таймер 1 мин → `_checkAndUpdatePlaylists()` → `GET /schedule/playlists` (полный JSON) → `_updatePlaylistsFromServer` → diff → `_handleCurrentPlaylistChanges` / `_switchToPlaylist` (флаг `_isSwitchingPlaylist`) → `_downloadNewPlaylistTracks` / `_preloadPlaylistFirstTracksForAll` → `_reconcileQueue()`.
Очередь применяет изменения **на границе трека**: текущий трек не перезапускается.
**Ломается:** восстановление "что было активно" по содержимому мега-плейлиста вместо явно сохранённого набора (`diffActivePlaylistIds`).

### 3.5 Скачивание и кеш
Входы, которые запускают загрузку трека (все сходятся в `CacheService.downloadAndCacheTrackWithCover`):
- `ScheduleService.onTrackStarted` → `_downloadFirstUndownloadedTrack` (основной поток, 2 трека на сыгранный);
- `preloadAllPlaylists` / `_preloadNextTrackForPlaylist` (старт, по 2 трека на плейлист);
- `_preloadPlaylistFirstTracksForAll` (новый/активированный плейлист; вызывается fire-and-forget из нескольких мест);
- `AudioPlayerService._preloadNextTrackForCrossfade` (фон, за 30 с до конца);
- `AudioPlayerService._setCurrentTrack` (трека нет на диске в момент проигрывания).

Эти входы **работают параллельно** и могут одновременно выбрать один и тот же трек. Защита от дублей — single-flight `CacheService._inFlightDownloads` (static, заполняется до первого `await`): повторный вызов ждёт ту же загрузку. Скачивание: `audio.mp3.tmp` → проверки размера → атомарный `rename`. Обрыв до rename оставляет orphan-папку, её чистит `cleanupOrphanTrackDirectories`.

**Лимит кэша** (`CacheService.hasRoomForDownload`): треки расписания автоматически **не удаляются никогда**. Лимит делится между плейлистами по долям (доля = лимит × треков плейлиста / всех); плейлист, добравший долю при полном кэше, перестаёт качать и играет из скачанного. Циклы докачки сначала спрашивают `canStartNewDownload`, чтобы не перебирать плейлист впустую. Если библиотека больше лимита — часть песен не скачается (предупреждение в настройках, `AppProvider.cacheLimitShortfall`).

Что удаляет скачанный файл: `isTrackCached`/`isAudioValid` (размер не совпал с `expectedAudioSize`); проверка декодированной длительности после `setSource` — **только если** размер не был подтверждён `Content-Length` (`CachedTrack.audioSizeConfirmedByServer`, `shouldDeleteForShortDuration`); треки, снятые со всех плейлистов (`evictInactiveTracksIfOverLimit`, старше 30 дней, при превышении лимита пользователя); разовое вытеснение при ручном уменьшении лимита (`evictLruUntilUnderLimit`, сначала снятые с расписания).
**Ломается / дорого стоит:** каждая лишняя загрузка — платный трафик из бакета на каждой точке. Перед изменением этого слоя проверь, не создаёт ли оно путь "удалить → скачать снова" в цикле. Диагностика — строки `DOWNLOAD` / `⚠️ REPEAT DOWNLOAD` в логе и `dumpDownloadAttemptsSummary` (счётчик живёт в пределах запуска).

### 3.6 Реклама
`CommercialService` (таймер 1 мин, стартует после первого готового плейлиста через `initializeCommercialsIfReady`) → `ScheduleService._playCommercial` → `AudioPlayerService.playCommercials` → `CommercialPlaybackManager`: fade-out музыки, реклама, возврат на **тот же** трек (`isResumingAfterCommercial` → `onTrackStarted` игнорируется; `onMusicResumedAfterCommercial` форсирует повторную отправку current_song).
**Ломается:** во время рекламы кроссфейд и навигация заблокированы флагами `isPlayingCommercial` / `isResumingAfterCommercial`, а новый код, переключающий трек, должен их проверять.

### 3.7 Сеть, время, сон
- Сеть: `_subscribeToConnectivity` с дебаунсом → `_isOnline`. Пропадание сети ставит загрузки на паузу (`_isDownloadPaused`, `_wasDownloadingWhenOffline`), воспроизведение продолжается из кеша; возврат → `_handleInternetRestored`.
- Время: серверная дельта по `Date`, NTP-фолбэк, наблюдатель скачков системных часов (5 с) → `_handleSystemClockJump`; TLS-ошибка из-за кривых часов → баннер clock skew, **не** logout.
- Сон / выход из сна: `AppProvider` (WidgetsBindingObserver) → `recoverAfterSystemResume()`.

### 3.8 Logout
`AppProvider.logout()` → `ScheduleService.logout()` (таймеры, очередь, `_downloadCancelToken.cancel`) → `cacheService.stopBackgroundDownload()` → очистка рекламы → сброс полей AppProvider → экран auth. Любой новый флаг состояния в `AppProvider`/`ScheduleService` нужно сбрасывать здесь **и** в `_performAutomaticLogout`, иначе он перетечёт в следующий вход.

## 4. Как проверять изменения

1. `dart analyze <изменённые файлы>`, затем `flutter analyze` (новых warnings не добавлять).
2. `flutter test`. Для логики очереди — `test/services/playback_queue_test.dart`; для кеша — `evict_lru_until_under_limit_test.dart`, `cleanup_orphan_track_dirs_test.dart`, `truncated_download_detection_test.dart`, `download_attempts_counter_test.dart`.
3. Пройти глазами сценарии из раздела 3, которые задевает изменение, и назвать их в описании коммита.
4. То, что тестами не покрыть (кроссфейд, реальная сеть), проверять запуском `flutter run -d windows` и разбором лога (агент `playback-log-analyst`).
