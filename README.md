# Sound Service

Музыкальный плеер на Flutter для коммерческих точек (магазины, кафе, салоны).
Воспроизводит фоновую музыку по расписанию + рекламные вставки, треки кешируются
для офлайн-работы, плеер сам стартует с системой и обновляется через GitHub Releases.

Текущая версия: **1.4.11**

---

## Платформы

| Платформа | Статус | Использование |
|---|---|---|
| **Windows 10/11** | основная | Магазины на мини-ПК |
| **Android** | основная | TV-box'ы |
| macOS / Linux / iOS | поддержка | в основном для разработки |

---

## Архитектура

### Технологии
- **Framework**: Flutter (Dart SDK ≥3.8)
- **State**: Provider
- **Audio**: `just_audio` + `flutter_soloud` (форк в `flutter_soloud_fork/` — нужен для crossfade)
- **Сеть**: `dio`, `connectivity_plus`
- **Хранение**: `sqflite` (Windows/Linux/macOS — через `sqflite_common_ffi`), `shared_preferences`, файловый кеш в `track_cache/`
- **Расписание**: `cron` + `ntp` (синхронизация времени с NTP-сервером — критично для расписания)

### Ключевые сервисы
```
lib/
├── main.dart                          # Точка входа, pre-warm SQLite/Prefs
├── models/                            # Playlist, Track, CachedTrack
├── providers/
│   ├── app_provider.dart              # Главный state holder
│   └── managers/                      # AuthManager и др.
├── services/
│   ├── api_service.dart               # HTTP к soundservice.me/api/v1
│   ├── audio_service.dart             # Воспроизведение + crossfade через SoLoud
│   ├── audio/
│   │   ├── controllers/               # track_source_resolver, commercial_playback_manager
│   │   ├── playback_queue.dart        # Детерминированная очередь
│   │   └── startup_autoplay.dart      # Авто-старт при запуске
│   ├── cache_service.dart             # Track cache: temp-file + atomic rename, eviction
│   ├── commercial_service.dart        # Рекламные вставки между треками
│   ├── schedule_service.dart          # Расписание плейлистов, синк, прелоад
│   ├── log_service.dart               # Файловый логгер для диагностики
│   └── ...
├── screens/                           # auth, player, playlists, profile
└── widgets/                           # save_log_button и др.
```

### Кеш треков

- Структура: `track_cache/<trackId>/audio.mp3 + cover.jpg + metadata.json`
- Скачивание: dio пишет в `audio.mp3.tmp`, после валидации размера — атомарный rename в `audio.mp3`. Если процесс умер до rename — orphan-папка, чистится при следующем старте (`cleanupOrphanTrackDirectories`).
- Лимит: **20 GB**. При превышении удаляются треки удалённых плейлистов **старше 30 дней**.
- Guard от дублей: `_downloadingTracks[trackId]` блокирует повторный скачивание того же ID.
- Счётчик повторных скачиваний (`dumpDownloadAttemptsSummary`) пишется в лог при сохранении лога — для диагностики трафика.

### Расписание

- Плейлисты приходят с сервера с `start_time`/`end_time`/`days`/`start_date`/`end_date`.
- Активный плейлист определяется по NTP-синхронизированному времени.
- Тик каждую минуту проверяет смену плейлиста, but `/schedule/playlists` запрос летит на сервер **не чаще раза в 30 секунд** (de-dup guard).
- `song_is_random` (порядок треков: рандом vs очередь) кешируется **на 24 часа** — раньше запрашивался каждую минуту.

### Авто-обновления

Клиент опрашивает GitHub Releases API через personal access token (read-only), сравнивает версии, скачивает `.exe` (Windows) или `.apk` (Android) и запускает инсталлятор. Токен лежит в `lib/services/github_token.dart` (gitignored).

### Автозапуск (Windows)
Через Task Scheduler (`schtasks`) с 60-сек задержкой, чтобы NTP/сеть успели подняться.

---

## Запуск с нуля

