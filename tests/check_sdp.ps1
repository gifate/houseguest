# Quick check (no VM, no SDP, no key): the QNX SDP in a window where qnxsdp-env.bat did not run.
# houseguest setup saves the SDP folder it built with; where qnxsdp-env.bat ran, that folder comes from
# QNX_TARGET (<SDP>/target/qnx). houseguest doctor in a later window finds the folder in the settings and
# says how to get qcc; with no folder saved it still says FIX. A stand-in SDP folder (only qnxsdp-env.bat)
# is made under tests\work. Prints three PASS or FAIL lines; exit status 0 only if all passed.
# run_break.ps1 runs this script too, so its lines count there.
# SPDX-License-Identifier: MIT
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$base = Join-Path $PSScriptRoot "work\sdp-check"
$sdp = Join-Path $base "sdp"
$cfg = Join-Path $base "home"
if (Test-Path $base) { Remove-Item -Recurse -Force $base }
New-Item -ItemType Directory -Force (Join-Path $sdp "target\qnx"), $cfg | Out-Null
[IO.File]::WriteAllText((Join-Path $sdp "qnxsdp-env.bat"), "@echo off`r`nREM stand-in for the SDP's script (tests\check_sdp.ps1)`r`n")
$fails = 0

# The PATH of a new window: without the folders that hold qcc (qnxsdp-env.bat put them there)
$plainPath = (@($env:PATH -split ';' | Where-Object {
    $dir = $_
    $dir -and -not (@("qcc.exe", "qcc.bat", "qcc.cmd") | Where-Object { Test-Path -LiteralPath (Join-Path $dir $_) })
}) -join ';')

# powershell.exe with these arguments in a new window's environment: no SDP variables, the check's own
# settings folder and a VM name that does not exist (doctor only reads VirtualBox's list)
function Invoke-NewWindow([string]$arguments, [hashtable]$set = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass $arguments"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in "QNX_SDP", "QNX_TARGET", "QNX_HOST", "QNX_BASE", "HOUSEGUEST_KEY", "HOUSEGUEST_IP") { $psi.EnvironmentVariables.Remove($k) }
    $psi.EnvironmentVariables["PATH"] = $plainPath
    $psi.EnvironmentVariables["HOUSEGUEST_HOME"] = $cfg
    $psi.EnvironmentVariables["HOUSEGUEST_VM"] = "houseguest-check-no-vm"
    foreach ($k in $set.Keys) { $psi.EnvironmentVariables[$k] = $set[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    [pscustomobject]@{ Rc = $p.ExitCode; Out = $out; Text = ((@($out) + @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) -join ' | ') }
}
function Set-SavedSdp($dir) {
    [IO.File]::WriteAllText((Join-Path $cfg "settings.json"), (@{ sdp = $dir } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
}
$common = Join-Path $root "host\common.ps1"
$hg = Join-Path $root "host\houseguest.ps1"

# 1. Where qnxsdp-env.bat ran (it writes / in QNX_TARGET), the SDP folder is found: setup saves this one
Set-SavedSdp $null
$fwd = ($sdp -replace '\\', '/')
$r = Invoke-NewWindow "-Command `". '$common'; Get-HgSdpDir`"" @{ QNX_TARGET = "$fwd/target/qnx"; QNX_HOST = "$fwd/host/win64/x86_64" }
if ($r.Rc -eq 0 -and @($r.Out)[-1] -eq $sdp) { "PASS the SDP folder that houseguest setup saves is found from QNX_TARGET, as qnxsdp-env.bat sets it" }
else { "FAIL SDP folder from QNX_TARGET: wanted $sdp, got rc=$($r.Rc) $($r.Text)"; $fails++ }

# 2. A new window with the folder saved: doctor says ok for the SDP and how to get qcc in this window
Set-SavedSdp $sdp
$r = Invoke-NewWindow "-File `"$hg`" doctor"
$ok = $r.Out -contains "ok    QNX SDP 8.0 ($sdp)"
$note = @($r.Out | Where-Object { $_ -like "note  qcc is not on this window's PATH: run `"$sdp\qnxsdp-env.bat`"*" }).Count -eq 1
if ($ok -and $note -and -not ($r.Text -match 'FIX   QNX SDP')) { "PASS houseguest doctor in a new window finds the SDP folder in the settings and says how to get qcc there" }
else { "FAIL doctor in a new window with the SDP folder saved: ok=$ok note=$note $($r.Text)"; $fails++ }

# 3. The same window with no folder saved: doctor still names the problem
Set-SavedSdp $null
$r = Invoke-NewWindow "-File `"$hg`" doctor"
if ($r.Rc -ne 0 -and ($r.Out -contains "FIX   QNX SDP 8.0 (not found) -> run qnxsdp-env.bat, or set QNX_SDP to the SDP folder")) { "PASS houseguest doctor in a new window with no SDP saved says FIX for the SDP" }
else { "FAIL doctor in a new window without the SDP: rc=$($r.Rc) $($r.Text)"; $fails++ }

if ($fails -gt 0) { exit 1 }
exit 0
