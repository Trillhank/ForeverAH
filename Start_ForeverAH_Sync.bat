@echo off
setlocal
set "BASE=%~dp0"
if "%BASE:~-1%"=="\" set "BASE=%BASE:~0,-1%"

set "PYTHONW=%BASE%\.venv\Scripts\pythonw.exe"
if not exist "%PYTHONW%" set "PYTHONW=%BASE%\..\.venv\Scripts\pythonw.exe"

start "" "%PYTHONW%" "%BASE%\companion\sync_agent.py" --config "%BASE%\foreverah_config.json" --state-file "%BASE%\foreverah_agent_state.json"
endlocal
