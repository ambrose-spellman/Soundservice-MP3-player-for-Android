@echo off
netsh advfirewall firewall add rule name="SS_block" dir=out action=block program="C:\Users\Saikal\Desktop\SS\music_player_v3\build\windows\x64\runner\Debug\SoundService.exe" enable=yes
echo [BLOCKED] SoundService internet blocked
