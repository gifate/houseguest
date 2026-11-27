# Quick check (no VM, no SDP, no key): TEMP and TMP for mkqnximage. Its mkifs step cannot use a TEMP or TMP
# folder whose path has a space or a non-ASCII letter ("Failed to create ifs boot image"), and the default TEMP
# is under the user's folder. houseguest setup runs the SDP's commands through Invoke-HgInSdp (host\common.ps1),
# which then points TEMP, TMP and TMPDIR to a plain folder: the short name of TEMP if that is plain, else out\tmp
# in the repository, else local\houseguest\tmp in the VM image folder. A stand-in SDP folder (a qnxsdp-env.bat
# that sets TMPDIR to %TMP%, as the real one does) and the folders below are made under tests\work\temp-check
# (a TEMP or repository folder that does not exist rules that place out, whatever short names this PC makes).
# Prints six PASS or FAIL lines; exit status 0 only if all passed. run_break.ps1 runs this script too, so its
# lines count there.
# SPDX-License-Identifier: MIT
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$base = Join-Path $PSScriptRoot "work\temp-check"
if (Test-Path $base) { Remove-Item -Recurse -Force $base }
$jp = -join ([char[]](0x4E00, 0x6642))           # a folder name in Japanese letters
$sdp = Join-Path $base "sdp"
$repo = Join-Path $base "repo"                    # a stand-in repository folder with a plain path
$jpTemp = Join-Path $base $jp
$spTemp = Join-Path $base "with space"
$plain = Join-Path $base "plain"
New-Item -ItemType Directory -Force $sdp, $repo, $jpTemp, $spTemp, $plain, (Join-Path $base "home") | Out-Null
[IO.File]::WriteAllText((Join-Path $sdp "qnxsdp-env.bat"), "@echo off`r`nREM stand-in for the SDP's script (tests\check_temp.ps1)`r`nset TMPDIR=%TMP%`r`n")
$fails = 0

# The folder the code should pick for an odd TEMP, found here straight from Windows: TEMP's short name if it is
# plain (a short name can keep Japanese letters), else out\tmp in the repository
function Get-Want([string]$t) {
    $s = $null
    try { $s = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($t).ShortPath } catch { $s = $null }
    if ($s -and -not ($s -match ' ' -or $s -match '[^\x00-\x7F]')) { return $s }
    return (Join-Path $repo "out\tmp")
}

# Invoke-HgInSdp in a new powershell.exe with these TEMP, TMP and TMPDIR; the command in the SDP environment
# prints the three as the SDP's tools see them
function Invoke-Sdp([string]$sdpArg, [string]$temp, [string]$tmpdir, [string]$repoArg, [string]$imageArg = "") {
    $child = @'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. $env:HGC_COMMON
try { $rc = Invoke-HgInSdp $env:HGC_SDP $env:HGC_DIR 'echo HGT TEMP=%TEMP%& echo HGT TMP=%TMP%& echo HGT TMPDIR=%TMPDIR%' $env:HGC_REPO "$env:HGC_IMAGE"; "rc=$rc" }
catch { "error: $($_.Exception.Message)" }
'@
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in "QNX_SDP", "QNX_TARGET", "QNX_HOST", "QNX_BASE", "TMPDIR", "HG_TMP") { $psi.EnvironmentVariables.Remove($k) }
    $psi.EnvironmentVariables["TEMP"] = $temp
    $psi.EnvironmentVariables["TMP"] = $temp
    if ($tmpdir) { $psi.EnvironmentVariables["TMPDIR"] = $tmpdir }
    $psi.EnvironmentVariables["HOUSEGUEST_HOME"] = Join-Path $base "home"
    $psi.EnvironmentVariables["HGC_COMMON"] = Join-Path $root "host\common.ps1"
    $psi.EnvironmentVariables["HGC_SDP"] = $sdpArg
    $psi.EnvironmentVariables["HGC_DIR"] = $base
    $psi.EnvironmentVariables["HGC_REPO"] = $repoArg
    if ($imageArg) { $psi.EnvironmentVariables["HGC_IMAGE"] = $imageArg } else { $psi.EnvironmentVariables.Remove("HGC_IMAGE") }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    $seen = @{}
    foreach ($l in $out) { if ($l -match '^HGT (TEMP|TMP|TMPDIR)=(.*)$') { $seen[$Matches[1]] = $Matches[2].Trim() } }
    [pscustomobject]@{ Out = $out; Seen = $seen; Note = [bool]($out -match '^note: TEMP, TMP or TMPDIR has'); Ran = ($out -contains 'rc=0')
                       Text = ((@($out) + @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) -join ' | ') }
}
function Test-AllAre($r, [string]$want) {
    return $r.Ran -and $r.Seen["TEMP"] -eq $want -and $r.Seen["TMP"] -eq $want -and $r.Seen["TMPDIR"] -eq $want
}

