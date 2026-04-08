$inputFile = 'lib/services/schedule_service.dart'
$lines = Get-Content $inputFile -Encoding UTF8
$result = New-Object System.Collections.Generic.List[string]
$i = 0
$removed = 0

$removePatterns = @(
    'Mega playlist updated with new local paths',
    'Mega playlist unchanged',
    'Updated AudioService with new mega playlist tracks',
    'Triggering track download after completion',
    'Mega playlist updated after track completion',
    'Detected pause - clearing lastSentCurrentSongId',
    'Track switched - updating UI immediately',
    'Playlist changed, updating current active playlist',
    'Playlist ready, updating readiness status',
    'Marked playlist',
    'Marked mega playlist',
    'This is a preparation request',
    'ApiService and CacheService set',
    'Reset download pause flag',
    '_startScheduleTimer\(\) called',
    'No current track to send after wait',
    'Active playlists changed on track completion'
)

while ($i -lt $lines.Count) {
    $line = $lines[$i]
    if ($line -match '^\s+debugPrint\(' -and $line -notmatch 'foundation\.debugPrint') {
        $block = New-Object System.Collections.Generic.List[string]
        $depth = 0
        $j = $i
        while ($j -lt $lines.Count) {
            $block.Add($lines[$j])
            $chars = $lines[$j].ToCharArray()
            foreach ($ch in $chars) {
                if ($ch -eq '(') { $depth++ }
                elseif ($ch -eq ')') { $depth-- }
            }
            if ($depth -le 0) { break }
            $j++
        }
        $blockText = $block -join ' '
        $shouldRemove = $false
        foreach ($pattern in $removePatterns) {
            if ($blockText -match $pattern) {
                $shouldRemove = $true
                break
            }
        }
        if ($shouldRemove) { $removed++ }
        else { foreach ($bl in $block) { $result.Add($bl) } }
        $i = $j + 1
    } else {
        $result.Add($line)
        $i++
    }
}

Set-Content $inputFile -Value $result -Encoding UTF8
Write-Host "Removed $removed more blocks. Remaining lines: $($result.Count)"
