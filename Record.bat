@echo off
rem Restart the screen-take control panel on the side monitor (scene, devices, record/pause/stop, "Next", teleprompter).
rem The open panel is closed first. conhost --headless: no console window. Everyday launch: the "DevGuide Запис" shortcut.
powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | Where-Object CommandLine -like '*screen-take*panel.ps1*' | ForEach-Object { Stop-Process -Id $_.ProcessId }"
start "" conhost.exe --headless powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0.claude\skills\screen-take\panel.ps1"
