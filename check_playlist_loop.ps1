# Analyzes the log for the mega-playlist looping bug.
# Usage: .\check_playlist_loop.ps1 [-LogPath path_to_log]
param(
    [string]$LogPath
)

if (-not $LogPath) {
    $today = Get-Date -Format "yyyy-MM-dd"
    $LogPath = "$env:LOCALAPPDATA\SoundService\logs\log_$today.txt"
}

if (-not (Test-Path $LogPath)) {
    Write-Host "Log not found: $LogPath" -ForegroundColor Red
    exit 1
}

Write-Host "=== Log: $LogPath ===" -ForegroundColor Cyan
Write-Host ""

$content = Get-Content $LogPath -Raw

Write-Host "=== Mega-playlist size over time (last 5 distinct sizes) ===" -ForegroundColor Cyan
$sizeMatches = [regex]::Matches($content, "Final synced index: (\d+)/(\d+)")
$uniqueSizes = $sizeMatches | ForEach-Object { [int]$_.Groups[2].Value } | Select-Object -Unique | Sort-Object
$uniqueSizes | Select-Object -Last 5 | ForEach-Object { Write-Host "  $_ tracks" }

Write-Host ""
Write-Host "=== Unique track IDs actually played (notifying track started) ===" -ForegroundColor Cyan
$playedMatches = [regex]::Matches($content, "notifying track started: (\d+)")
$playedIds = $playedMatches | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique | Sort-Object
$count = $playedIds.Count
Write-Host "Distinct tracks played this session: $count"
Write-Host "IDs: $($playedIds -join ' ')"

Write-Host ""
Write-Host "=== Verdict ===" -ForegroundColor Cyan
$lastTotal = if ($uniqueSizes.Count -gt 0) { $uniqueSizes[-1] } else { 0 }

if ($count -lt 8 -and $lastTotal -gt 30) {
    Write-Host "LOOKS LIKE THE BUG: list grew to $lastTotal tracks, but only $count were actually played - rotation is not expanding." -ForegroundColor Red
} else {
    Write-Host "LOOKS FINE: $count distinct tracks played out of a list of $lastTotal - rotation is expanding along with the list." -ForegroundColor Green
}
