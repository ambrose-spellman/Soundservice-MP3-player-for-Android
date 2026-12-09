# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

**Sound Service** — Flutter-плеер фоновой музыки для торговых точек: играет плейлисты по расписанию с сервера (`soundservice.me/api/v1`), вставляет рекламу, кеширует треки для офлайна, сам стартует и сам обновляется. Цели: **Windows** (мини-ПК в магазинах) и **Android** (TV-боксы, телефоны). Карта связей между модулями и сценарии, которые чаще всего ломаются, — в [ARCHITECTURE.md](ARCHITECTURE.md). Перед любым изменением логики воспроизведения/расписания/кеша прочитай её.

## Команды

```bash
flutter pub get
flutter analyze                                   # ~8 с; форк soloud исключён в analysis_options.yaml
dart analyze lib/services/cache_service.dart      # один файл, ~3 с
flutter test                                      # весь набор (~270 тестов, ~25 с)
flutter test test/services/playback_queue_test.dart
flutter test test/services/playback_queue_test.dart --plain-name "advance"   # один тест по имени
flutter run -d windows
flutter build windows --release
flutter build apk --release --split-per-abi
```

База `flutter analyze`: **0 errors**, ~40 warnings (неиспользуемые приватные методы и т.п.). Новых warnings не добавляй.

Релиз: `build_release.ps1` / `release.ps1` (Windows PowerShell 5.1). Эти скрипты содержат кириллицу и **ломаются, если сохранить их без UTF-8 BOM** — симптом: бессмысленные parse errors. Версия должна совпадать в `pubspec.yaml`, `installer.iss` и Android gradle. Для сборок/релизов есть агент `release-builder`.

## Архитектура в двух абзацах

Владение строгое и однонаправленное: `AppProvider` (единственный `ChangeNotifier` для UI, экраны `splash/auth/player`) → владеет `ScheduleService` + `CommercialService` → `ScheduleService` владеет `ApiService`, `CacheService`, `AudioPlayerService` и `PlaybackQueue`. Нижние слои не знают о верхних: `AudioPlayerService` общается вверх только через колбэки (`onTrackStarted`, `onTrackCompleted`, `onRequestNextTrack`, `onPeekNextTrack`, …), которые проставляются в конструкторе `ScheduleService`. UI читает состояние через `AppProvider`, а не из сервисов напрямую.

Какой трек играет следующим, решает **только `PlaybackQueue`** (`lib/services/audio/playback_queue.dart` — чистый класс без I/O, хорошо покрыт тестами). Очередь выбирает **только из уже скачанных** треков. Скачивание новых треков управляется `ScheduleService` (`onTrackStarted` → 2 новых трека на каждый сыгранный, плюс прелоады при старте/смене расписания), сами HTTP-загрузки — в `CacheService`. `AudioPlayerService` (`audio_service.dart`, разнесён по контроллерам в `lib/services/audio/controllers/`) играет только локальные файлы через SoLoud (форк в `flutter_soloud_fork/`, нужен для кроссфейда).

## Правила работы в этом репозитории

- **Перед изменением функции найди все её вызовы** (`Grep` по имени, включая колбэки, которые присваиваются полям `on*`). Большие файлы (`schedule_service.dart` 5k строк, `audio_service.dart` 3.8k, `app_provider.dart` 2.4k) полны fire-and-forget вызовов одного и того же метода из разных мест — изменение поведения в одном вызове задевает остальные.
- **Не дублируй логику — ищи существующую.** Проверки "скачан ли трек", "активен ли плейлист", "онлайн ли мы" уже есть (`CacheService.isTrackCached`, `Playlist.isActiveAt(getNowSynced())`, `ScheduleService._isOnline`). Не вызывай `DateTime.now()` для логики расписания — только `getNowSynced()` (серверное время, часы на точках часто врут).
- **Флаги-мьютексы** (`_isNavigating`, `_isDownloading`, `_isSwitchingPlaylist`, `suppressAutoStartOnInit`, `_isAddingToBlacklist`, …): ставить *после* ранних return, сбрасывать в `finally`. Флаг, выставленный после `await`, — не защита от гонки (два вызова успеют пройти проверку).
- **Не восстанавливай прошлое состояние из производных данных** (например, "какие плейлисты были активны" по списку треков) — храни его явно. Этот класс багов уже стрелял здесь дважды.
- `AudioServiceState.currentShuffledTracks` в queue-режиме — лишь зеркало `[current, next]` очереди. Любая запись в него должна уважать guard `onRequestNextTrack != null`.
- **Не меняй публичные методы сервисов и сигнатуры колбэков без правки всех вызовов** в том же изменении.
- Комментарии в коде — по-русски, в стиле существующих: объясняют *почему* (какой баг это чинит), а не что делает строка. Сохраняй существующие `ВАЖНО:`-комментарии при правке — они документируют реальные инциденты.
- Мёртвый код, ставший недостижимым после изменения, удаляй, а не оставляй "на всякий случай" (проверив, что вызовов действительно нет).
- Для изменений логики используй навык `safe-change` (`.claude/skills/safe-change/`), он задаёт обязательный порядок: найти затронутое → план и риски → изменение → тесты и сценарии из ARCHITECTURE.md.

## Тесты

Сервисы тянут нативный звук, SQLite и сеть — целиком их в тестах не поднимают. Принятый подход: **вынести решение в `static`/чистый метод и тестировать его** (примеры: `ScheduleService.diffActivePlaylistIds`, `shouldNotifyCurrentTrackChanged`, `AudioPlayerService.isDurationSuspiciouslyShort`), а конкретные классы мокать через `mocktail` (`class _MockCacheService extends Mock implements CacheService {}`). Безопасно конструировать: `AudioPlayerService()`, `AudioServiceState(SoLoudCrossfadeController())`, контроллеры из `audio/controllers/`, `PlaybackQueue`. `CacheService` с реальным диском тестируется через параметр `cacheDir:` во временной папке (см. `evict_lru_until_under_limit_test.dart`). Файл теста называется по поведению, а не по классу, и начинается с комментария "какой баг фиксирует". Подробности — агент `flutter-test-writer`.

Что тестами не покрыть (нативный кроссфейд, реальные загрузки) проверяется по логам с устройства: логи в `%LOCALAPPDATA%\SoundService\logs\` (Windows), кнопка "сохранить лог" в настройках дописывает сводку повторных загрузок (`CacheService.dumpDownloadAttemptsSummary`). Для разбора логов — агент `playback-log-analyst`.

## Прочее

- `README.md` местами устарел (версия, лимит кеша 20 ГБ, автозапуск через schtasks) — источник истины код: лимит кеша выбирает пользователь (`AppProvider.defaultCacheLimitGb`, LRU-эвикция), автозапуск Windows прописывает установщик в `HKLM\Run` (`installer.iss`).
- `lib/services/github_token.dart`, `release.token`, `release-read.token` — секреты, в git не попадают; не читай и не выводи их содержимое.
- Ветка разработки UI: `feature/mobile-redesign`; старый мобильный UI удалён, все экраны на `lib/widgets/redesign/` + `lib/theme/redesign_tokens.dart`, раскладка по ширине (телефон / планшет / TV).
