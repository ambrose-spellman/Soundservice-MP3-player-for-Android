# ============================================================
#  SoundService — ЛОКАЛЬНАЯ ПРЕ-ПРОДАКШН СБОРКА (для ручного теста)
#  Запуск: .\build_release.ps1
#
#  Собирает Windows-инсталлятор + Android APK (по одному на архитектуру)
#  из ТЕКУЩЕЙ версии в pubspec.yaml — версию НЕ бампает, в git НИЧЕГО
#  не коммитит/не тегает/не пушит, в GitHub Release НЕ публикует.
#  Только для локального теста перед релизом.
#
#  Готовые файлы всегда в одном месте: dist\<версия>\
#  (build\ и installer_output\ — внутренние рабочие папки Flutter/Inno,
#  туда лазить не нужно, всё нужное копируется сюда же в dist\)
#
#  Когда фиксы протестированы — публикуй релиз через .\release.ps1
#  (та бампает версию, коммитит, тегает, пушит и создаёт GitHub Release).
#
#  Опции:
#    -SkipTests    — пропустить unit-тесты
#    -AndroidOnly  — только Android APK
#    -WindowsOnly  — только Windows EXE + инсталлятор
#    -SkipInstaller — не собирать Inno Setup (только EXE)
# ============================================================
param(
    [switch]$SkipTests,
    [switch]$AndroidOnly,
    [switch]$WindowsOnly,
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
$Host.UI.RawUI.WindowTitle = "SoundService Build"

# ── Цвета для вывода ────────────────────────────────────────
function Write-Step  { param($msg) Write-Host "`n>> $msg" -ForegroundColor Cyan }
function Write-OK    { param($msg) Write-Host "  OK $msg" -ForegroundColor Green }
function Write-Fail  { param($msg) Write-Host "`nFAIL $msg" -ForegroundColor Red }
function Write-Info  { param($msg) Write-Host "  $msg"  -ForegroundColor Gray }
function Write-Warn  { param($msg) Write-Host "  WARN $msg" -ForegroundColor Yellow }

# ── Старт ───────────────────────────────────────────────────
$startTime = Get-Date
Write-Host "
╔══════════════════════════════════════════╗
║   SoundService — Local Pre-Prod Build   ║
╚══════════════════════════════════════════╝" -ForegroundColor Magenta

# ── Определяем версию из pubspec.yaml ───────────────────────
$pubspec   = Get-Content "pubspec.yaml" -Raw
$version   = if ($pubspec -match 'version:\s+([0-9]+\.[0-9]+\.[0-9]+)') { $matches[1] } else { "1.0.0" }
$buildNum  = if ($pubspec -match 'version:\s+[0-9]+\.[0-9]+\.[0-9]+\+([0-9]+)') { $matches[1] } else { "1" }

Write-Info "Версия: $version+$buildNum (из pubspec.yaml, не бампается)"
Write-Info "Дата:   $(Get-Date -Format 'dd.MM.yyyy HH:mm')"

# ── Папка для артефактов — ЕДИНОЕ место для всех готовых файлов ──
$outputDir = ".\dist\$version"
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

# ─────────────────────────────────────────────────────────────
# ШАГ 1: Unit-тесты (весь набор test/, не только часть)
# ─────────────────────────────────────────────────────────────
if (-not $SkipTests) {
    Write-Step "Запускаем unit-тесты (весь test/)..."
    & flutter test --reporter=compact
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Тесты не прошли! Сборка прервана."
        Write-Host "  Используй -SkipTests чтобы пропустить тесты (не рекомендуется)" -ForegroundColor Yellow
        exit 1
    }
    Write-OK "Все тесты прошли"
} else {
    Write-Warn "Тесты пропущены (-SkipTests)"
}

# ─────────────────────────────────────────────────────────────
# ШАГ 2: flutter pub get (на всякий случай)
# ─────────────────────────────────────────────────────────────
Write-Step "Проверяем зависимости..."
& flutter pub get
if ($LASTEXITCODE -ne 0) { Write-Fail "flutter pub get провалился"; exit 1 }
Write-OK "Зависимости актуальны"

# ─────────────────────────────────────────────────────────────
# ШАГ 2b: github_token.dart из release-read.token — read-only токен,
# который зашивается в клиент для проверки обновлений (UpdateService).
# release-read.token лежит вне git (см. .gitignore) — бэкапь его сама
# (менеджер паролей и т.п.), тогда github_token.dart переживёт любую
# переустановку/новую машину без ручного редактирования закодированного
# файла и без "ой, а токена нет".
# ─────────────────────────────────────────────────────────────
Write-Step "Обновляем github_token.dart из release-read.token..."
$readTokenFile = "release-read.token"
if (Test-Path $readTokenFile) {
    $readToken = (Get-Content $readTokenFile -Raw).Trim()
    if ($readToken) {
        $tokenDartContent = @"
// GitHub Personal Access Token for the Releases API (private repo).
//
// This file is intentionally NOT tracked in git (see .gitignore).
// Auto-regenerated from release-read.token by build_release.ps1/release.ps1
// on every build — edit release-read.token, not this file directly.
//
// SECURITY: a token embedded in the client is still extractable from the
// shipped APK/EXE. Keep it low-privilege (read-only on releases) and rotate
// it if leaked.
const githubToken =
    '$readToken';
"@
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText("lib\services\github_token.dart", $tokenDartContent, $enc)
        Write-OK "github_token.dart обновлён из release-read.token"
    } else {
        Write-Warn "release-read.token пуст — github_token.dart НЕ обновлён"
    }
} else {
    Write-Warn "release-read.token не найден — автообновление в клиенте будет неисправно, если lib\services\github_token.dart отсутствует/устарел"
}

