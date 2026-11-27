# Quick check (the VM running with houseguestd, the key): ssh as Houseguest runs it (Get-HgSshOpts in
# host\common.ps1). The first login with an empty known_hosts prints nothing on stderr (no "Permanently added
# ... to the list of known hosts" warning) and saves the VM's host key; a changed host key still stops ssh with
# its error. Uses its own known_hosts in tests\work\ssh-check. Then the same two steps with known_hosts in a
# folder with a space in its name (as under a user name like "First Last"; ssh splits that option at spaces),
# once as Houseguest passes it (the short name of the folder) and once in the form for a folder without a short
# name (an ssh config file given with -F); and once with known_hosts in a folder with an accented letter.
# Prints five PASS or FAIL lines; exit status 0 only if all passed.
# run_break.ps1 runs this script too (with -Vm), so its lines count there.
# SPDX-License-Identifier: MIT
param([string]$Vm = "")
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")       # the caller's settings first: they name the VM and the key
if (-not $Vm) { $Vm = $HgVm }
Use-HgTestHome (Join-Path $PSScriptRoot "work\ssh-check") $Vm
. (Join-Path $root "host\common.ps1")       # again, now with this check's own folder (and known_hosts)
New-Item -ItemType Directory -Force $HgState | Out-Null
$kh = Join-Path $HgState "known_hosts"
$alias = "houseguest-$HgVm"
$fails = 0

# ssh.exe with Houseguest's options (or $opts); stdout and stderr apart
function Invoke-Ssh([string]$cmd, [string[]]$opts = @()) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
    if ($opts.Count -eq 0) { $opts = @(Get-HgSshOpts) }
    $parts = @($opts) + @((Get-HgTarget), $cmd)
    $psi.Arguments = (($parts | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(30000)) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000); return [pscustomobject]@{ Rc = $null; Out = @(); Err = "timed out" } }
    [pscustomobject]@{ Rc = $p.ExitCode; Out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }); Err = $e.Result.Trim() }
}

# ssh's warnings span many lines: one line for a FAIL message (every other line would count as a result)
function Get-OneLine([string]$s) { return ($s -replace '\s*[\r\n]+\s*', ' ').Trim() }

$state = Get-HgVmState
if ($state -ne "running" -or -not (Get-HgIp)) {
    "FAIL first ssh login: the VM '$HgVm' is $state or has no address (houseguest up)"
    "FAIL changed host key: the VM '$HgVm' is $state or has no address (houseguest up)"
    exit 1
}

# 1. The first login (empty known_hosts): no warning on stderr, and the host key is saved for the next login
[IO.File]::WriteAllText($kh, "")
$r = Invoke-Ssh 'echo houseguest-ssh-ok'
$saved = [IO.File]::ReadAllText($kh) -match ("(?m)^" + [regex]::Escape($alias) + " ")
if ($r.Rc -eq 0 -and ($r.Out -contains 'houseguest-ssh-ok') -and $r.Err -eq "" -and $saved) { "PASS the first ssh login to the VM prints no known-hosts warning and saves the host key" }
else { "FAIL first ssh login: rc=$($r.Rc) saved=$saved stderr='$(Get-OneLine $r.Err)'"; $fails++ }

# 2. A changed host key (another ed25519 key under the same name) still stops ssh, with its error on stderr
$blob = [byte[]](0, 0, 0, 11) + [Text.Encoding]::ASCII.GetBytes("ssh-ed25519") + [byte[]](0, 0, 0, 32) + [byte[]](@(0x5A) * 32)
[IO.File]::WriteAllText($kh, "$alias ssh-ed25519 $([Convert]::ToBase64String($blob))`n")
$r = Invoke-Ssh 'echo houseguest-ssh-ok'
if ($r.Rc -ne 0 -and -not ($r.Out -contains 'houseguest-ssh-ok') -and $r.Err -match 'Host key verification failed') { "PASS a changed host key still stops ssh with its error" }
else { "FAIL changed host key: rc=$($r.Rc) out=$($r.Out -join ',') stderr='$(Get-OneLine $r.Err)'"; $fails++ }
[IO.File]::WriteAllText($kh, "")

