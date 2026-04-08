$path = 'c:\Users\Saikal\Desktop\SS\music_player_v3\build_release.ps1'
$content = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
$enc = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($path, $content, $enc)
Write-Host 'Saved with UTF-8 BOM'