# ─────────────────────────────────────────────────────────────
# ШАГ 3: Сборка Windows
# ─────────────────────────────────────────────────────────────
if (-not $AndroidOnly) {
    Write-Step "Сборка Windows (release)..."

    # Закрываем запущенный плеер если он висит (иначе MSB3073)
    $proc = Get-Process -Name "SoundService" -ErrorAction SilentlyContinue
    if ($proc) {
        Write-Info "Останавливаем запущенный SoundService..."
        $proc | Stop-Process -Force
        Start-Sleep -Seconds 2
    }

    & flutter build windows --release
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Сборка Windows провалилась!"
        Write-Host "  Убедись что SoundService.exe не запущен и попробуй снова" -ForegroundColor Yellow
        exit 1
    }
    Write-OK "Windows-сборка готова: build\windows\x64\runner\Release\"

    # ── Inno Setup (инсталлятор) — единственный полноценный Windows-артефакт ──
    # Голый SoundService.exe из Release\ без соседних DLL и data\ не запустится
    # на другой машине, поэтому копируем в dist\ ТОЛЬКО инсталлятор.
    $installerBuilt = $false
    if (-not $SkipInstaller) {
        Write-Step "Собираем Inno Setup инсталлятор..."

        # Ищем iscc.exe: обычная (admin) установка и per-user установка
        # (ставится сюда без прав администратора — см. project-dev-environment)
        $isccPaths = @(
            "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
            "C:\Program Files\Inno Setup 6\ISCC.exe",
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
            "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
        )
        $iscc = $isccPaths | Where-Object { Test-Path $_ } | Select-Object -First 1

        if ($iscc) {
            # Update version in installer.iss
            $issContent = [System.IO.File]::ReadAllText("installer.iss", [System.Text.Encoding]::UTF8)
            $issContent = $issContent -replace '#define MyAppVersion "[^"]*"', "#define MyAppVersion `"$version`""
            [System.IO.File]::WriteAllText("installer.iss", $issContent, [System.Text.Encoding]::UTF8)

            & $iscc "installer.iss"
            if ($LASTEXITCODE -ne 0) {
                Write-Fail "Inno Setup провалился!"
            } else {
                $installer = Get-ChildItem "installer_output\*.exe" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if ($installer) {
                    Copy-Item $installer.FullName "$outputDir\SoundService_Setup_$version.exe" -Force
                    Write-OK "Инсталлятор: $outputDir\SoundService_Setup_$version.exe"
                    $installerBuilt = $true
                }
            }
        } else {
            Write-Warn "Inno Setup не найден — Windows-инсталлятор НЕ собран"
            Write-Host "    Скачай: https://jrsoftware.org/isdl.php (ставится и без прав администратора)" -ForegroundColor Gray
        }
    }

    if (-not $installerBuilt) {
        Write-Warn "В dist\ НЕ будет рабочего Windows-артефакта (только инсталлятор запускается на другой машине)."
        Write-Host "    Голый Release\SoundService.exe без DLL/data\ не переносится — тестируй прямо из build\windows\x64\runner\Release\ на этой машине." -ForegroundColor Gray
    }
}

# ─────────────────────────────────────────────────────────────
# ШАГ 4: Сборка Android APK (split-per-abi — для локального теста
# на конкретных устройствах; для релиза используется универсальный APK
# через release.ps1, чтобы клиент не гадал с архитектурой при автообновлении)
# ─────────────────────────────────────────────────────────────
if (-not $WindowsOnly) {
    Write-Step "Сборка Android APK (release, split-per-abi)..."
    & flutter build apk --release --split-per-abi
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Сборка Android провалилась!"
        Write-Host "  Проверь: flutter doctor, Android SDK, JAVA_HOME" -ForegroundColor Yellow
        exit 1
    }

    # Копируем APK в dist/
    $apks = Get-ChildItem "build\app\outputs\flutter-apk\app-*-release.apk" -ErrorAction SilentlyContinue
    foreach ($apk in $apks) {
        $arch = if ($apk.Name -match 'app-(.+)-release') { $matches[1] } else { "universal" }
        $dest = "$outputDir\SoundService_${version}_${arch}.apk"
        Copy-Item $apk.FullName $dest -Force
        Write-OK "APK ($arch): $dest"
    }

    # Если нет split APK — берём обычный
    if (-not $apks) {
        $apk = "build\app\outputs\flutter-apk\app-release.apk"
        if (Test-Path $apk) {
            Copy-Item $apk "$outputDir\SoundService_$version.apk" -Force
            Write-OK "APK: $outputDir\SoundService_$version.apk"
        }
    }
}

# ─────────────────────────────────────────────────────────────
# ИТОГ
# ─────────────────────────────────────────────────────────────
$elapsed = [math]::Round(((Get-Date) - $startTime).TotalMinutes, 1)

Write-Host "
╔══════════════════════════════════════════╗
║            СБОРКА ЗАВЕРШЕНА             ║
╚══════════════════════════════════════════╝" -ForegroundColor Green

Write-Host "  Версия:   $version" -ForegroundColor White
Write-Host "  Время:    ${elapsed} мин" -ForegroundColor White
Write-Host "  Папка:    $((Resolve-Path $outputDir).Path)" -ForegroundColor White

# Показываем итоговые файлы
Write-Host "`n  Артефакты (dist\$version\):" -ForegroundColor White
$items = Get-ChildItem $outputDir
if ($items) {
    $items | ForEach-Object {
        $size = [math]::Round($_.Length / 1MB, 1)
        Write-Host "    $($_.Name)  (${size} MB)" -ForegroundColor Cyan
    }
} else {
    Write-Warn "dist\$version\ пуст — ничего не собралось (см. предупреждения выше)"
}

Write-Host ""
