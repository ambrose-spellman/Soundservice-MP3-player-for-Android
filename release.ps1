#Requires -Version 5.1
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,

    [int]$BuildNumber = 0,

    # Which platforms this release targets. The release will only contain the
    # binaries for the chosen platforms — and the client only notifies a
    # platform when its binary is present in the release. So a Windows-only
    # fix never reaches Android, and vice-versa, while the version number stays
    # global (one shared core).
    [ValidateSet('All', 'Windows', 'Android')]
    [string]$Platforms = 'All'
)

$ErrorActionPreference = 'Stop'
# PowerShell 5.1 defaults to TLS 1.0 — force TLS 1.2 for GitHub API and uploads
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$Root      = $PSScriptRoot
$Pubspec   = Join-Path $Root 'pubspec.yaml'
$IssFile   = Join-Path $Root 'installer.iss'
$IsccPath  = 'C:\Program Files (x86)\Inno Setup 6\ISCC.exe'
$RepoOwner = 'ambrose-spellman'
$RepoName  = 'Soundservice-MP3-player-for-Android'

# GitHub token — read from an untracked file (release.token), never hardcoded.
# Copy release.token.example -> release.token and paste your PAT.
$TokenFile = Join-Path $Root 'release.token'
if (-not (Test-Path $TokenFile)) {
    throw "release.token not found next to release.ps1. Copy release.token.example to release.token and paste your GitHub PAT (the file is gitignored)."
}
$GhToken = (Get-Content $TokenFile -Raw).Trim()
if ([string]::IsNullOrWhiteSpace($GhToken)) { throw "release.token is empty." }

$BuildWindows = $Platforms -in @('All', 'Windows')
$BuildAndroid = $Platforms -in @('All', 'Android')

