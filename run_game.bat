@echo off
REM ============================================================
REM  LAN Tank launcher
REM  Double-click this file to start the game.
REM  (ASCII-only on purpose: cmd.exe mangles UTF-8 in .bat files)
REM ============================================================

setlocal
set "GODOT=D:\Godot\Godot_v4.7.2-stable_win64.exe"

REM %~dp0 ends with a backslash; strip it, otherwise the quoted path
REM becomes "D:\GameDev2\" which Godot rejects as an invalid project path.
set "PROJECT=%~dp0"
if "%PROJECT:~-1%"=="\" set "PROJECT=%PROJECT:~0,-1%"

if not exist "%GODOT%" (
    echo.
    echo  [ERROR] Godot not found at:
    echo          %GODOT%
    echo.
    echo  Edit this file and point GODOT at your Godot executable.
    echo.
    pause
    exit /b 1
)

if not exist "%PROJECT%\project.godot" (
    echo.
    echo  [ERROR] project.godot not found in:
    echo          %PROJECT%
    echo          Put this .bat file in the project root.
    echo.
    pause
    exit /b 1
)

echo Starting LAN Tank...
echo   Godot  : %GODOT%
echo   Project: %PROJECT%
echo.

start "" "%GODOT%" --path "%PROJECT%"

endlocal
