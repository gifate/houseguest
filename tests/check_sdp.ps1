# Quick check (VirtualBox installed; no VM, no SDP, no key): the QNX SDP in a window where qnxsdp-env.bat did
# not run. houseguest setup saves the SDP folder it built with; where qnxsdp-env.bat ran, that folder comes from
# QNX_TARGET (<SDP>/target/qnx). It also saves the key from HOUSEGUEST_KEY. houseguest doctor in a later window
# finds both in the settings and says how to get qcc; with no folder saved it still says FIX. setup runs through the stand-ins of
# tests\standin.ps1 (host\houseguest.ps1 and host\common.ps1 of this clone next to a build.cmd that builds
# nothing, a stand-in SDP folder and mkqnximage, and a VM name that VirtualBox does not have), in one folder
# with a plain path (as in check_temp.ps1: tests\work\sdp-check, else TEMP, TMP or the VM folder). doctor is
# this clone's. Prints three PASS or FAIL lines, or one FAIL line when there is no such folder or no
# VirtualBox; exit status 0 only if all passed. run_break.ps1 runs this script too (with -Image from the
# user's settings), so its lines count there.
# SPDX-License-Identifier: MIT
param([string]$Image = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")     # Get-HgPlainPath and Get-HgVmState; the settings name the VM folder
. (Join-Path $PSScriptRoot "standin.ps1")
if (-not $Image -and $HgSettings.image) { $Image = "$($HgSettings.image)" }
$base = Get-HgCheckBase "sdp-check" $Image
if (-not $base) { "FAIL check_sdp needs a folder with a plain path (no space, ASCII letters only) and found none: neither this clone's tests\work, TEMP, TMP nor the VM folder has one or a plain short name. Clone Houseguest to a plain path such as C:\qnx\houseguest"; exit 1 }
$why = Get-HgStandInProblem
if ($why) { "FAIL check_sdp runs houseguest setup with stand-ins and cannot here: $why"; exit 1 }
$inWork = ($base -eq (Join-Path $PSScriptRoot "work\sdp-check"))
if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
$sdp = Join-Path $base "sdp"
$cfg = Join-Path $base "home"
$repo = Join-Path $base "repo"
$vm = Join-Path $base "vm"
New-Item -ItemType Directory -Force $cfg | Out-Null
New-HgStandInSdp $sdp
New-HgStandInRepo $repo
New-HgStandInVm $vm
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
    $psi.EnvironmentVariables["HOUSEGUEST_VM"] = $HgNoVm
    foreach ($k in $set.Keys) { $psi.EnvironmentVariables[$k] = $set[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    [pscustomobject]@{ Rc = $p.ExitCode; Out = $out; Text = ((@($out) + @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) -join ' | ') }
}
function Get-SavedSdp {
    try { return "$(([IO.File]::ReadAllText((Join-Path $cfg 'settings.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).sdp)" } catch { return "(no settings: $($_.Exception.Message))" }
}
$hg = Join-Path $root "host\houseguest.ps1"

# 1. houseguest setup where qnxsdp-env.bat ran (it writes / in QNX_TARGET, and setup then does not call it
#    again) saves the SDP folder in the settings, and the key from HOUSEGUEST_KEY (a set line lasts only for
#    its window; the key is a stand-in file)
$key = Join-Path $base "key\hg_key"
New-Item -ItemType Directory -Force (Split-Path $key) | Out-Null
[IO.File]::WriteAllText($key, "stand-in key (tests\check_sdp.ps1)`n")
$fwd = ($sdp -replace '\\', '/')
$r = Invoke-HgStandIn $repo @("setup", $vm, "--yes") @{ QNX_TARGET = "$fwd/target/qnx"; QNX_HOST = "$fwd/host/win64/x86_64"; PATH = "$(Join-Path $sdp 'bin');$plainPath"; HOUSEGUEST_HOME = $cfg; HOUSEGUEST_KEY = $key }
$saved = Get-SavedSdp
$savedKey = ""
try { $savedKey = "$(([IO.File]::ReadAllText((Join-Path $cfg 'settings.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).key)" } catch { $savedKey = "(no settings)" }
if ($r.Rc -eq 0 -and $saved -eq $sdp -and $savedKey -eq $key) { "PASS houseguest setup in a window where qnxsdp-env.bat ran saves the SDP folder (from QNX_TARGET) and the key from HOUSEGUEST_KEY in the settings" }
else { "FAIL setup did not save the SDP folder from QNX_TARGET and the key: wanted $sdp and $key, saved '$saved' and '$savedKey', setup $($r.Text)"; $fails++ }

# 2. A new window with the settings that setup wrote (no HOUSEGUEST_KEY): doctor says ok for the SDP and the key,
#    and how to get qcc in this window
$r = Invoke-NewWindow "-File `"$hg`" doctor"
$ok = $r.Out -contains "ok    QNX SDP 8.0 ($sdp)"
$okKey = $r.Out -contains "ok    ssh key $key"
$note = @($r.Out | Where-Object { $_ -like "note  qcc is not on this window's PATH: run `"$sdp\qnxsdp-env.bat`"*" }).Count -eq 1
if ($ok -and $okKey -and $note -and -not ($r.Text -match 'FIX   QNX SDP')) { "PASS houseguest doctor in a new window finds the SDP folder and the key that setup saved and says how to get qcc there" }
else { "FAIL doctor in a new window with the SDP folder and key saved by setup ('$saved', '$savedKey'): ok=$ok key=$okKey note=$note $($r.Text)"; $fails++ }

# 3. The same window with no folder saved: doctor still names the problem
[IO.File]::WriteAllText((Join-Path $cfg "settings.json"), (@{ sdp = $null } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
$r = Invoke-NewWindow "-File `"$hg`" doctor"
if ($r.Rc -ne 0 -and ($r.Out -contains "FIX   QNX SDP 8.0 (not found) -> run qnxsdp-env.bat, or set QNX_SDP to the SDP folder")) { "PASS houseguest doctor in a new window with no SDP saved says FIX for the SDP" }
else { "FAIL doctor in a new window without the SDP: rc=$($r.Rc) $($r.Text)"; $fails++ }

# outside this clone's tests\work (in TEMP or the VM folder), leave nothing behind
if (-not $inWork) { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
if ($fails -gt 0) { exit 1 }
exit 0
