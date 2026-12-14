@echo off
REM ============================================================
REM  LAN Tank - run with console window (for reading logs)
REM  Use this one when something goes wrong and you need output.
REM ============================================================

setlocal
set "GODOT=D:\Godot\Godot_v4.7.2-stable_win64_console.exe"

REM %~dp0 ends with a backslash; strip it, otherwise the quoted path
REM becomes "D:\GameDev2\" which Godot rejects as an invalid project path.
set "PROJECT=%~dp0"
if "%PROJECT:~-1%"=="\" set "PROJECT=%PROJECT:~0,-1%"

if not exist "%GODOT%" (
    echo  [ERROR] Godot console exe not found at %GODOT%
    pause
    exit /b 1
)

echo Starting LAN Tank with console...
echo Close this window to stop the game.
echo.
"%GODOT%" --path "%PROJECT%"

if errorlevel 1 (
    echo.
    echo  [Game exited with an error. See messages above.]
    pause
)

endlocal
