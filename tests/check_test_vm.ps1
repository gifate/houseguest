# Quick check (starts no VM): the test scripts use the VM that the user's settings name, not the default name
# "qnxvm", and stop before they touch anything when that VM is not running or when -Vm names another VM.
# The settings here name VMs that do not exist, so nothing can be started or reset even if a check fails.
# Every VM's last state change is compared before and after. One PASS or FAIL line each; exit status 0 only
# if all passed. Needs VirtualBox, no SDP and no key.
$ErrorActionPreference = "Continue"
$root = Split-Path $PSScriptRoot -Parent
$userHome = Join-Path $PSScriptRoot "work\home-user"
New-Item -ItemType Directory -Force $userHome | Out-Null
$mine = "houseguest-check-users-vm"
$other = "houseguest-check-other-vm"
[IO.File]::WriteAllText((Join-Path $userHome "settings.json"), "{ `"vm`": `"$mine`", `"shares`": [] }", (New-Object Text.UTF8Encoding($false)))
Remove-Item Env:\HOUSEGUEST_VM -ErrorAction SilentlyContinue
$env:HOUSEGUEST_HOME = $userHome
. (Join-Path $root "host\common.ps1")
$script:fails = 0
function Write-Check([bool]$ok, [string]$what, [string]$why) {
    if ($ok) { Write-Output "PASS $what" } else { Write-Output "FAIL $what ($why)"; $script:fails++ }
}
function Get-StateTimes {
    $t = @{}
    foreach ($l in @(& $HgVBox list vms)) {
        if ($l -match '^"(.+)" \{') {
            $n = $Matches[1]
            foreach ($i in @(& $HgVBox showvminfo $n --machinereadable)) { if ($i -match '^VMStateChangeTime="(.*)"$') { $t[$n] = $Matches[1] } }
        }
    }
    return $t
}
# a test script with a time limit: exit status and output
function Invoke-TestScript([string]$name, [string[]]$a, [int]$seconds) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\$name`" " + ($a -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit($seconds * 1000)
    if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $text = "$(if ($o.IsCompleted) { $o.Result }) $(if ($e.IsCompleted) { $e.Result })" -replace '\s+', ' '
    [pscustomobject]@{ Done = $done; Rc = $(if ($done) { $p.ExitCode } else { $null }); Text = $text.Trim() }
}

$before = Get-StateTimes
$r = Invoke-TestScript "run_break.ps1" @() 60
Write-Check ($r.Done -and $r.Rc -eq 1 -and $r.Text -match "FAIL VirtualBox has no VM named '$mine'; nothing was run") "run_break.ps1 uses the VM from the user's settings, not the default name, and stops when it is not there" "done=$($r.Done) rc=$($r.Rc) $($r.Text)"
$r = Invoke-TestScript "run_break.ps1" @("-Vm", $other) 60
Write-Check ($r.Done -and $r.Rc -eq 1 -and $r.Text -match "FAIL the tests would use the VM '$other', but the settings name '$mine'") "run_break.ps1 -Vm with a VM other than the user's stops before it touches anything" "done=$($r.Done) rc=$($r.Rc) $($r.Text)"
$r = Invoke-TestScript "run_rw.ps1" @("-Vm", $other) 60
Write-Check ($r.Done -and $r.Rc -eq 1 -and $r.Text -match "FAIL the tests would use the VM '$other', but the settings name '$mine'") "run_rw.ps1 -Vm with a VM other than the user's stops before it touches anything" "done=$($r.Done) rc=$($r.Rc) $($r.Text)"
$r = Invoke-TestScript "check_ctrlc.ps1" @() 60
Write-Check ($r.Done -and $r.Rc -eq 1 -and $r.Text -match "FAIL VirtualBox has no VM named '$mine'") "check_ctrlc.ps1 uses the VM from the user's settings" "done=$($r.Done) rc=$($r.Rc) $($r.Text)"
$after = Get-StateTimes
$moved = @($after.Keys | Where-Object { $before[$_] -ne $after[$_] })
Write-Check ($moved.Count -eq 0 -and $after.Count -eq $before.Count) "no VM changed state during these checks" "changed: $($moved -join ', ')"
if ($script:fails -gt 0) { exit 1 }
exit 0
