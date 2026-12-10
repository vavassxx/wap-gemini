@echo off
chcp 65001 >nul
rem === Настройки ===
if "%GEMINI_API_KEY%"=="" set GEMINI_API_KEY=ВСТАВЬТЕ_СЮДА_КЛЮЧ
rem set WAP_PASSWORD=1234
rem set GEMINI_MODEL=gemini-2.5-flash
rem set PORT=8080
cd /d "%~dp0"
python server.py
pause
