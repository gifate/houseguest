# Quick check (the VM running with houseguestd, the key, ssh): houseguest status and status --json say when
# houseguest run is off. houseguestd started with -R (docs\SETUP.md, "Turning off the run command") does not
# offer houseguest run, which then uses ssh; status used to print the same lines as without -R. Restarts
# houseguestd on the VM with -R and reads status and status --json; then restarts it without flags, as it
# starts at boot, and reads them again. With -R: the line "run         off (-R): houseguest run uses ssh" and
# "run": "off (-R)". Without: no run line and "run": "on". houseguestd is started without flags again also
# after a failure. Uses the caller's settings, as houseguest status does. Prints one PASS or FAIL line; exit
# status 0 only if it passed. run_break.ps1 runs this script too (with -Vm), so its line counts there.
# SPDX-License-Identifier: MIT
param([string]$Vm = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
if ($Vm) { $env:HOUSEGUEST_VM = $Vm }
. (Join-Path $root "host\common.ps1")
$offLine = "run         off (-R): houseguest run uses ssh"

$state = Get-HgVmState
if ($state -ne "running" -or -not (Get-HgIp)) { "FAIL check_status_run needs the VM '$HgVm' running with an address (houseguest up); it is $state"; exit 1 }

# houseguest.cmd with its input closed: exit status and stdout lines (UTF-8)
function Invoke-HgStatus([string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/d /c `"`"$(Join-Path $root 'host\houseguest.cmd')`" " + ($a -join ' ') + "`""
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(60000)) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000); return [pscustomobject]@{ Rc = $null; Out = @() } }
    $null = $e.Wait(5000)
    [pscustomobject]@{ Rc = $p.ExitCode; Out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
}
# status and status --json: the facts this check looks at
function Get-RunFacts {
    $t = Invoke-HgStatus @("status")
    $j = Invoke-HgStatus @("status", "--json")
    $obj = $null; try { $obj = ($j.Out -join "`n") | ConvertFrom-Json } catch { $obj = $null }
    $lines = @($t.Out | Where-Object { $_ -match '^run\s' })
    [pscustomobject]@{ Rc = $t.Rc; RunLines = $lines; JsonRc = $j.Rc; JsonRun = $(if ($obj) { "$($obj.run)" } else { "(no JSON)" }) }
}
# stop houseguestd and start /system/bin/houseguestd with $flags (by ssh, as houseguest restart does); $true
# once it is ready with a new pid and, without -R, offers houseguest run again
function Restart-Daemon([string]$flags) {
    $ErrorActionPreference = "Continue"     # (ssh's messages on stderr must not stop the script)
    $pid0 = Get-HgProp "/Houseguest/Pid"
    $null = @(Invoke-Qnx "slay -f houseguestd > /dev/null 2>&1; sleep 1; /system/bin/houseguestd $flags > /dev/null 2>&1; true" 2>$null)
    for ($i = 0; $i -lt 60; $i++) {
        $p = Get-HgProp "/Houseguest/Pid"
        if ($p -and $p -ne $pid0 -and (Get-HgProp "/Houseguest/Ready") -eq "1" -and ($flags -or (Get-HgProp "/Houseguest/RunReady") -eq "1")) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

$off = $null; $on = $null; $startedR = $false; $back = $false; $runReadyWithR = $null
try {
    $startedR = Restart-Daemon "-R"
    if ($startedR) {
        Start-Sleep -Seconds 2                     # (time in which a houseguestd without -R would have offered run)
        $runReadyWithR = Get-HgProp "/Houseguest/RunReady"
        $off = Get-RunFacts
    }
} finally {
    $back = Restart-Daemon ""
}
if ($back) { $on = Get-RunFacts }
$okOff = $startedR -and -not $runReadyWithR -and $off -and $off.Rc -eq 0 -and $off.RunLines.Count -eq 1 -and $off.RunLines[0] -eq $offLine -and $off.JsonRc -eq 0 -and $off.JsonRun -eq "off (-R)"
$okOn = $back -and $on -and $on.Rc -eq 0 -and $on.RunLines.Count -eq 0 -and $on.JsonRc -eq 0 -and $on.JsonRun -eq "on"
if ($okOff -and $okOn) {
    "PASS houseguest status and status --json say that run is off (-R) when houseguestd runs with -R, and nothing of the kind without it"
    exit 0
}
$offText = if ($off) { "rc=$($off.Rc) run lines='$($off.RunLines -join ' | ')' json rc=$($off.JsonRc) run='$($off.JsonRun)'" } else { "not read" }
$onText = if ($on) { "rc=$($on.Rc) run lines='$($on.RunLines -join ' | ')' json rc=$($on.JsonRc) run='$($on.JsonRun)'" } else { "not read" }
"FAIL status with run off: started with -R=$startedR RunReady with -R='$runReadyWithR'; with -R: $offText; back without flags=${back}: $onText"
exit 1
