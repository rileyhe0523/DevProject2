@echo off
REM ============================================================
REM  LAN Tank - one-click network fix
REM
REM  Windows blocks inbound connections on "Public" networks, which is
REM  why phones cannot reach the game page. This script:
REM    1. asks for administrator rights (UAC prompt)
REM    2. flips the network profile to Private
REM    3. opens TCP 8080 and 8081 in the firewall
REM
REM  Double-click it, click "Yes" on the UAC prompt, done.
REM  ASCII-only on purpose: cmd.exe mangles UTF-8 in .bat files.
REM ============================================================

setlocal
title LAN Tank - Network Fix

REM --- self-elevate ---
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting administrator rights...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo.
echo ============================================================
echo   LAN Tank - network fix (running as administrator)
echo ============================================================
echo.

echo [1/3] Current network profile:
powershell -NoProfile -Command "Get-NetConnectionProfile | ForEach-Object { '      ' + $_.InterfaceAlias + ' -> ' + $_.NetworkCategory }"
echo.

echo [2/3] Setting network profile to Private...
powershell -NoProfile -Command "$ErrorActionPreference='Stop'; try { Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq 'Public' } | Set-NetConnectionProfile -NetworkCategory Private; '      OK' } catch { '      FAILED: ' + $_.Exception.Message }"
echo.

echo [3/3] Opening firewall ports 8080 and 8081...
powershell -NoProfile -Command "$ErrorActionPreference='Stop'; try { Remove-NetFirewallRule -DisplayName 'LAN Tank' -ErrorAction SilentlyContinue; New-NetFirewallRule -DisplayName 'LAN Tank' -Direction Inbound -Profile Any -Protocol TCP -LocalPort 8080,8081 -Action Allow | Out-Null; '      OK' } catch { '      FAILED: ' + $_.Exception.Message }"
echo.

echo ============================================================
echo   Verification:
echo ============================================================
powershell -NoProfile -Command "Get-NetConnectionProfile | ForEach-Object { '  ' + $_.InterfaceAlias + ' -> ' + $_.NetworkCategory }; $r = Get-NetFirewallRule -DisplayName 'LAN Tank' -ErrorAction SilentlyContinue; if ($r) { $p = $r | Get-NetFirewallPortFilter; '  firewall: ' + $r.Action + ' TCP ' + $p.LocalPort + ' (' + $r.Enabled + ')' } else { '  firewall: RULE MISSING' }"
echo.
echo Done. You can close this window and start the game.
echo.
pause
endlocal
