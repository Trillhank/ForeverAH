@echo off
setlocal
cd /d "%~dp0"

set "CSC=C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" (
    echo ERROR: Built-in .NET Framework 4.x compiler not found at %CSC%
    exit /b 1
)

echo Compiling native C# ForeverAH_Sync_v2.exe...
"%CSC%" /nologo /target:winexe /optimize+ ^
    /out:ForeverAH_Sync_v2.exe ^
    /win32icon:..\companion\foreverah.ico ^
    /r:System.dll ^
    /r:System.Core.dll ^
    /r:System.Drawing.dll ^
    /r:System.Windows.Forms.dll ^
    /r:System.Web.Extensions.dll ^
    Program.cs

if %ERRORLEVEL% NEQ 0 (
    echo Build failed!
    exit /b 1
)

echo Build succeeded: %~dp0ForeverAH_Sync_v2.exe
endlocal