# 1. TEMP with Japanese letters (as under a Japanese user name): the SDP's tools get a plain folder that exists
$want = Get-Want $jpTemp
$r = Invoke-Sdp $sdp $jpTemp $null $repo
if ((Test-AllAre $r $want) -and $r.Note -and (Test-Path -LiteralPath $want -PathType Container)) { "PASS setup points TEMP, TMP and TMPDIR to a plain folder when TEMP has Japanese letters, and says so" }
else { "FAIL Japanese TEMP: wanted $want for all three, got $($r.Text)"; $fails++ }
"INFO Japanese TEMP: the SDP saw $($r.Seen['TEMP'])"

# 2. TEMP with a space (as under a user name like "First Last"): the same
$want = Get-Want $spTemp
$r = Invoke-Sdp $sdp $spTemp $null $repo
if ((Test-AllAre $r $want) -and $r.Note) { "PASS setup points TEMP, TMP and TMPDIR to a plain folder when TEMP has a space" }
else { "FAIL TEMP with a space: wanted $want for all three, got $($r.Text)"; $fails++ }

# 3. In a window where qnxsdp-env.bat ran before TEMP and TMP were made plain, TMPDIR still holds the old TEMP
$r = Invoke-Sdp "env" $plain $jpTemp $repo
if (Test-AllAre $r $plain) { "PASS where qnxsdp-env.bat already ran, a TMPDIR left from an odd TEMP is pointed to the plain TMP" }
else { "FAIL TMPDIR left by qnxsdp-env.bat: wanted $plain for all three, got $($r.Text)"; $fails++ }

# 4. A plain TEMP is left as it is (TMPDIR from the stand-in qnxsdp-env.bat) and nothing is said
$repo4 = Join-Path $base "repo4"
New-Item -ItemType Directory -Force $repo4 | Out-Null
$r = Invoke-Sdp $sdp $plain $null $repo4
if ((Test-AllAre $r $plain) -and -not $r.Note -and -not (Test-Path -LiteralPath (Join-Path $repo4 "out"))) { "PASS a plain TEMP is left as it is, with no note" }
else { "FAIL plain TEMP: wanted $plain for all three and no note, got $($r.Text)"; $fails++ }

# 5. Neither TEMP nor the repository can be used (as when both are under a Japanese user name), but the VM
#    image folder has a plain path: local\houseguest\tmp there
$image = Join-Path $base "image"
New-Item -ItemType Directory -Force $image | Out-Null
$want = Join-Path $image "local\houseguest\tmp"
$r = Invoke-Sdp $sdp (Join-Path $jpTemp "missing") $null (Join-Path $jpTemp "missing-repo") $image
if ((Test-AllAre $r $want) -and $r.Note -and (Test-Path -LiteralPath $want -PathType Container)) { "PASS when neither TEMP nor the Houseguest folder has a plain path, setup uses local\houseguest\tmp in the VM folder" }
else { "FAIL VM folder as the last place: wanted $want for all three, got $($r.Text)"; $fails++ }

# 6. No plain folder at all (TEMP, the repository and the VM folder are missing): stop before running anything, say how
$r = Invoke-Sdp $sdp (Join-Path $jpTemp "missing") $null (Join-Path $jpTemp "missing-repo") (Join-Path $jpTemp "missing-image")
if (-not $r.Ran -and $r.Seen.Count -eq 0 -and $r.Text -match 'error: TEMP or TMP \(' -and $r.Text -match 'set TEMP=C:\\qnxtmp and set TMP=C:\\qnxtmp') { "PASS with no plain folder for TEMP, setup stops before mkqnximage and says how to set TEMP and TMP" }
else { "FAIL no plain folder: $($r.Text)"; $fails++ }

if ($fails -gt 0) { exit 1 }
exit 0
