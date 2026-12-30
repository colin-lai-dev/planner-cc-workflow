@echo off
chcp 65001 >nul
cd /d "%~dp0"
python notify.py --test
timeout /t 8 >nul
