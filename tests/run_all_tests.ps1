# Run all tests: deterministic sim + real multi-process LAN matches + disconnect tolerance.
# Usage (from the project root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_all_tests.ps1
# Optional: set $env:GODOT_BIN to your Godot 4 console executable.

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
}

Write-Host '=== 1/6 sim determinism ===' -ForegroundColor Yellow
$simOut = & $godot --headless --path $root --script res://tests/test_sim.gd 2>&1
$simOut | Select-String 'PASSED|FAIL'
$simOk = [bool]($simOut | Select-String 'ALL TESTS PASSED')
$results += [pscustomobject]@{ Name = 'sim-determinism'; Pass = $simOk; Detail = '' }

Write-Host ''
Write-Host '=== 2/6 map sanity (200 seeds) ===' -ForegroundColor Yellow
$mapOut = & $godot --headless --path $root --script res://tests/test_maps.gd 2>&1
$mapOut | Select-String 'ALL MAPS OK|FAILURES'
$mapOk = [bool]($mapOut | Select-String 'ALL MAPS OK')
$results += [pscustomobject]@{ Name = 'map-sanity'; Pass = $mapOk; Detail = '' }

Run-Scenario -Name 'lan-2p'   -Port 9201 -Ticks 900  -Players 2
Run-Scenario -Name 'lan-4p'   -Port 9202 -Ticks 900  -Players 4
Run-Scenario -Name 'lan-drop' -Port 9203 -Ticks 900  -Players 3 -DropLast $true
Run-Scenario -Name 'live-2p'  -Port 9210 -Ticks 1500 -Players 2 -Entry 'res://tests/live_main.gd'
Run-Scenario -Name 'live-3p'  -Port 9211 -Ticks 1500 -Players 3 -Entry 'res://tests/live_main.gd'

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
