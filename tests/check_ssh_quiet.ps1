# Quick check (the VM running with houseguestd, the key): ssh as houseguest sh runs it (Get-HgSshOpts in
# host\common.ps1; houseguest run --ssh, restart and the tests use the same options). The first login with an
# empty known_hosts prints nothing on stderr (no "Permanently added ... to the list of known hosts" warning) and
# saves the VM's host key in the settings folder; a changed host key still stops ssh with its error. Each step
# runs houseguest sh itself (this clone's houseguest.cmd) with HOUSEGUEST_HOME set to a folder of this check:
# tests\work\ssh-check; then a folder with a space in its name (as under a user name like "First Last"; ssh splits
# its known_hosts option at spaces, so Houseguest passes the folder's short name); then a folder with an accented
# letter. One step cannot be reached through houseguest sh: the form for a folder that has a space and no short
# name (an ssh config file given with -F; Windows makes short names on this drive), so it runs ssh.exe with the
# options Get-HgKnownHostsArgs -NoShort gives. Prints five PASS or FAIL lines; exit status 0 only if all passed.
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

# houseguest sh "echo houseguest-ssh-ok" with HOUSEGUEST_HOME set to $dir (HOUSEGUEST_VM and HOUSEGUEST_KEY come
# from Use-HgTestHome above), its input closed: exit status, stdout lines and stderr in one line. Of the CLIXML
# that powershell.exe may write to a redirected stderr (progress records), only the error text is kept.
function Invoke-HgSh([string]$dir) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/d /c `"`"$(Join-Path $root 'host\houseguest.cmd')`" sh `"echo houseguest-ssh-ok`"`""
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables["HOUSEGUEST_HOME"] = $dir
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(60000)) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000); return [pscustomobject]@{ Rc = $null; Out = @(); Err = "timed out" } }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $err = @()
    foreach ($l in @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_.Trim() -ne "" })) {
        if ($l -match '^#< CLIXML') { continue }
        if ($l -match '^<Objs') { foreach ($m in [regex]::Matches($l, '<S S="Error">(.*?)</S>')) { $err += ($m.Groups[1].Value -replace '_x000D_|_x000A_', ' ').Trim() }; continue }
        $err += $l
    }
    [pscustomobject]@{ Rc = $p.ExitCode; Out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }); Err = (($err | Where-Object { $_ -ne "" }) -join "`n").Trim() }
}

# ssh.exe with the options $opts; stdout and stderr apart
function Invoke-Ssh([string]$cmd, [string[]]$opts) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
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
function Test-Saved([string]$file) { return [bool]((Test-Path -LiteralPath $file) -and ([IO.File]::ReadAllText($file) -match ("(?m)^" + [regex]::Escape($alias) + " "))) }

$state = Get-HgVmState
if ($state -ne "running" -or -not (Get-HgIp)) {
    "FAIL first ssh login: the VM '$HgVm' is $state or has no address (houseguest up)"
    "FAIL changed host key: the VM '$HgVm' is $state or has no address (houseguest up)"
    exit 1
}

# another ed25519 host key under the same name
$blob = [byte[]](0, 0, 0, 11) + [Text.Encoding]::ASCII.GetBytes("ssh-ed25519") + [byte[]](0, 0, 0, 32) + [byte[]](@(0x5A) * 32)
$otherKey = "$alias ssh-ed25519 $([Convert]::ToBase64String($blob))`n"

# 1. The first houseguest sh (empty known_hosts): no warning on stderr, and the host key is saved for the next login
[IO.File]::WriteAllText($kh, "")
$r = Invoke-HgSh $HgHome
$saved = Test-Saved $kh
if ($r.Rc -eq 0 -and ($r.Out -contains 'houseguest-ssh-ok') -and $r.Err -eq "" -and $saved) { "PASS the first houseguest sh to the VM prints no known-hosts warning and saves the host key in the settings folder" }
else { "FAIL first ssh login: rc=$($r.Rc) saved=$saved stderr='$(Get-OneLine $r.Err)'"; $fails++ }

# 2. A changed host key still stops houseguest sh, with ssh's error on stderr
[IO.File]::WriteAllText($kh, $otherKey)
$r = Invoke-HgSh $HgHome
if ($r.Rc -ne 0 -and -not ($r.Out -contains 'houseguest-ssh-ok') -and $r.Err -match 'Host key verification failed') { "PASS a changed host key still stops houseguest sh with ssh's error" }
else { "FAIL changed host key: rc=$($r.Rc) out=$($r.Out -join ',') stderr='$(Get-OneLine $r.Err)'"; $fails++ }
[IO.File]::WriteAllText($kh, "")

# 3. A settings folder with a space: the first houseguest sh saves the key in its known_hosts (not in a file
#    named after the part before the space) and a changed key still stops it
$spDir = Join-Path $PSScriptRoot "work\ssh-check\with space"
New-Item -ItemType Directory -Force $spDir | Out-Null
$spKh = Join-Path $spDir "known_hosts"
$stray = Join-Path $PSScriptRoot "work\ssh-check\with"
if (Test-Path -LiteralPath $stray) { Remove-Item -LiteralPath $stray -Force }
[IO.File]::WriteAllText($spKh, "")
$r1 = Invoke-HgSh $spDir
$saved = Test-Saved $spKh
[IO.File]::WriteAllText($spKh, $otherKey)
$r2 = Invoke-HgSh $spDir
if ($r1.Rc -eq 0 -and ($r1.Out -contains 'houseguest-ssh-ok') -and $r1.Err -eq "" -and $saved -and -not (Test-Path -LiteralPath $stray) -and
    $r2.Rc -ne 0 -and $r2.Err -match 'Host key verification failed') { "PASS houseguest sh with a settings folder with a space: the first login saves the host key there and a changed key still stops it" }
