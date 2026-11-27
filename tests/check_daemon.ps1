# Quick checks of the houseguestd built from this folder, on the running VM (needs QNX_SDP and HOUSEGUEST_KEY).
# Builds, copies out\houseguestd to /tmp/hgd-check, runs it instead of the image's houseguestd and checks:
#   1. a clean stop (SIGTERM) leaves nothing on the host: 2 waits cancelled, 4 clients disconnected
#   2. houseguest status answers while a 20-second job runs (jobs run side by side)
#   3. after -Restarts restarts in a row, houseguest run still works
# Then starts the image's houseguestd again. One PASS or FAIL line each; exit status 0 only if all passed.
# run_break.ps1 has the same checks; this script is small enough to break on purpose (break_test.py).
param([int]$Restarts = 20, [string]$Only = "")      # -Only stop|status|restarts: one check
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")      # the user's settings first: they name the VM and the key
$userVm = $HgVm
Use-HgTestHome (Join-Path $PSScriptRoot "work\home-check")
. (Join-Path $root "host\common.ps1")
$why = Get-HgTestVmProblem $userVm
if ($why) { Write-Output "FAIL $why"; exit 1 }
$hg = Join-Path $root "host\houseguest.cmd"
$script:fails = 0
function Write-Check([bool]$ok, [string]$what, [string]$why) {
    if ($ok) { Write-Output "PASS $what" } else { Write-Output "FAIL $what ($why)"; $script:fails++ }
}
function Wait-RunReady { for ($i = 0; $i -lt 40; $i++) { if ((Get-HgProp "/Houseguest/RunReady") -eq "1") { return $true }; Start-Sleep -Milliseconds 500 }; return $false }
$restart = 'slay -f hgd-check > /dev/null 2>&1; slay -f houseguestd > /dev/null 2>&1; sleep 1; /tmp/hgd-check > /dev/null 2>&1; true'

$ErrorActionPreference = "Continue"
$null = cmd /c "`"$root\build.cmd`"" 2>&1
if ($LASTEXITCODE -ne 0) { Write-Output "FAIL build.cmd"; exit 1 }
try {
    Invoke-Qnx 'slay -f hgd-check > /dev/null 2>&1; slay -f houseguestd > /dev/null 2>&1; sleep 1; true' | Out-Null
    Send-QnxFile (Join-Path $root "out\houseguestd") /tmp/hgd-check
    Invoke-Qnx "chmod +x /tmp/hgd-check; $restart" | Out-Null
    $null = Wait-RunReady

    # 1. a clean stop, seen by the next start
    if (-not $Only -or $Only -eq 'stop') {
    Invoke-Qnx $restart | Out-Null
    $null = Wait-RunReady
    $t = @(Invoke-Qnx "grep '^previous run' /dev/houseguest") -join ' '
    Write-Check ($t -match 'stopped cleanly \(waits-cancelled=2 clients-disconnected=4\)') "a clean stop cancels both long waits and disconnects all 4 clients" $t
    }

    # 2. status during a long job
    if (-not $Only -or $Only -eq 'status') {
    $out = Join-Path $PSScriptRoot "work\check-job.out"
    $bg = Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"`"$hg`" run -- sleep 20`"" -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
    for ($i = 0; $i -lt 30; $i++) { if ((@(Invoke-Qnx "pidin arg | grep -c '[s]leep 20'")[-1]) -ge 1) { break }; Start-Sleep -Milliseconds 500 }
    $st = @(cmd /c "`"$hg`" status" 2>&1)
    $rc = $LASTEXITCODE
    $during = -not $bg.HasExited
    Write-Check ($rc -eq 0 -and $during -and (($st -join ' ') -match 'houseguestd ready')) "houseguest status answers while a 20-second job runs" "rc=$rc still running=$during $($st -join ' | ')"
    $null = $bg.WaitForExit(60000)
    }

    # 3. restarts in a row, then a run
    if (-not $Only -or $Only -eq 'restarts') {
    foreach ($i in 1..$Restarts) { Invoke-Qnx $restart | Out-Null }
    $null = Wait-RunReady
    $x = @(cmd /c "`"$hg`" run echo after-restarts" 2>&1)
    Write-Check ($x -contains 'after-restarts') "houseguest run works after $Restarts restarts in a row" ($x -join ' | ')
    }
} finally {
    Invoke-Qnx 'slay -f hgd-check > /dev/null 2>&1; sleep 1; /system/bin/houseguestd > /dev/null 2>&1; true' | Out-Null
}
if ($script:fails -gt 0) { exit 1 }
exit 0