# 3 and 4. known_hosts in a folder with a space: the first login saves the key in that file (not in one named
# after the part before the space) and a changed key still stops ssh
$spDir = Join-Path $PSScriptRoot "work\ssh-check\with space"
New-Item -ItemType Directory -Force $spDir | Out-Null
$spKh = Join-Path $spDir "known_hosts"
$stray = Join-Path $PSScriptRoot "work\ssh-check\with"
foreach ($form in "short name", "config file") {
    # the options Houseguest gives ssh when its settings folder is $spDir (and, for the second form, the
    # known_hosts part as it is made for a folder without a short name)
    $keepState = $HgState; $HgState = $spDir
    $o = @(Get-HgSshOpts)
    $HgState = $keepState
    if ($form -ne "short name") {
        $rest = @()
        for ($i = 0; $i -lt $o.Count; $i++) {
            if ($o[$i] -eq "-o" -and $i + 1 -lt $o.Count -and $o[$i + 1] -like 'UserKnownHostsFile=*') { $i++; continue }
            $rest += $o[$i]
        }
        $o = @(Get-HgKnownHostsArgs $spDir -NoShort) + $rest
    }
    $ukhf = @($o | Where-Object { $_ -like 'UserKnownHostsFile=*' })
    $cfgAt = [array]::IndexOf([string[]]$o, "-F")
    $cfgText = if ($cfgAt -ge 0) { [IO.File]::ReadAllText($o[$cfgAt + 1]) } else { "" }
    $optKh = if ($cfgAt -ge 0) { "-F with: " + (($cfgText -split "`n" | Where-Object { $_ -like 'UserKnownHostsFile *' }) -join '') } else { "$ukhf" }
    if (Test-Path -LiteralPath $stray) { Remove-Item -LiteralPath $stray -Force }
    [IO.File]::WriteAllText($spKh, "")
    $r1 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
    $saved = [IO.File]::ReadAllText($spKh) -match ("(?m)^" + [regex]::Escape($alias) + " ")
    [IO.File]::WriteAllText($spKh, "$alias ssh-ed25519 $([Convert]::ToBase64String($blob))`n")
    $r2 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
    $wantForm = if ($form -eq "short name") { $cfgAt -lt 0 -and $ukhf.Count -eq 1 -and $ukhf[0] -notmatch '\s' }
                else { $cfgAt -ge 0 -and $ukhf.Count -eq 0 -and $cfgText -match 'UserKnownHostsFile "[^"]+ [^"]+"' }
    if ($wantForm -and $r1.Rc -eq 0 -and $r1.Err -eq "" -and $saved -and -not (Test-Path -LiteralPath $stray) -and
        $r2.Rc -ne 0 -and $r2.Err -match 'Host key verification failed') { "PASS known_hosts in a folder with a space ($form): the first login saves the host key there and a changed key still stops ssh" }
    else { "FAIL known_hosts in a folder with a space ($form): option '$optKh', first rc=$($r1.Rc) saved=$saved stray=$(Test-Path -LiteralPath $stray) stderr='$(Get-OneLine $r1.Err)', changed rc=$($r2.Rc) stderr='$(Get-OneLine $r2.Err)'"; $fails++ }
    [IO.File]::WriteAllText($spKh, "")
}

# 5. known_hosts in a folder with an accented letter and no space (as under a user name like "Jose" with an
#    acute e, a letter that the Japanese code page does not have): Houseguest passes the path as it is; the
#    first login saves the host key in that file and a changed key still stops ssh. A conversion to that code
#    page would not fail: it gives "cafe" (best fit), so a folder of that name is there to catch a key saved in it
$acName = "caf" + [char]0xE9
$acDir = Join-Path $PSScriptRoot "work\ssh-check\$acName"
$decoy = Join-Path $PSScriptRoot "work\ssh-check\cafe"
New-Item -ItemType Directory -Force $acDir, $decoy | Out-Null
$acKh = Join-Path $acDir "known_hosts"
Get-ChildItem -LiteralPath $decoy -Force | Remove-Item -Force
$keepState = $HgState; $HgState = $acDir
$o = @(Get-HgSshOpts)
$HgState = $keepState
$ukhf = @($o | Where-Object { $_ -like 'UserKnownHostsFile=*' })
[IO.File]::WriteAllText($acKh, "")
$r1 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
$saved = [IO.File]::ReadAllText($acKh) -match ("(?m)^" + [regex]::Escape($alias) + " ")
[IO.File]::WriteAllText($acKh, "$alias ssh-ed25519 $([Convert]::ToBase64String($blob))`n")
$r2 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
$others = @(Get-ChildItem -LiteralPath $decoy -Force | ForEach-Object { "cafe\" + $_.Name })
# the accented letter reaches ssh as it is: in the path itself, or (when this clone's path has a space) in the
# folder's short name, which keeps it, or in the -F config file for a folder without a short name
$cfgAt = [array]::IndexOf([string[]]$o, "-F")
$named = if ($cfgAt -ge 0) { [IO.File]::ReadAllText($o[$cfgAt + 1]) -match [regex]::Escape("/$acName/known_hosts`"") }
         else { $ukhf.Count -eq 1 -and $ukhf[0] -notmatch '\s' -and $ukhf[0].EndsWith("\$acName\known_hosts") }
if ($named -and $r1.Rc -eq 0 -and $r1.Err -eq "" -and $saved -and $others.Count -eq 0 -and
    $r2.Rc -ne 0 -and $r2.Err -match 'Host key verification failed') { "PASS known_hosts in a folder with an accented letter: the first login saves the host key there and a changed key still stops ssh" }
else { "FAIL known_hosts in a folder with an accented letter: option '$ukhf$(if ($cfgAt -ge 0) { ' -F' })', first rc=$($r1.Rc) saved=$saved other files='$($others -join ',')' stderr='$(Get-OneLine $r1.Err)', changed rc=$($r2.Rc) stderr='$(Get-OneLine $r2.Err)'"; $fails++ }
[IO.File]::WriteAllText($acKh, "")

if ($fails -gt 0) { exit 1 }
exit 0
