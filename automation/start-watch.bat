@echo off
rem Auto mode: watches private\handoff of every project in projects.json and runs ready instructions with Claude Code.
rem Double-click once after each boot. Close the "CC Handoff Watcher" window to stop.
cd /d "%~dp0..\.."
where claude >nul 2>nul
if errorlevel 1 (
  echo [watcher] The "claude" command was not found on PATH.
  pause
  exit /b 1
)
call claude auth status >nul 2>nul
if not errorlevel 1 goto ready
echo [watcher] Claude Code is not signed in. Opening the sign-in page, click "Authorize" there...
call claude auth login
call claude auth status >nul 2>nul
if not errorlevel 1 goto ready
echo [watcher] Still not signed in. Output of "claude auth status":
call claude auth status
pause
exit /b 1
:ready
if exist "%~dp0STOP" del "%~dp0STOP"
start "CC Handoff Watcher" /min powershell -NoExit -NoProfile -ExecutionPolicy Bypass -File "%~dp0watch-handoff.ps1"