else { "FAIL settings folder with a space: first rc=$($r1.Rc) saved=$saved stray=$(Test-Path -LiteralPath $stray) stderr='$(Get-OneLine $r1.Err)', changed rc=$($r2.Rc) stderr='$(Get-OneLine $r2.Err)'"; $fails++ }
[IO.File]::WriteAllText($spKh, "")

# 4. The same folder in the form for a folder without a short name (an ssh config file with the path in quotes,
#    given with -F): ssh.exe with the options Houseguest would give there
$keepState = $HgState; $HgState = $spDir
$o = @(Get-HgSshOpts)
$HgState = $keepState
$rest = @()
for ($i = 0; $i -lt $o.Count; $i++) {
    if ($o[$i] -eq "-o" -and $i + 1 -lt $o.Count -and $o[$i + 1] -like 'UserKnownHostsFile=*') { $i++; continue }
    $rest += $o[$i]
}
$o = @(Get-HgKnownHostsArgs $spDir -NoShort) + $rest
$cfgAt = [array]::IndexOf([string[]]$o, "-F")
$cfgText = if ($cfgAt -ge 0) { [IO.File]::ReadAllText($o[$cfgAt + 1]) } else { "" }
$ukhf = @($o | Where-Object { $_ -like 'UserKnownHostsFile=*' })
if (Test-Path -LiteralPath $stray) { Remove-Item -LiteralPath $stray -Force }
[IO.File]::WriteAllText($spKh, "")
$r1 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
$saved = Test-Saved $spKh
[IO.File]::WriteAllText($spKh, $otherKey)
$r2 = Invoke-Ssh 'echo houseguest-ssh-ok' $o
$wantForm = $cfgAt -ge 0 -and $ukhf.Count -eq 0 -and $cfgText -match 'UserKnownHostsFile "[^"]+ [^"]+"'
if ($wantForm -and $r1.Rc -eq 0 -and $r1.Err -eq "" -and $saved -and -not (Test-Path -LiteralPath $stray) -and
    $r2.Rc -ne 0 -and $r2.Err -match 'Host key verification failed') { "PASS known_hosts in a folder with a space (config file, for a folder without a short name): the first login saves the host key there and a changed key still stops ssh" }
else { "FAIL known_hosts in a folder with a space (config file): option '-F with: $(($cfgText -split "`n" | Where-Object { $_ -like 'UserKnownHostsFile *' }) -join '')', first rc=$($r1.Rc) saved=$saved stray=$(Test-Path -LiteralPath $stray) stderr='$(Get-OneLine $r1.Err)', changed rc=$($r2.Rc) stderr='$(Get-OneLine $r2.Err)'"; $fails++ }
[IO.File]::WriteAllText($spKh, "")

# 5. A settings folder with an accented letter and no space (as under a user name like "Jose" with an acute e, a
#    letter that the Japanese code page does not have): the first houseguest sh saves the key in its known_hosts
#    and a changed key still stops it. A conversion to that code page would not fail: it gives "cafe" (best
#    fit), so a folder of that name is there to catch a key saved in it
$acName = "caf" + [char]0xE9
$acDir = Join-Path $PSScriptRoot "work\ssh-check\$acName"
$decoy = Join-Path $PSScriptRoot "work\ssh-check\cafe"
New-Item -ItemType Directory -Force $acDir, $decoy | Out-Null
$acKh = Join-Path $acDir "known_hosts"
Get-ChildItem -LiteralPath $decoy -Force | Remove-Item -Force
[IO.File]::WriteAllText($acKh, "")
$r1 = Invoke-HgSh $acDir
$saved = Test-Saved $acKh
[IO.File]::WriteAllText($acKh, $otherKey)
$r2 = Invoke-HgSh $acDir
$others = @(Get-ChildItem -LiteralPath $decoy -Force | ForEach-Object { "cafe\" + $_.Name })
if ($r1.Rc -eq 0 -and ($r1.Out -contains 'houseguest-ssh-ok') -and $r1.Err -eq "" -and $saved -and $others.Count -eq 0 -and
    $r2.Rc -ne 0 -and $r2.Err -match 'Host key verification failed') { "PASS houseguest sh with a settings folder with an accented letter: the first login saves the host key there and a changed key still stops it" }
else { "FAIL settings folder with an accented letter: first rc=$($r1.Rc) saved=$saved other files='$($others -join ',')' stderr='$(Get-OneLine $r1.Err)', changed rc=$($r2.Rc) stderr='$(Get-OneLine $r2.Err)'"; $fails++ }
[IO.File]::WriteAllText($acKh, "")

if ($fails -gt 0) { exit 1 }
exit 0
