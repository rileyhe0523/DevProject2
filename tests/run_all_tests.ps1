# Run all tests: deterministic sim, map sanity, real multi-process LAN matches,
# disconnect tolerance, phone-link server, and phone end-to-end.
#
# Usage (from the project root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_all_tests.ps1
# Optional: set $env:GODOT_BIN to your Godot 4 console executable.
#
# NOTE: This file is intentionally ASCII-only. PowerShell 5.1 reads .ps1 in the
# system ANSI codepage, so non-ASCII comments get mangled and can swallow the
# following line, producing bogus parse errors.

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$godot = $env:GODOT_BIN
if (-not $godot) { $godot = 'D:\Godot\Godot_v4.7.2-stable_win64_console.exe' }

$results = @()

function Run-Scenario {
    param(
        [string]$Name,
        [int]$Port,
        [int]$Ticks,
        [int]$Players,
        [bool]$DropLast = $false,
        [string]$Entry = 'res://tests/net_test_main.gd'
    )
    Write-Host ""
    Write-Host "=== $Name (port $Port, ticks $Ticks, players $Players) ===" -ForegroundColor Cyan
    Get-ChildItem "$root\tests\$Name-*.log" -ErrorAction SilentlyContinue | Remove-Item -Force

    $procs = @()
    $roles = @('host')
    for ($i = 1; $i -lt $Players; $i++) { $roles += 'client' }
    if ($DropLast) { $roles[$roles.Count - 1] = 'quitter' }

    for ($i = 0; $i -lt $roles.Count; $i++) {
        $role = $roles[$i]
        $procs += Start-Process -FilePath $godot -PassThru -WorkingDirectory $root `
            -ArgumentList @('--headless', '--path', $root, '--script', $Entry, '--',
                            $role, "$Port", "$Ticks", "$Players") `
            -RedirectStandardOutput "$root\tests\$Name-$i-$role.log" `
            -RedirectStandardError "$root\tests\$Name-$i-$role.err"
        Start-Sleep -Milliseconds 900
    }
    foreach ($p in $procs) { $null = $p.WaitForExit(180000) }

    $hashes = @{}
    foreach ($log in Get-ChildItem "$root\tests\$Name-*.log") {
        if ($log.Name -like '*quitter*') { continue }
        $line = Get-Content $log.FullName | Select-String '^RESULT' | Select-Object -Last 1
        if ($line -and $line.Line -match 'tick=(\d+) hash=(\d+)') {
            $hashes[$log.BaseName] = "$($matches[2])@$($matches[1])"
        } else {
            $hashes[$log.BaseName] = 'NO-RESULT'
        }
    }
    $hashes.GetEnumerator() | Sort-Object Name | ForEach-Object {
        Write-Host ("  {0,-34} {1}" -f $_.Key, $_.Value)
    }

    $vals = @($hashes.Values | Where-Object { $_ -ne 'NO-RESULT' })
    $uniq = @($vals | Select-Object -Unique)
    $ok = ($vals.Count -ge 2) -and ($uniq.Count -eq 1)
    if ($ok) { Write-Host "  -> PASS" -ForegroundColor Green }
    else { Write-Host "  -> FAILED" -ForegroundColor Red }

    $detail = ($hashes.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
    $script:results += [pscustomobject]@{ Name = $Name; Pass = $ok; Detail = $detail }
    return $ok
}

# Multi-process scenarios occasionally fail because the previous scenario's
# processes have not fully released their ports/file handles yet. Retrying once
# separates infrastructure flakiness from a genuine desync (a real desync fails
# again deterministically).
function Run-ScenarioRetry {
    param(
        [string]$Name, [int]$Port, [int]$Ticks, [int]$Players,
        [bool]$DropLast = $false, [string]$Entry = 'res://tests/net_test_main.gd'
    )
    $ok = Run-Scenario -Name $Name -Port $Port -Ticks $Ticks -Players $Players -DropLast $DropLast -Entry $Entry
    if ($ok) { return }

    Write-Host "  retrying once (port/file-handle contention is a known flake)..." -ForegroundColor Yellow
    Start-Sleep -Milliseconds 1500
    $retry = Run-Scenario -Name "$Name-retry" -Port ($Port + 100) -Ticks $Ticks -Players $Players -DropLast $DropLast -Entry $Entry

    $detail = 'failed twice'
    if ($retry) { $detail = 'passed on retry' }
    # Drop both the original entry and the retry's own entry, then record one result.
    $script:results = @($script:results | Where-Object { $_.Name -ne $Name -and $_.Name -ne "$Name-retry" })
    $script:results += [pscustomobject]@{ Name = $Name; Pass = $retry; Detail = $detail }
}

Write-Host '=== 1/9 sim determinism ===' -ForegroundColor Yellow
$simOut = & $godot --headless --path $root --script res://tests/test_sim.gd 2>&1
$simOut | Select-String 'PASSED|FAIL'
$simOk = [bool]($simOut | Select-String 'ALL TESTS PASSED')
$results += [pscustomobject]@{ Name = 'sim-determinism'; Pass = $simOk; Detail = '' }

Write-Host ''
Write-Host '=== 2/9 map sanity (200 seeds) ===' -ForegroundColor Yellow
$mapOut = & $godot --headless --path $root --script res://tests/test_maps.gd 2>&1
$mapOut | Select-String 'ALL MAPS OK|FAILURES'
$mapOk = [bool]($mapOut | Select-String 'ALL MAPS OK')
$results += [pscustomobject]@{ Name = 'map-sanity'; Pass = $mapOk; Detail = '' }

Run-ScenarioRetry -Name 'lan-2p'   -Port 9201 -Ticks 900  -Players 2
Run-ScenarioRetry -Name 'lan-4p'   -Port 9202 -Ticks 900  -Players 4
Run-ScenarioRetry -Name 'lan-drop' -Port 9203 -Ticks 900  -Players 3 -DropLast $true
Run-ScenarioRetry -Name 'live-2p'  -Port 9210 -Ticks 1500 -Players 2 -Entry 'res://tests/live_main.gd'
Run-ScenarioRetry -Name 'live-3p'  -Port 9211 -Ticks 1500 -Players 3 -Entry 'res://tests/live_main.gd'

Write-Host ''
Write-Host '=== 8/9 phone link (HTTP + WebSocket, no device needed) ===' -ForegroundColor Yellow
$phoneOut = & $godot --headless --path $root --script res://tests/phone_test_main.gd 2>&1
$phoneOut | Select-String 'ALL PHONE TESTS PASSED|FAILURES|FAIL:'
$phoneOk = [bool]($phoneOut | Select-String 'ALL PHONE TESTS PASSED')
$results += [pscustomobject]@{ Name = 'phone-link'; Pass = $phoneOk; Detail = '' }

Write-Host ''
Write-Host '=== 9/9 phone end-to-end (real Main.tscn + simulated phone) ===' -ForegroundColor Yellow
$e2eOut = & $godot --headless --path $root --script res://tests/phone_e2e_main.gd 2>&1
$e2eOut | Select-String 'PHONE E2E PASSED|FAIL|moved'
$e2eOk = [bool]($e2eOut | Select-String 'PHONE E2E PASSED')
$results += [pscustomobject]@{ Name = 'phone-e2e'; Pass = $e2eOk; Detail = '' }

Write-Host ''
Write-Host '=== 10/11 QR generator + independent decoders ===' -ForegroundColor Yellow
$qrOut = & $godot --headless --path $root --script res://tests/test_qr.gd 2>&1
$qrOut | Select-String 'QR_TESTS_OK|FAIL'
$qrOk = [bool]($qrOut | Select-String 'QR_TESTS_OK')

# Reed-Solomon cross-check (independent GF(256) implementation in Python)
$rsOk = $false
$rsOut = & python "$root\tests\rs_reference.py" 2>&1
$rsOut | Select-String 'RS_ALL_OK|FAIL'
$rsOk = [bool]($rsOut | Select-String 'RS_ALL_OK')

# Full decode round-trip of every generated matrix (independent decoder)
$decOk = $false
$decOut = & python "$root\tests\qr_decode_reference.py" 2>&1
$decOut | Select-String 'QR_DECODE_OK|FAIL'
$decOk = [bool]($decOut | Select-String 'QR_DECODE_OK')

# STRICT decode: mirrors a real scanner (format word -> mask, no brute force).
# This is the check that catches a wrong format word, which phones cannot read
# but a brute-force decoder silently tolerates.
$strictOk = $false
$strictOut = & python "$root\tests\qr_strict_decode.py" 2>&1
$strictOut | Select-String 'STRICT_DECODE_OK|FAIL'
$strictOk = [bool]($strictOut | Select-String 'STRICT_DECODE_OK')

$results += [pscustomobject]@{ Name = 'qr-generator'; Pass = $qrOk; Detail = '' }
$results += [pscustomobject]@{ Name = 'qr-reed-solomon'; Pass = $rsOk; Detail = 'independent GF(256)' }
$results += [pscustomobject]@{ Name = 'qr-decode-roundtrip'; Pass = $decOk; Detail = 'independent decoder' }
$results += [pscustomobject]@{ Name = 'qr-strict-decode'; Pass = $strictOk; Detail = 'scanner-faithful' }

Write-Host ''
Write-Host '=== 11/11 QR rendered pixels (decode from a real screenshot) ===' -ForegroundColor Yellow
$shotOut = & $godot --path $root --script res://tests/qr_screenshot_main.gd -- "$root/shots" 2>&1
$shotOut | Select-String 'exported|url =|FAIL'
$shotOk = $false
if (Test-Path "$root\shots\05_qr_crop.pgm") {
    $scrOut = & python "$root\tests\qr_screenshot_decode.py" 2>&1
    $scrOut | Select-String 'DECODED from rendered|QR_SCREENSHOT_OK|FAIL'
    $shotOk = [bool]($scrOut | Select-String 'QR_SCREENSHOT_OK')
} else {
    Write-Host '  (skipped: no rendered crop produced)' -ForegroundColor Yellow
}
$results += [pscustomobject]@{ Name = 'qr-rendered-pixels'; Pass = $shotOk; Detail = '' }

Write-Host ""
Write-Host "================ SUMMARY ================" -ForegroundColor Yellow
$results | Format-Table Name, Pass -AutoSize
$failed = @($results | Where-Object { -not $_.Pass })
if ($failed.Count -gt 0) {
    Write-Host "$($failed.Count) scenario(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL SCENARIOS PASSED' -ForegroundColor Green
exit 0
