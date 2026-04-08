# ============================================================
#  SoundService — скрипт сборки релиза
#  Запуск: .\build_release.ps1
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

# ── Старт ───────────────────────────────────────────────────
$startTime = Get-Date
Write-Host "
╔══════════════════════════════════════════╗
║   SoundService — Release Build Script   ║
╚══════════════════════════════════════════╝" -ForegroundColor Magenta

# ── Определяем версию из pubspec.yaml ───────────────────────
$pubspec   = Get-Content "pubspec.yaml" -Raw
$version   = if ($pubspec -match 'version:\s+([0-9]+\.[0-9]+\.[0-9]+)') { $matches[1] } else { "1.0.0" }
$buildNum  = if ($pubspec -match 'version:\s+[0-9]+\.[0-9]+\.[0-9]+\+([0-9]+)') { $matches[1] } else { "1" }

Write-Info "Версия: $version+$buildNum"
Write-Info "Дата:   $(Get-Date -Format 'dd.MM.yyyy HH:mm')"

# ── Папка для артефактов ─────────────────────────────────────
$outputDir = ".\dist\$version"
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

# ─────────────────────────────────────────────────────────────
# ШАГ 1: Unit-тесты
# ─────────────────────────────────────────────────────────────
if (-not $SkipTests) {
    Write-Step "Запускаем unit-тесты..."
    & flutter test test/models/ --reporter=compact
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Тесты не прошли! Сборка прервана."
        Write-Host "  Используй -SkipTests чтобы пропустить тесты (не рекомендуется)" -ForegroundColor Yellow
        exit 1
    }
    Write-OK "Все тесты прошли"
} else {
    Write-Host "`nWARN Тесты пропущены (-SkipTests)" -ForegroundColor Yellow
}

# ─────────────────────────────────────────────────────────────
# ШАГ 2: flutter pub get (на всякий случай)
# ─────────────────────────────────────────────────────────────
Write-Step "Проверяем зависимости..."
& flutter pub get
if ($LASTEXITCODE -ne 0) { Write-Fail "flutter pub get провалился"; exit 1 }
Write-OK "Зависимости актуальны"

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
    Write-OK "Windows EXE собран: build\windows\x64\runner\Release\SoundService.exe"

    # Копируем EXE в dist/ для удобства
    $winRelease = "build\windows\x64\runner\Release"
    Copy-Item "$winRelease\SoundService.exe" "$outputDir\SoundService_$version.exe" -ErrorAction SilentlyContinue

    # ── Inno Setup (инсталлятор) ─────────────────────────────
    if (-not $SkipInstaller) {
        Write-Step "Собираем Inno Setup инсталлятор..."

        # Ищем iscc.exe в стандартных местах
        $isccPaths = @(
            "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
            "C:\Program Files\Inno Setup 6\ISCC.exe",
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        )
        $iscc = $isccPaths | Where-Object { Test-Path $_ } | Select-Object -First 1

        if ($iscc) {
            # Update version in installer.iss
            $issContent = [System.IO.File]::ReadAllText("installer.iss", [System.Text.Encoding]::UTF8)
            $issContent = $issContent -replace '#define MyAppVersion "[^"]*"', "#define MyAppVersion `"$version`""
            [System.IO.File]::WriteAllText("installer.iss", $issContent, [System.Text.Encoding]::UTF8)

            & $iscc "installer.iss"
            if ($LASTEXITCODE -ne 0) {
                Write-Fail "Inno Setup провалился! (но EXE собран — продолжаем)"
            } else {
                # Копируем installer в dist/
                $installer = Get-ChildItem "installer_output\*.exe" | Select-Object -First 1
                if ($installer) {
                    Copy-Item $installer.FullName "$outputDir\SoundService_Setup_$version.exe"
                    Write-OK "Инсталлятор: $outputDir\SoundService_Setup_$version.exe"
                }
            }
        } else {
            Write-Host "  WARN Inno Setup не найден — пропускаем инсталлятор" -ForegroundColor Yellow
            Write-Host "    Скачай: https://jrsoftware.org/isdl.php" -ForegroundColor Gray
        }
    }
}

# ─────────────────────────────────────────────────────────────
# ШАГ 4: Сборка Android APK
# ─────────────────────────────────────────────────────────────
if (-not $WindowsOnly) {
    Write-Step "Сборка Android APK (release)..."
    & flutter build apk --release --split-per-abi
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Сборка Android провалилась!"
        Write-Host "  Проверь: flutter doctor, Android SDK, JAVA_HOME" -ForegroundColor Yellow
        exit 1
    }

    # Копируем APK в dist/
    $apks = Get-ChildItem "build\app\outputs\flutter-apk\app-*-release.apk" -ErrorAction SilentlyContinue
    foreach ($apk in $apks) {
        # Переименовываем: app-arm64-v8a-release.apk → SoundService_1.0.0_arm64.apk
        $arch = if ($apk.Name -match 'app-(.+)-release') { $matches[1] } else { "universal" }
        $dest = "$outputDir\SoundService_${version}_${arch}.apk"
        Copy-Item $apk.FullName $dest
        Write-OK "APK ($arch): $dest"
    }

    # Если нет split APK — берём обычный
    if (-not $apks) {
        $apk = "build\app\outputs\flutter-apk\app-release.apk"
        if (Test-Path $apk) {
            Copy-Item $apk "$outputDir\SoundService_$version.apk"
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
Write-Host "`n  Артефакты:" -ForegroundColor White
Get-ChildItem $outputDir | ForEach-Object {
    $size = [math]::Round($_.Length / 1MB, 1)
    Write-Host "    $($_.Name)  (${size} MB)" -ForegroundColor Cyan
}

Write-Host ""
