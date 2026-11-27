# Quick check (VirtualBox installed; no VM, no SDP, no key): TEMP and TMP for mkqnximage and for the test
# scripts. mkqnximage's mkifs step cannot use a TEMP or TMP folder whose path has a space or a non-ASCII letter
# ("Failed to create ifs boot image"), and on a Japanese PC Add-Type cannot compile in a TEMP with an accented
# letter; the default TEMP is under the user's folder. houseguest setup then points TEMP, TMP and TMPDIR of the
# build and of mkqnximage to a plain folder: the short name of TEMP if that is plain, else out\tmp in the
# Houseguest folder, else local\houseguest\tmp in the VM image folder; houseguest test does the same for its
# scripts (lines 2c and 5b reach its second and its last place). setup runs mkqnximage in the short name of a
# VM folder with a space (4b). Every line runs houseguest setup <VM folder> --yes or houseguest test --yes itself, through the
# stand-ins of tests\standin.ps1: host\houseguest.ps1 and host\common.ps1 of this clone in a stand-in
# repository with a build.cmd that builds nothing, a stand-in SDP (its qnxsdp-env.bat sets TMPDIR to %TMP%, as
# the real one does) and mkqnximage, and a VM name that VirtualBox does not have. The stand-ins print what TEMP,
# TMP and TMPDIR they got. They are made in one folder with a plain path (tests\work\temp-check in this clone,
# else the same under the short name of tests\work, else houseguest-temp-check in TEMP or TMP (or under their
# short name), else local\houseguest\temp-check in the VM folder: -Image, or the one in the settings).
# Prints ten PASS or FAIL lines, or one FAIL line when there is no such folder or no VirtualBox; exit status 0
# only if all passed. run_break.ps1 runs this script too (with -Image from the user's settings), so its lines
# count there.
# SPDX-License-Identifier: MIT
param([string]$Image = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")     # Get-HgPlainPath and Get-HgVmState; the settings name the VM folder
. (Join-Path $PSScriptRoot "standin.ps1")
if (-not $Image -and $HgSettings.image) { $Image = "$($HgSettings.image)" }
$base = Get-HgCheckBase "temp-check" $Image
if (-not $base) {
    "FAIL check_temp needs a folder with a plain path (no space, ASCII letters only) and found none: neither this clone's tests\work, TEMP, TMP nor the VM folder has one or a plain short name. Clone Houseguest to a plain path such as C:\qnx\houseguest"
    exit 1
}
$why = Get-HgStandInProblem
if ($why) { "FAIL check_temp runs houseguest setup and test with stand-ins and cannot here: $why"; exit 1 }
$inWork = ($base -eq (Join-Path $PSScriptRoot "work\temp-check"))
if (-not $inWork) { "INFO check_temp works in $base (the path of this clone has a space or a non-ASCII letter)" }
if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
$jp = -join ([char[]](0x4E00, 0x6642))           # a folder name in Japanese letters
$ac = "caf" + [char]0xE9                          # one with an accented letter, short enough to get no short name
$sdp = Join-Path $base "sdp"
$repo = Join-Path $base "repo"                    # a stand-in Houseguest folder with a plain path
$vm = Join-Path $base "vm"                        # a stand-in VM folder with a plain path
$jpTemp = Join-Path $base $jp
$spTemp = Join-Path $base "with space"
$acTemp = Join-Path $base $ac
$acHome = Join-Path $base "home-$ac"
$plain = Join-Path $base "plain"
$home0 = Join-Path $base "home"
$missing = Join-Path $jpTemp "missing"            # a TEMP that does not exist (and has no plain path)
New-Item -ItemType Directory -Force $jpTemp, $spTemp, $acTemp, $acHome, $plain, $home0 | Out-Null
New-HgStandInSdp $sdp
New-HgStandInRepo $repo
New-HgStandInVm $vm
$fails = 0

# A folder's plain form, found here straight from Windows: the path if plain, else its short name if that is
# plain (a short name can keep Japanese and accented letters), else $null
function Get-PlainForm([string]$p) {
    if (-not ($p -match ' ' -or $p -match '[^\x00-\x7F]')) { return $p }
    $s = $null
    try { $s = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($p).ShortPath } catch { $s = $null }
    if ($s -and -not ($s -match ' ' -or $s -match '[^\x00-\x7F]')) { return $s }
    return $null
}
# The folder setup and test should pick for TEMP $t: its plain form if it exists, else out\tmp in the plain form
# of the Houseguest folder, else local\houseguest\tmp in that of the VM folder; "" when there is none
function Get-Want([string]$t, [string]$repoDir, [string]$vmDir) {
    if (Test-Path -LiteralPath $t -PathType Container) { $s = Get-PlainForm $t; if ($s) { return $s } }
    $r = Get-PlainForm $repoDir; if ($r) { return (Join-Path $r "out\tmp") }
    $v = Get-PlainForm $vmDir; if ($v) { return (Join-Path $v "local\houseguest\tmp") }
    return ""
}
function Invoke-Setup([string]$repoDir, [string]$vmDir, [hashtable]$set) { return (Invoke-HgStandIn $repoDir @("setup", $vmDir, "--yes") $set) }
# Whether Add-Type compiles in a powershell.exe whose TEMP and TMP are $dir: "HGT compiled 1", else the error
function Test-AddTypeIn([string]$dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return "(no folder '$dir')" }
    $child = @'
$ProgressPreference = 'SilentlyContinue'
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
    $psi.EnvironmentVariables.Remove("TMPDIR")
    $psi.EnvironmentVariables["TEMP"] = $dir
    $psi.EnvironmentVariables["TMP"] = $dir
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return ((($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) -join ' | ')
}
# houseguest test --yes in the stand-in repository $repoDir: test stops with 3 for the VM that does not exist,
# after its note; whether that note names $want, and that stop
function Test-TestNoted($r, [string]$want) {
    $noted = $want -and @($r.Out | Where-Object { $_ -match ('^note: TEMP, TMP or TMPDIR has .* using ' + [regex]::Escape($want) + ' for all three here$') }).Count -eq 1
    $stopped = $r.Err -contains "houseguest: the VM '$HgNoVm' is not running (houseguest up)"
    return ($r.Rc -eq 3 -and $noted -and $stopped)
}
# setup ended well, and the build and mkqnximage (run with --build=s) both saw $want as TEMP, TMP and TMPDIR
function Test-SetupSaw($r, [string]$want) {
    if ($r.Rc -ne 0 -or -not $want -or $r.Seen["mkqnximage args"] -ne "--build=s") { return $false }
    foreach ($k in "build TEMP", "build TMP", "build TMPDIR", "mkqnximage TEMP", "mkqnximage TMP", "mkqnximage TMPDIR") { if ($r.Seen[$k] -ne $want) { return $false } }
    return $true
}

# 1. TEMP with Japanese letters (as under a Japanese user name): the build and mkqnximage get a plain folder
#    that exists, and setup says so once
$want = Get-Want $jpTemp $repo $vm
$r = Invoke-Setup $repo $vm @{ TEMP = $jpTemp; TMP = $jpTemp; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home0 }
if ((Test-SetupSaw $r $want) -and $r.Notes -eq 1 -and (Test-Path -LiteralPath $want -PathType Container)) { "PASS houseguest setup gives the build and mkqnximage a plain TEMP, TMP and TMPDIR when TEMP has Japanese letters, and says so" }
else { "FAIL setup with a Japanese TEMP: wanted $want for the build and mkqnximage, got $($r.Text)"; $fails++ }
"INFO Japanese TEMP: mkqnximage saw $($r.Seen['mkqnximage TEMP'])"

# 2. TEMP with a space (as under a user name like "First Last"): the same
$want = Get-Want $spTemp $repo $vm
$r = Invoke-Setup $repo $vm @{ TEMP = $spTemp; TMP = $spTemp; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home0 }
if ((Test-SetupSaw $r $want) -and $r.Notes -eq 1) { "PASS houseguest setup gives the build and mkqnximage a plain TEMP, TMP and TMPDIR when TEMP has a space" }
else { "FAIL setup with a TEMP with a space: wanted $want for the build and mkqnximage, got $($r.Text)"; $fails++ }

# 2b. TEMP and the settings folder with an accented letter (as under a user name like "Jose" with an acute e,
#     a letter that the Japanese code page does not have): the same, and setup's batch file and its settings
#     in that folder work
$want = Get-Want $acTemp $repo $vm
$r = Invoke-Setup $repo $vm @{ TEMP = $acTemp; TMP = $acTemp; QNX_SDP = $sdp; HOUSEGUEST_HOME = $acHome }
$saved = $null
try { $saved = [IO.File]::ReadAllText((Join-Path $acHome "settings.json"), [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $saved = $null }
if ((Test-SetupSaw $r $want) -and $r.Notes -eq 1 -and (Test-Path -LiteralPath $want -PathType Container) -and (Test-Path -LiteralPath (Join-Path $acHome "run-in-sdp.bat")) -and $saved -and "$($saved.image)" -eq $vm) {
    "PASS houseguest setup gives the build and mkqnximage a plain TEMP, TMP and TMPDIR when TEMP has an accented letter, also from a settings folder with one"
} else { "FAIL setup with a TEMP with an accented letter: wanted $want for the build and mkqnximage and the settings in $acHome, got $($r.Text) / saved image '$(if ($saved) { $saved.image })'"; $fails++ }
"INFO accented TEMP: mkqnximage saw $($r.Seen['mkqnximage TEMP'])"

# 2c. houseguest test with that TEMP gives its scripts a plain one (they compile helpers with Add-Type, whose
#     compiler could not write to a folder with that letter on a Japanese PC). The VM does not exist, so test
#     stops with 3 after its note; Add-Type then compiles in the folder the note names
$want = Get-Want $acTemp $repo $vm
$r = Invoke-HgStandIn $repo @("test", "--yes") @{ TEMP = $acTemp; TMP = $acTemp; HOUSEGUEST_HOME = $home0 }
$compiled = Test-AddTypeIn $want
if ((Test-TestNoted $r $want) -and $compiled -eq "HGT compiled 1") { "PASS houseguest test gives its scripts a plain TEMP, TMP and TMPDIR when TEMP has an accented letter (its note comes before it looks for the VM), and Add-Type compiles there" }
else { "FAIL houseguest test with an accented TEMP: wanted the note with $want, exit 3 for the missing VM and Add-Type to compile there, got $($r.Text) / Add-Type: $compiled"; $fails++ }

# 3. In a window where qnxsdp-env.bat ran before TEMP and TMP were made plain, TMPDIR still holds the old TEMP:
#    setup (which then does not call qnxsdp-env.bat) points it to the plain TMP
$fwd = $sdp -replace '\\', '/'
$r = Invoke-Setup $repo $vm @{ TEMP = $plain; TMP = $plain; TMPDIR = $jpTemp; QNX_HOST = "$fwd/host/win64/x86_64"; QNX_TARGET = "$fwd/target/qnx"
                               PATH = "$(Join-Path $sdp 'bin');$env:PATH"; HOUSEGUEST_HOME = $home0 }
if ((Test-SetupSaw $r $plain) -and $r.Notes -eq 1) { "PASS where qnxsdp-env.bat already ran, houseguest setup points a TMPDIR left from an odd TEMP to the plain TMP" }
else { "FAIL TMPDIR left by qnxsdp-env.bat: wanted $plain for the build and mkqnximage, got $($r.Text)"; $fails++ }

# 4. A plain TEMP is left as it is (TMPDIR from the stand-in qnxsdp-env.bat), nothing is said, and no out\tmp
#    is made in the Houseguest folder
$repo4 = Join-Path $base "repo4"
New-HgStandInRepo $repo4
$r = Invoke-Setup $repo4 $vm @{ TEMP = $plain; TMP = $plain; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home0 }
if ((Test-SetupSaw $r $plain) -and $r.Notes -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $repo4 "out\tmp"))) { "PASS houseguest setup leaves a plain TEMP as it is, with no note" }
else { "FAIL setup with a plain TEMP: wanted $plain for the build and mkqnximage and no note, got $($r.Text)"; $fails++ }

# 4b. A VM folder with a space in its path (as under a user name like "First Last"): setup runs mkqnximage in
#     the folder's short name, which has no space (mkqnximage was not tried in a folder with a space), and
#     saves the folder itself in the settings
$vmSp = Join-Path $base "vm space"
New-HgStandInVm $vmSp
$spShort = Get-PlainForm $vmSp
$home4 = Join-Path $base "home4"
if (-not $spShort) { "FAIL check_temp needs a folder with a space that has a plain short name, and Windows made none for $vmSp"; $fails++ }
else {
    $r = Invoke-Setup $repo $vmSp @{ TEMP = $plain; TMP = $plain; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home4 }
    $saved = $null
    try { $saved = [IO.File]::ReadAllText((Join-Path $home4 "settings.json"), [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $saved = $null }
    if ((Test-SetupSaw $r $plain) -and $r.Seen["mkqnximage CD"] -eq $spShort -and $saved -and "$($saved.image)" -eq $vmSp) {
        "PASS houseguest setup runs mkqnximage in the short name of a VM folder with a space, and saves the folder itself"
    } else { "FAIL setup with a VM folder with a space: wanted mkqnximage to run in $spShort and $vmSp in the settings, got $($r.Text) / saved image '$(if ($saved) { $saved.image })'"; $fails++ }
}

# 5. Neither TEMP nor the Houseguest folder can be used (as when both are under a Japanese user name), but the
#    VM folder has a plain path: local\houseguest\tmp there. The stand-in Houseguest folder is in the folder with
#    the accented letter, for which Windows makes no short name (its name is short enough)
$repo5 = Join-Path $acTemp "repo"
$img5 = Join-Path $base "image"
$vm6 = Join-Path $acTemp "vm"
New-HgStandInRepo $repo5
New-HgStandInVm $img5
New-HgStandInVm $vm6
$odd = @(@($repo5, $vm6) | Where-Object { Get-PlainForm $_ })
if ($odd.Count -gt 0) {
    "FAIL check_temp needs folders without a plain path or short name, but Windows made a plain short name for $($odd -join ', ')"; $fails++
    "FAIL (the same) houseguest test with the VM folder as the last place"; $fails++
    "FAIL (the same) no plain folder at all"; $fails++
} else {
    $want = Join-Path $img5 "local\houseguest\tmp"
    $r = Invoke-Setup $repo5 $img5 @{ TEMP = $missing; TMP = $missing; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home0 }
    if ((Test-SetupSaw $r $want) -and $r.Notes -eq 1 -and (Test-Path -LiteralPath $want -PathType Container)) { "PASS when neither TEMP nor the Houseguest folder has a plain path, houseguest setup uses local\houseguest\tmp in the VM folder" }
    else { "FAIL VM folder as the last place: wanted $want for the build and mkqnximage, got $($r.Text)"; $fails++ }

    # 5b. houseguest test does the same for its scripts: TEMP with the accented letter (no short name), this
    #     Houseguest folder and the VM folder that the settings name (as setup saved it; one that setup did not
    #     use, so that the folder can only come from test)
    $img5b = Join-Path $base "image-test"
    $home5b = Join-Path $base "home5b"
    New-HgStandInVm $img5b
    New-Item -ItemType Directory -Force $home5b | Out-Null
    [IO.File]::WriteAllText((Join-Path $home5b "settings.json"), ([pscustomobject]@{ image = $img5b } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
    $want = Join-Path $img5b "local\houseguest\tmp"
    $r = Invoke-HgStandIn $repo5 @("test", "--yes") @{ TEMP = $acTemp; TMP = $acTemp; HOUSEGUEST_HOME = $home5b }
    $compiled = Test-AddTypeIn $want
    if ((Test-TestNoted $r $want) -and $compiled -eq "HGT compiled 1") { "PASS when neither TEMP nor the Houseguest folder has a plain path, houseguest test gives its scripts local\houseguest\tmp in the VM folder of the settings, and Add-Type compiles there" }
    else { "FAIL houseguest test with the VM folder as the last place: wanted the note with $want and exit 3 for the missing VM, got $($r.Text) / Add-Type: $compiled"; $fails++ }

    # 6. No plain folder at all (TEMP is missing; the Houseguest folder and the VM folder have no plain path):
    #    setup stops before it builds anything, says how, and leaves the VM folder as it was
    $r = Invoke-Setup $repo5 $vm6 @{ TEMP = $missing; TMP = $missing; QNX_SDP = $sdp; HOUSEGUEST_HOME = $home0 }
    $said = ($r.Err -join ' ')
    if ($r.Rc -eq 1 -and $r.Seen.Count -eq 0 -and $said -match 'houseguest: TEMP or TMP \(' -and $said -match 'set TEMP=C:\\qnxtmp and set TMP=C:\\qnxtmp' -and -not (Test-Path -LiteralPath (Join-Path $vm6 "local\houseguest"))) {
        "PASS with no plain folder for TEMP, houseguest setup stops before it builds anything and says how to set TEMP and TMP"
    } else { "FAIL no plain folder: $($r.Text)"; $fails++ }
}

# outside this clone's tests\work (in TEMP or the VM folder), leave nothing behind
if (-not $inWork) { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
if ($fails -gt 0) { exit 1 }
exit 0