### 1. Требования
- Flutter SDK ≥3.8 (`flutter doctor` без красных)
- Windows: Visual Studio с C++ build tools (для desktop-сборки)
- Android: Android SDK + NDK
- (для релизов Windows) [Inno Setup](https://jrsoftware.org/isinfo.php) — собирает `.exe` инсталлятор

### 2. Зависимости
```powershell
flutter pub get
```

### 3. Токены (если нужны релизы или авто-обновления)

**Для авто-обновлений в клиенте** — скопируй шаблон и вставь свой read-only GitHub PAT:
```powershell
Copy-Item lib\services\github_token.example.dart lib\services\github_token.dart
# затем открой github_token.dart и замени github_pat_REPLACE_ME на реальный токен
```

**Для публикации релизов через `release.ps1`** — нужен PAT с правом на запись в репо релизов:
```powershell
Copy-Item release.token.example release.token
# открой release.token и впиши токен
```

Оба `.token` / `github_token.dart` в `.gitignore` — не коммитятся.

### 4. Запуск из исходников
```powershell
flutter run                    # выбрать устройство в интерактивном меню
flutter run -d windows         # Windows
flutter run -d <emulator-id>   # Android-эмулятор
```

Тестовый код доступа: `466430` (или спросить у Вадима).

---

## Сборка

### Быстрая сборка локально
```powershell
flutter build windows --release    # → build\windows\x64\runner\Release\
flutter build apk --release        # → build\app\outputs\flutter-apk\app-release.apk
```

### Сборка инсталлятора Windows (опционально)
Нужен установленный Inno Setup. После `flutter build windows --release`:
```powershell
& "C:\Program Files (x86)\Inno Setup 6\ISCC.exe" installer.iss
# → installer_output\SoundService_Setup_1.4.11.exe
```

### Публикация релиза на GitHub
`release.ps1` бампит версию, собирает обе платформы, тегает, пушит, создаёт GitHub Release с ассетами.

```powershell
.\release.ps1 -Platforms All -Version 1.4.12      # Windows + Android
.\release.ps1 -Platforms Windows -Version 1.4.12  # только Windows
.\release.ps1 -Platforms Android -Version 1.4.12  # только Android
```

Скрипт требует `release.token` и `lib/services/github_token.dart` (см. выше).

---

## API

Базовый URL: `https://soundservice.me/api/v1`

| Endpoint | Назначение | Частота вызова |
|---|---|---|
| `GET /schedule/playlists?code=<6-char>` | Плейлисты + треки + расписание | ≤1× / 30 с |
| `GET /settings?code=<6-char>` (`song_is_random`) | Глобальный режим: рандом vs очередь | 1× / 24 ч |
| `POST /commercials/...` | Рекламные вставки | по расписанию |

Полный формат ответа `/schedule/playlists`:
```json
{
  "playlists": [
    {
      "id": 1,
      "name": "Утренний плейлист",
      "start_time": "06:00",
      "end_time": "12:00",
      "days": [1, 2, 3, 4, 5],
      "start_date": "2026-01-01",
      "end_date": "2026-12-31",
      "tracks": [
        {
          "id": 42,
          "title": "Song",
          "artist": "Artist",
          "url": "https://.../song.mp3",
          "cover_url": "https://.../cover.jpg",
          "duration": 180
        }
      ]
    }
  ]
}
```

---

## Тесты

```powershell
flutter test                                              # все тесты
flutter test test/services/cleanup_orphan_track_dirs_test.dart   # точечно
```

Покрытие в основном на сервисах (`test/services/`): PlaybackQueue, кеш-логика, dedup-guards, startup autoplay.

---

## Диагностика

### Логи
- Пишутся в `%LOCALAPPDATA%\SoundService\logs\` (Windows) или `getApplicationDocumentsDirectory()/logs/` (Android).
- В UI на экране загрузки есть кнопка «сохранить лог» — копирует свежий лог на рабочий стол + дампит сводку повторных скачиваний (`dumpDownloadAttemptsSummary`).

### Если плеер не стартует
1. Проверить NTP — если системное время уехало, ни один плейлист не считается активным.
2. Проверить интернет — без него работа возможна только из кеша.
3. Сохранить лог и поискать `⚠️ REPEAT DOWNLOAD` — индикатор лишнего трафика.

---

## Что *не* надо отправлять заказчику

Если упаковываешь исходники для передачи — пользуйся `git archive`:
```powershell
git archive --format=zip --output=sound_service_v1.4.11.zip HEAD
```
Это автоматически отрежет всё что в `.gitignore`: `build/`, `.dart_tool/`, `installer_output/`, `release.token`, `lib/services/github_token.dart`, локальные `.bat`-скрипты, и т.д.

Не отправлять никогда: `release.token`, `lib/services/github_token.dart`, `.claude/`.
