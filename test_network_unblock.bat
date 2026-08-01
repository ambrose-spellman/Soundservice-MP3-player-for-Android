@echo off
netsh advfirewall firewall delete rule name="SS_block"
echo [UNBLOCKED] SoundService internet restored
