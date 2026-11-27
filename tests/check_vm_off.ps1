# Quick check (the VM off; no SDP, no network): houseguest run, sh and restart on a VM that is not running say
# so in one line, "the VM '<name>' is not running (houseguest up)", and exit with 3, as houseguest test does.
# They run in a folder that the settings share: VirtualBox drops the shares while the VM is off, so run used to
# say that the folder was not shared and that houseguestd had no address. The VM must still be off afterwards
# (its last state change is compared). Uses its own settings in tests\work\vm-off. Prints one PASS or FAIL line;
# exit status 0 only if it passed. run_break.ps1 runs this script too (with -Vm, right after houseguest down),
# so its line counts there.
# SPDX-License-Identifier: MIT
param([string]$Vm = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")       # the caller's settings first: they name the VM and the key
if (-not $Vm) { $Vm = $HgVm }
$base = Join-Path $PSScriptRoot "work\vm-off"
Use-HgTestHome (Join-Path $base "home") $Vm
. (Join-Path $root "host\common.ps1")       # again, now with this check's own settings
$share = Join-Path $base "share"
New-Item -ItemType Directory -Force $share | Out-Null
$HgSettings.vm = $HgVm
$HgSettings.shares = @([pscustomobject]@{ name = "hgoff"; path = $share; readonly = $false })
Save-HgSettings $HgSettings
$want = "houseguest: the VM '$HgVm' is not running (houseguest up)"

# the VM's state and the time of its last change
function Get-OffState {
    $ErrorActionPreference = "Continue"
    $s = ""; $t = ""
    foreach ($l in @(& $HgVBox showvminfo $HgVm --machinereadable 2>$null)) {
        if ($l -match '^VMState="(.*)"$') { $s = $Matches[1] }
        if ($l -match '^VMStateChangeTime="(.*)"$') { $t = $Matches[1] }
    }
    return "$s $t".Trim()
}
# houseguest.cmd in the shared folder, its input closed: exit status, stdout and stderr apart. Of the CLIXML
# that powershell.exe may write to a redirected stderr (progress records), only the error text is kept.
function Invoke-HgOff([string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c `"`"$(Join-Path $root 'host\houseguest.cmd')`" " + ($a -join ' ') + "`""
    $psi.WorkingDirectory = $share
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit(60000)
    if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $out = @(); $err = @()
    if ($o.IsCompleted) { $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
    if ($e.IsCompleted) {
        foreach ($l in @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) {
            if ($l -match '^#< CLIXML') { continue }
            if ($l -match '^<Objs') {
                foreach ($m in [regex]::Matches($l, '<S S="Error">(.*?)</S>')) { $err += ($m.Groups[1].Value -replace '_x000D_|_x000A_', ' ').Trim() }
                continue
            }
            $err += $l
        }
    }
    $rc = if ($done) { $p.ExitCode } else { "none (stopped after 60 s)" }
    $ok = $done -and $p.ExitCode -eq 3 -and $out.Count -eq 0 -and $err.Count -eq 1 -and $err[0] -eq $want
    [pscustomobject]@{ Ok = $ok; Text = "$($a[0]): rc=$rc out='$($out -join ' | ')' err='$($err -join ' | ')'" }
}

$before = Get-OffState
if (-not $before) { "FAIL check_vm_off: VirtualBox has no VM named '$HgVm'"; exit 1 }
if ($before -like 'running *') { "FAIL check_vm_off needs the VM '$HgVm' off (houseguest down), but it is running"; exit 1 }
$results = @((Invoke-HgOff @("run", "echo", "houseguest-vm-off")), (Invoke-HgOff @("sh", "uname")), (Invoke-HgOff @("restart")))
$after = Get-OffState
if (@($results | Where-Object { -not $_.Ok }).Count -eq 0 -and $after -eq $before) {
    "PASS houseguest run, sh and restart on a VM that is off say in one line that it is not running (houseguest up) and exit 3; the VM stays off"
    exit 0
}
"FAIL a VM that is off: $(($results | ForEach-Object { $_.Text }) -join ' / ') / VM before '$before' after '$after'"
exit 1
