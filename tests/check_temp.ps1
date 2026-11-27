# Quick check (no VM, no SDP, no key): TEMP and TMP for mkqnximage. Its mkifs step cannot use a TEMP or TMP
# folder whose path has a space or a non-ASCII letter ("Failed to create ifs boot image"), and the default TEMP
# is under the user's folder. houseguest setup runs the SDP's commands through Invoke-HgInSdp (host\common.ps1),
# which then points TEMP, TMP and TMPDIR to a plain folder: the short name of TEMP if that is plain, else out\tmp
# in the repository, else local\houseguest\tmp in the VM image folder. A stand-in SDP folder (a qnxsdp-env.bat
# that sets TMPDIR to %TMP%, as the real one does) and the folders below are made in one folder with a plain
# path (a TEMP or repository folder that does not exist rules that place out, whatever short names this PC
# makes). That folder must be plain itself, or the "plain" stand-ins are not: tests\work\temp-check in this
# clone, else the same under the short name of tests\work, else houseguest-temp-check in TEMP or TMP (or under
# their short name), else local\houseguest\temp-check in the VM folder (-Image, or the one in the settings).
# Also checks that houseguest test gives its scripts a plain TEMP, where Add-Type compiles (Use-HgPlainTemp).
# Prints eight PASS or FAIL lines, or one FAIL line when there is no such folder; exit status 0 only if all
# passed. run_break.ps1 runs this script too (with -Image from the user's settings), so its lines count there.
# SPDX-License-Identifier: MIT
param([string]$Image = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")     # Test-HgOddPath and Get-HgPlainPath; the settings name the VM folder
if (-not $Image -and $HgSettings.image) { $Image = "$($HgSettings.image)" }
$work = Join-Path $PSScriptRoot "work"
New-Item -ItemType Directory -Force $work | Out-Null
$places = New-Object System.Collections.Generic.List[object]
$places.Add(@($work, "temp-check"))
foreach ($t in @($env:TEMP, $env:TMP)) { if ($t) { $places.Add(@($t, "houseguest-temp-check")) } }
if ($Image) { $places.Add(@($Image, "local\houseguest\temp-check")) }
$base = $null
foreach ($p in $places) {
    if (-not (Test-Path -LiteralPath $p[0] -PathType Container)) { continue }
    $b = Get-HgPlainPath $p[0]     # the folder itself if plain, else its short name if that is plain, else $null
    if ($b) { $base = Join-Path $b $p[1]; break }
}
if (-not $base) {
    "FAIL check_temp needs a folder with a plain path (no space, ASCII letters only) and found none: neither this clone's tests\work, TEMP, TMP nor the VM folder has one or a plain short name. Clone Houseguest to a plain path such as C:\qnx\houseguest"
    exit 1
}
$inWork = ($base -eq (Join-Path $work "temp-check"))
if (-not $inWork) { "INFO check_temp works in $base (the path of this clone has a space or a non-ASCII letter)" }
if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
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
function Invoke-Sdp([string]$sdpArg, [string]$temp, [string]$tmpdir, [string]$repoArg, [string]$imageArg = "", [string]$homeArg = "") {
    if (-not $homeArg) { $homeArg = Join-Path $base "home" }
    # (no progress records: with its error output redirected, powershell.exe writes them there as CLIXML)
    $child = @'
$ProgressPreference = 'SilentlyContinue'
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
    $psi.EnvironmentVariables["HOUSEGUEST_HOME"] = $homeArg       # (setup writes its run-in-sdp.bat there)
    $psi.EnvironmentVariables["HGC_COMMON"] = Join-Path $root "host\common.ps1"
    $psi.EnvironmentVariables["HGC_SDP"] = $sdpArg
    $psi.EnvironmentVariables["HGC_DIR"] = $base
    $psi.EnvironmentVariables["HGC_REPO"] = $repoArg
    if ($imageArg) { $psi.EnvironmentVariables["HGC_IMAGE"] = $imageArg } else { $psi.EnvironmentVariables.Remove("HGC_IMAGE") }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    # error output: plain lines as they are; of the CLIXML that powershell.exe writes there, only the error text
    $err = @()
    foreach ($l in @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) {
        if ($l -match '^#< CLIXML') { continue }
        if ($l -match '^<Objs') {
            foreach ($m in [regex]::Matches($l, '<S S="Error">(.*?)</S>')) { $err += ($m.Groups[1].Value -replace '_x000D_|_x000A_', ' ').Trim() }
            continue
        }
        $err += $l
    }
    $seen = @{}
    foreach ($l in $out) { if ($l -match '^HGT (TEMP|TMP|TMPDIR)=(.*)$') { $seen[$Matches[1]] = $Matches[2].Trim() } }
    [pscustomobject]@{ Out = $out; Seen = $seen; Note = [bool]($out -match '^note: TEMP, TMP or TMPDIR has'); Ran = ($out -contains 'rc=0')
                       Text = ((@($out) + @($err | Where-Object { $_ -ne "" })) -join ' | ') }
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

# 2b. TEMP and the settings folder with an accented letter (as under a user name like "Jose" with an acute e,
#     a letter that the Japanese code page does not have): the same, and setup's batch file in that settings
#     folder runs
$acTemp = Join-Path $base ("caf" + [char]0xE9)
$acHome = Join-Path $base ("home-caf" + [char]0xE9)
New-Item -ItemType Directory -Force $acTemp, $acHome | Out-Null
$want = Get-Want $acTemp
$r = Invoke-Sdp $sdp $acTemp $null $repo "" $acHome
if ((Test-AllAre $r $want) -and $r.Note -and (Test-Path -LiteralPath $want -PathType Container) -and (Test-Path -LiteralPath (Join-Path $acHome "run-in-sdp.bat"))) {
    "PASS setup points TEMP, TMP and TMPDIR to a plain folder when TEMP has an accented letter, also from a settings folder with one"
} else { "FAIL TEMP with an accented letter: wanted $want for all three, got $($r.Text)"; $fails++ }
"INFO accented TEMP: the SDP saw $($r.Seen['TEMP'])"

# 2c. houseguest test with that TEMP: Use-HgPlainTemp gives the test scripts a plain TEMP, where Add-Type works
#     (they compile helpers with it; its compiler could not write to a folder with that letter on a Japanese PC)
$child = @'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
. $env:HGC_COMMON
$note = Use-HgPlainTemp $env:HGC_REPO ""
if ($note) { "HGT note" }
"HGT TEMP=$env:TEMP"
try { Add-Type -TypeDefinition 'public static class HgTempProbe { public static int One() { return 1; } }' -ErrorAction Stop; "HGT compiled $([HgTempProbe]::One())" }
catch { "error: $(($_.Exception.Message -replace '\s+', ' ').Trim())" }
'@
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = "powershell.exe"
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
foreach ($k in "TMPDIR", "HG_TMP") { $psi.EnvironmentVariables.Remove($k) }
$psi.EnvironmentVariables["TEMP"] = $acTemp
$psi.EnvironmentVariables["TMP"] = $acTemp
$psi.EnvironmentVariables["HOUSEGUEST_HOME"] = Join-Path $base "home"
$psi.EnvironmentVariables["HGC_COMMON"] = Join-Path $root "host\common.ps1"
$psi.EnvironmentVariables["HGC_REPO"] = $repo
$p = [Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
$p.WaitForExit()
$out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
$want = Get-Want $acTemp
if (($out -contains "HGT note") -and ($out -contains "HGT TEMP=$want") -and ($out -contains "HGT compiled 1")) { "PASS houseguest test gives its scripts a plain TEMP when TEMP has an accented letter, and Add-Type compiles there" }
else { "FAIL houseguest test with an accented TEMP: wanted TEMP $want and Add-Type to compile, got $($out -join ' | ')"; $fails++ }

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
$imgDir = Join-Path $base "image"      # (a stand-in VM folder; not -Image, the user's)
New-Item -ItemType Directory -Force $imgDir | Out-Null
$want = Join-Path $imgDir "local\houseguest\tmp"
$r = Invoke-Sdp $sdp (Join-Path $jpTemp "missing") $null (Join-Path $jpTemp "missing-repo") $imgDir
if ((Test-AllAre $r $want) -and $r.Note -and (Test-Path -LiteralPath $want -PathType Container)) { "PASS when neither TEMP nor the Houseguest folder has a plain path, setup uses local\houseguest\tmp in the VM folder" }
else { "FAIL VM folder as the last place: wanted $want for all three, got $($r.Text)"; $fails++ }

# 6. No plain folder at all (TEMP, the repository and the VM folder are missing): stop before running anything, say how
$r = Invoke-Sdp $sdp (Join-Path $jpTemp "missing") $null (Join-Path $jpTemp "missing-repo") (Join-Path $jpTemp "missing-image")
if (-not $r.Ran -and $r.Seen.Count -eq 0 -and $r.Text -match 'error: TEMP or TMP \(' -and $r.Text -match 'set TEMP=C:\\qnxtmp and set TMP=C:\\qnxtmp') { "PASS with no plain folder for TEMP, setup stops before mkqnximage and says how to set TEMP and TMP" }
else { "FAIL no plain folder: $($r.Text)"; $fails++ }

# outside this clone's tests\work (in TEMP or the VM folder), leave nothing behind
if (-not $inWork) { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
if ($fails -gt 0) { exit 1 }
exit 0
