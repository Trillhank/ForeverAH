@echo off
setlocal
cd /d "%~dp0"

echo Building windowed System Tray ForeverAH_Sync.exe with PyInstaller...
python -m PyInstaller ^
    --noconfirm ^
    --onefile ^
    --windowed ^
    --icon foreverah.ico ^
    --name ForeverAH_Sync ^
    --hidden-import plyer.platforms.win.notification ^
    --hidden-import pystray._win32 ^
    --hidden-import PIL.Image ^
    --hidden-import PIL.ImageDraw ^
    --hidden-import tkinter ^
    --hidden-import tkinter.filedialog ^
    --hidden-import tkinter.messagebox ^
    --hidden-import tkinter.simpledialog ^
    --hidden-import tkinter.scrolledtext ^
    sync_agent.py

if %ERRORLEVEL% NEQ 0 (
    echo Build failed! Make sure you installed requirements.txt in an active Python environment.
    exit /b 1
)

echo.
echo Build succeeded! Windowless System Tray executable located at:
echo   %~dp0dist\ForeverAH_Sync.exe
endlocal
