@echo off
echo "Closing all Chrome instances..."
taskkill /F /IM chrome.exe /T > nul 2>&1

echo "Launching Flutter app in Chrome with web security disabled..."
flutter run -d chrome --web-browser-flag "--disable-web-security" --web-browser-flag "--user-data-dir=%TEMP%\chrome_dev_session"

echo "Done."
pause 