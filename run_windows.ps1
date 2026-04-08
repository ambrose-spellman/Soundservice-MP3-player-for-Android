# Скрипт для запуска приложения на Windows
# Использование: .\run_windows.ps1

# 1. Закрываем предыдущий экземпляр
Write-Host "Закрываем предыдущий экземпляр..." -ForegroundColor Yellow
Stop-Process -Name "SoundService" -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1

# 2. Очищаем заблокированные файлы
Write-Host "Очищаем build artifacts..." -ForegroundColor Yellow
$debugDir = "build\windows\x64\runner\Debug"
Remove-Item "$debugDir\*.dll" -Force -ErrorAction SilentlyContinue
Remove-Item "$debugDir\SoundService.exe" -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path "build\native_assets\windows" | Out-Null

# 3. Собираем
Write-Host "Собираем..." -ForegroundColor Cyan
flutter build windows --debug
if ($LASTEXITCODE -ne 0) {
    Write-Host "Ошибка сборки!" -ForegroundColor Red
    exit 1
}

# 4. Запускаем
Write-Host "Запускаем SoundService..." -ForegroundColor Green
Start-Process "$debugDir\SoundService.exe"