# Auto-increment build number
if ($BuildNumber -eq 0) {
    $line = Select-String -Path $Pubspec -Pattern '^version:' | Select-Object -First 1
    if ($line -match '\+(\d+)') { $BuildNumber = [int]$Matches[1] + 1 } else { $BuildNumber = 1 }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  SoundService Release Builder" -ForegroundColor Cyan
Write-Host "  Version:   $Version+$BuildNumber" -ForegroundColor Cyan
Write-Host "  Platforms: $Platforms" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

# Update pubspec.yaml (version is global — one shared core)
Write-Host "[*] Updating pubspec.yaml..." -ForegroundColor Yellow
$pub = Get-Content $Pubspec -Raw
$pub = $pub -replace '(?m)^version:.*$', "version: $Version+$BuildNumber"
Set-Content $Pubspec $pub -Encoding utf8 -NoNewline
Write-Host "      version: $Version+$BuildNumber  OK" -ForegroundColor Green

# Artifacts to upload to the GitHub release
$artifacts = @()

# ---------------------------------------------------------------------------
# Windows: flutter build + Inno Setup installer
# ---------------------------------------------------------------------------
if ($BuildWindows) {
    Write-Host "[*] Updating installer.iss..." -ForegroundColor Yellow
    $iss = Get-Content $IssFile -Raw
    $iss = $iss -replace '#define MyAppVersion "[\d.]+"', "#define MyAppVersion `"$Version`""
    Set-Content $IssFile $iss -Encoding utf8 -NoNewline
    Write-Host "      MyAppVersion = $Version  OK" -ForegroundColor Green

    Write-Host "[*] flutter build windows --release..." -ForegroundColor Yellow
    Push-Location $Root
    try {
        flutter build windows --release
        if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed (exit $LASTEXITCODE)" }
    } finally {
        Pop-Location
    }
    Write-Host "      Windows build  OK" -ForegroundColor Green

    Write-Host "[*] Building installer (Inno Setup)..." -ForegroundColor Yellow
    if (-not (Test-Path $IsccPath)) { throw "ISCC.exe not found: $IsccPath" }
    & $IsccPath $IssFile
    if ($LASTEXITCODE -ne 0) { throw "ISCC failed (exit $LASTEXITCODE)" }

    $outputDir = Join-Path $Root 'installer_output'
    $exeFile   = Get-ChildItem $outputDir -Filter '*.exe' |
                 Sort-Object LastWriteTime -Descending |
                 Select-Object -First 1
    if (-not $exeFile) { throw "Installer .exe not found in $outputDir" }
    Write-Host "      Installer: $($exeFile.Name)  OK" -ForegroundColor Green

    # Keep only the latest 2 installers locally
    $allExes = Get-ChildItem $outputDir -Filter '*.exe' | Sort-Object LastWriteTime -Descending
    if ($allExes.Count -gt 2) {
        $allExes | Select-Object -Skip 2 | ForEach-Object {
            Remove-Item $_.FullName -Force
            Write-Host "      Removed old installer: $($_.Name)" -ForegroundColor DarkGray
        }
    }

    $artifacts += $exeFile.FullName
}

# ---------------------------------------------------------------------------
# Android: universal APK (single file → no ABI guessing on the client side)
# ---------------------------------------------------------------------------
if ($BuildAndroid) {
    Write-Host "[*] flutter build apk --release (universal)..." -ForegroundColor Yellow
    Push-Location $Root
    try {
        flutter build apk --release
        if ($LASTEXITCODE -ne 0) { throw "flutter build apk failed (exit $LASTEXITCODE)" }
    } finally {
        Pop-Location
    }

    $apkSrc = Join-Path $Root 'build\app\outputs\flutter-apk\app-release.apk'
    if (-not (Test-Path $apkSrc)) { throw "APK not found: $apkSrc" }

    # Versioned, descriptive name for the release asset
    $apkDest = Join-Path $env:TEMP "SoundService_$Version.apk"
    Copy-Item $apkSrc $apkDest -Force
    Write-Host "      APK: SoundService_$Version.apk  OK" -ForegroundColor Green

    $artifacts += $apkDest
}

if ($artifacts.Count -eq 0) { throw "No artifacts were built for platforms '$Platforms'." }

# ---------------------------------------------------------------------------
# Git: commit version bump, tag, push
# ---------------------------------------------------------------------------
Write-Host "[*] Git commit, tag, push..." -ForegroundColor Yellow
Push-Location $Root
try {
    $filesToAdd = @('pubspec.yaml')
    if ($BuildWindows) { $filesToAdd += 'installer.iss' }
    git add $filesToAdd
    git commit -m "chore: bump version to $Version ($Platforms)"
    if ($LASTEXITCODE -ne 0) { throw "git commit failed" }
    git tag "v$Version"
    if ($LASTEXITCODE -ne 0) { throw "git tag failed" }
    git push
    if ($LASTEXITCODE -ne 0) { throw "git push failed" }
    git push origin "v$Version"
    if ($LASTEXITCODE -ne 0) { throw "git push tag failed" }
} finally {
    Pop-Location
}
Write-Host "      Git  OK" -ForegroundColor Green

# ---------------------------------------------------------------------------
# GitHub Release + asset upload (Invoke-RestMethod, 10-min timeout per asset)
# ---------------------------------------------------------------------------
Write-Host "[*] Creating GitHub Release v$Version..." -ForegroundColor Yellow

$headers = @{
    'Authorization' = "Bearer $GhToken"
    'Accept'        = 'application/vnd.github+json'
    'Content-Type'  = 'application/json'
}

$releaseBody = @{
    tag_name    = "v$Version"
    name        = "v$Version"
    body        = "Release v$Version ($Platforms)"
    draft       = $false
    prerelease  = $false
    make_latest = "true"
} | ConvertTo-Json

$releaseResp = Invoke-RestMethod `
    -Uri "https://api.github.com/repos/$RepoOwner/$RepoName/releases" `
    -Method Post `
    -Headers $headers `
    -Body $releaseBody

$uploadUrl = $releaseResp.upload_url -replace '\{.*\}', ''
Write-Host "      Release created: $($releaseResp.html_url)" -ForegroundColor Green

$uploadHeaders = @{
    'Authorization' = "Bearer $GhToken"
    'Accept'        = 'application/vnd.github+json'
    'Content-Type'  = 'application/octet-stream'
}

foreach ($file in $artifacts) {
    $name = Split-Path $file -Leaf
    Write-Host "      Uploading $name..." -ForegroundColor Yellow
    $bytes = [System.IO.File]::ReadAllBytes($file)
    $null = Invoke-RestMethod `
        -Uri "${uploadUrl}?name=$name" `
        -Method Post `
        -Headers $uploadHeaders `
        -Body $bytes `
        -TimeoutSec 600
    Write-Host "      Uploaded $name  OK" -ForegroundColor Green
}

# Done
Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  DONE!  v$Version  [$Platforms]" -ForegroundColor Green
Write-Host "  $($releaseResp.html_url)" -ForegroundColor White
foreach ($file in $artifacts) {
    Write-Host "  Asset: $(Split-Path $file -Leaf)" -ForegroundColor White
}
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""
