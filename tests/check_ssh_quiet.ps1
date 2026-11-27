# Quick check (the VM running with houseguestd, the key): ssh as Houseguest runs it (Get-HgSshOpts in
# host\common.ps1). The first login with an empty known_hosts prints nothing on stderr (no "Permanently added
# ... to the list of known hosts" warning) and saves the VM's host key; a changed host key still stops ssh with
# its error. Uses its own known_hosts in tests\work\ssh-check. Prints two PASS or FAIL lines; exit status 0
# only if both passed. run_break.ps1 runs this script too (with -Vm), so its lines count there.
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

# ssh.exe with Houseguest's options; stdout and stderr apart
function Invoke-Ssh([string]$cmd) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
    $parts = @(Get-HgSshOpts) + @((Get-HgTarget), $cmd)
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
else { "FAIL first ssh login: rc=$($r.Rc) saved=$saved stderr='$($r.Err)'"; $fails++ }

# 2. A changed host key (another ed25519 key under the same name) still stops ssh, with its error on stderr
$blob = [byte[]](0, 0, 0, 11) + [Text.Encoding]::ASCII.GetBytes("ssh-ed25519") + [byte[]](0, 0, 0, 32) + [byte[]](@(0x5A) * 32)
[IO.File]::WriteAllText($kh, "$alias ssh-ed25519 $([Convert]::ToBase64String($blob))`n")
$r = Invoke-Ssh 'echo houseguest-ssh-ok'
if ($r.Rc -ne 0 -and -not ($r.Out -contains 'houseguest-ssh-ok') -and $r.Err -match 'Host key verification failed') { "PASS a changed host key still stops ssh with its error" }
else { "FAIL changed host key: rc=$($r.Rc) out=$($r.Out -join ',') stderr='$($r.Err)'"; $fails++ }
[IO.File]::WriteAllText($kh, "")

if ($fails -gt 0) { exit 1 }
exit 0
