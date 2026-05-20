#Requires -Version 5.1
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,

    [int]$BuildNumber = 0
)

$ErrorActionPreference = 'Stop'

$Root     = $PSScriptRoot
$Pubspec  = Join-Path $Root 'pubspec.yaml'
$IssFile  = Join-Path $Root 'installer.iss'
$IsccPath = 'C:\Program Files (x86)\Inno Setup 6\ISCC.exe'

# Auto-increment build number
if ($BuildNumber -eq 0) {
    $line = Select-String -Path $Pubspec -Pattern '^version:' | Select-Object -First 1
    if ($line -match '\+(\d+)') {
        $BuildNumber = [int]$Matches[1] + 1
    } else {
        $BuildNumber = 1
    }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  SoundService Release Builder" -ForegroundColor Cyan
Write-Host "  Version: $Version+$BuildNumber" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

# [1/4] Update pubspec.yaml
Write-Host "[1/4] Updating pubspec.yaml..." -ForegroundColor Yellow
$pub = Get-Content $Pubspec -Raw
$pub = $pub -replace '(?m)^version:.*$', "version: $Version+$BuildNumber"
Set-Content $Pubspec $pub -Encoding utf8 -NoNewline
Write-Host "      version: $Version+$BuildNumber  OK" -ForegroundColor Green

# [2/4] Update installer.iss
Write-Host "[2/4] Updating installer.iss..." -ForegroundColor Yellow
$iss = Get-Content $IssFile -Raw
$iss = $iss -replace '#define MyAppVersion "[\d.]+"', "#define MyAppVersion `"$Version`""
Set-Content $IssFile $iss -Encoding utf8 -NoNewline
Write-Host "      MyAppVersion = $Version  OK" -ForegroundColor Green

# [3/4] Flutter build
Write-Host "[3/4] Running flutter build windows..." -ForegroundColor Yellow
Push-Location $Root
try {
    flutter build windows --release
    if ($LASTEXITCODE -ne 0) { throw "flutter build failed with exit code $LASTEXITCODE" }
} finally {
    Pop-Location
}
Write-Host "      Flutter build  OK" -ForegroundColor Green

# [4/4] Inno Setup
Write-Host "[4/4] Building installer (Inno Setup)..." -ForegroundColor Yellow
if (-not (Test-Path $IsccPath)) {
    throw "ISCC.exe not found: $IsccPath"
}
& $IsccPath $IssFile
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }
Write-Host "      Installer built  OK" -ForegroundColor Green

# Done
$outputDir = Join-Path $Root 'installer_output'
$exeFile   = Get-ChildItem $outputDir -Filter '*.exe' |
             Sort-Object LastWriteTime -Descending |
             Select-Object -First 1

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  DONE!" -ForegroundColor Green
Write-Host ""
if ($exeFile) {
    Write-Host "  Installer: $($exeFile.FullName)" -ForegroundColor White
    Write-Host ""
}
Write-Host "  Next steps:" -ForegroundColor Yellow
Write-Host "  1. git add pubspec.yaml installer.iss" -ForegroundColor White
Write-Host "  2. git commit -m 'chore: bump version to $Version'" -ForegroundColor White
Write-Host "  3. git tag v$Version" -ForegroundColor White
Write-Host "  4. git push && git push --tags" -ForegroundColor White
Write-Host "  5. Create GitHub Release with tag v$Version" -ForegroundColor White
if ($exeFile) {
    Write-Host "     Attach file: $($exeFile.Name)" -ForegroundColor White
}
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""
