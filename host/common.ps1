# Shared by houseguest.ps1, dev-deploy.ps1 and the tests (dot-source it). Windows PowerShell 5.1.
# SPDX-License-Identifier: MIT
#
# Settings live outside the repository in %USERPROFILE%\.houseguest\settings.json (written by
# "houseguest setup" and "houseguest share"); the environment variables in $HgEnvVars win over the file.
# "houseguest help" prints that list, and tests\check_help.ps1 checks that docs\SETUP.md names the same ones.
$HgEnvVars = [ordered]@{
    HOUSEGUEST_VM         = "VirtualBox VM name (default qnxvm)"
    HOUSEGUEST_KEY        = "ssh private key for QNX (default %USERPROFILE%\.ssh\id_ed25519)"
    HOUSEGUEST_USER       = "user on QNX (default root)"
    HOUSEGUEST_IP         = "the VM's address, needed only before houseguestd has run once"
    HOUSEGUEST_SSH_OPTS   = "more ssh options, separated by spaces"
    HOUSEGUEST_HOME       = "another folder for the settings (default %USERPROFILE%\.houseguest)"
    QNX_SDP               = "the QNX SDP 8.0 folder (not needed after qnxsdp-env.bat, or once setup saved it)"
    VBOX_MSI_INSTALL_PATH = "the VirtualBox folder (its installer sets it)"
}
$HgHome = if ($env:HOUSEGUEST_HOME) { $env:HOUSEGUEST_HOME } else { Join-Path $HOME ".houseguest" }   # tests use their own
$HgSettingsFile = Join-Path $HgHome "settings.json"
function Get-HgSettings {
    $s = $null
    # read as UTF-8, the way Save-HgSettings writes it (Get-Content in PowerShell 5.1 would read the ANSI code page
    # and garble folder names with Japanese or accented letters)
    if (Test-Path -LiteralPath $HgSettingsFile) { try { $s = [IO.File]::ReadAllText($HgSettingsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $s = $null } }
    if (-not $s) { $s = [pscustomobject]@{} }
    foreach ($k in "vm", "key", "image", "sdp") { if (-not ($s.PSObject.Properties.Name -contains $k)) { $s | Add-Member $k $null } }
    if (-not ($s.PSObject.Properties.Name -contains "shares")) { $s | Add-Member shares @() }
    return $s
}
function Save-HgSettings($s) {
    New-Item -ItemType Directory -Force $HgHome | Out-Null
    [IO.File]::WriteAllText($HgSettingsFile, ($s | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
}
$HgSettings = Get-HgSettings
$HgVm = if ($env:HOUSEGUEST_VM) { $env:HOUSEGUEST_VM } elseif ($HgSettings.vm) { $HgSettings.vm } else { "qnxvm" }
$HgKey = if ($env:HOUSEGUEST_KEY) { $env:HOUSEGUEST_KEY } elseif ($HgSettings.key) { $HgSettings.key } else { Join-Path $HOME ".ssh\id_ed25519" }
$HgUser = if ($env:HOUSEGUEST_USER) { $env:HOUSEGUEST_USER } else { "root" }
$HgVBox = Join-Path $(if ($env:VBOX_MSI_INSTALL_PATH) { $env:VBOX_MSI_INSTALL_PATH } else { "C:\Program Files\Oracle\VirtualBox" }) "VBoxManage.exe"
$HgState = $HgHome

# The QNX SDP 8.0 folder (the one with qnxsdp-env.bat), or $null: QNX_SDP if it is set; else the SDP that
# qnxsdp-env.bat set up in this window (it sets QNX_TARGET to <SDP>/target/qnx); else the folder houseguest
# setup saved in the settings, so that a later window without qnxsdp-env.bat finds it too.
function Test-HgSdpDir([string]$d) { return [bool]($d -and (Test-Path -LiteralPath (Join-Path $d "qnxsdp-env.bat") -PathType Leaf)) }
function Get-HgSdpDir {
    if ($env:QNX_SDP) { if (Test-HgSdpDir $env:QNX_SDP) { return [IO.Path]::GetFullPath($env:QNX_SDP).TrimEnd('\') }; return $null }
    if ($env:QNX_TARGET) {
        $d = $null
        try { $d = Split-Path (Split-Path ($env:QNX_TARGET -replace '/', '\')) } catch { $d = $null }   # (too short a path)
        if (Test-HgSdpDir $d) { return [IO.Path]::GetFullPath($d).TrimEnd('\') }
    }
    if (Test-HgSdpDir $HgSettings.sdp) { return $HgSettings.sdp }
    return $null
}

function Test-HgOddPath([string]$p) { return ($p -match ' ') -or ($p -match '[^\x00-\x7F]') }
# qcc, mkqnximage and cmd.exe batch lines fail on spaces and non-ASCII letters: use the folder's short (8.3) name,
# which Windows keeps for most folders on the system drive. $null if there is none (or it is not plain either:
# a short name can keep Japanese letters).
function Get-HgPlainPath([string]$p) {
    if (-not (Test-HgOddPath $p)) { return $p }
    $s = $null
    try { $s = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($p).ShortPath } catch { $s = $null }
    if ($s -and -not (Test-HgOddPath $s)) { return $s }
    return $null
}

# mkqnximage cannot use a TEMP or TMP folder whose path has a space or a non-ASCII letter: its mkifs step stops
# with "Failed to create ifs boot image" (seen with Japanese letters and with a space). The default TEMP is under
# the user's folder, so a user name with such letters is enough. Returns $null when TEMP, TMP and TMPDIR are all
# plain; else a plain folder to use for all three, made here if needed: the short name of TMP or TEMP, else out\tmp
# in the repository, else local\houseguest\tmp in the VM image folder (setup's own folder there, which mkqnximage
# reads only for the files the snippets name); "" when there is none.
function Get-HgPlainTemp([string]$repo, [string]$image = "") {
    if (@(@($env:TEMP, $env:TMP, $env:TMPDIR) | Where-Object { $_ -and (Test-HgOddPath $_) }).Count -eq 0) { return $null }
    foreach ($t in @($env:TMP, $env:TEMP)) {
        if ($t -and (Test-Path -LiteralPath $t -PathType Container)) { $s = Get-HgPlainPath $t; if ($s) { return $s } }
    }
    foreach ($place in @(@($repo, "out\tmp"), @($image, "local\houseguest\tmp"))) {
        $b = $null
        if ($place[0] -and (Test-Path -LiteralPath $place[0] -PathType Container)) { $b = Get-HgPlainPath $place[0] }
        if ($b) {
            $d = Join-Path $b $place[1]
            try { New-Item -ItemType Directory -Force $d -ErrorAction Stop | Out-Null; return $d } catch { }
        }
    }
    return ""
}

# Point TEMP, TMP and TMPDIR of this process (and of the programs it starts) to Get-HgPlainTemp's folder when
# they are not plain; returns the note to print, or $null. houseguest test uses it: the test scripts compile
# small helpers with Add-Type, whose compiler cannot use a TEMP folder with a letter outside the ANSI code page
# (an e with an acute accent on a Japanese PC: "the directory name is invalid"; tests\check_temp.ps1).
function Use-HgPlainTemp([string]$repo, [string]$image = "") {
    $tmp = Get-HgPlainTemp $repo $image
    if ($tmp) { $env:TEMP = $tmp; $env:TMP = $tmp; $env:TMPDIR = $tmp; return "note: TEMP, TMP or TMPDIR has a space or a non-ASCII letter, which the test scripts may not be able to use; using $tmp for all three here" }
    if ($tmp -eq "") { return "note: TEMP or TMP has a space or a non-ASCII letter, and there is no plain folder for it; if a test script says 'Cannot add type', mkdir C:\qnxtmp, then set TEMP=C:\qnxtmp and set TMP=C:\qnxtmp, and run it again" }
    return $null
}

# Run a command line in the SDP environment ($sdp: the SDP folder, or "env" where qnxsdp-env.bat already ran)
# with VirtualBox on PATH, in folder $dir. One .bat: %PATH% must expand after the SDP set it. TEMP, TMP and
# TMPDIR point to a plain folder when theirs is not (Get-HgPlainTemp; qnxsdp-env.bat sets TMPDIR to %TMP%, so
# they are set after it). Its output goes to the screen; returns the exit status. Throws when TEMP is not
# plain and there is no plain folder for it ($repo and $image: the folders Get-HgPlainTemp may use).
function Invoke-HgInSdp([string]$sdp, [string]$dir, [string]$cmdline, [string]$repo, [string]$image = "") {
    $tmp = Get-HgPlainTemp $repo $image
    if ($tmp -eq "") {
        throw "TEMP or TMP ('$(if (Test-HgOddPath $env:TMP) { $env:TMP } else { $env:TEMP })') has a space or a non-ASCII letter, which mkqnximage cannot use, and neither it, the Houseguest folder nor the VM folder has a plain path or short name: in this window, mkdir C:\qnxtmp, then set TEMP=C:\qnxtmp and set TMP=C:\qnxtmp, and run it again"
    }
    if ($tmp -and -not $script:HgTempNoted) {
        $script:HgTempNoted = $true
        "note: TEMP, TMP or TMPDIR has a space or a non-ASCII letter, which mkqnximage cannot use; using $tmp for all three here" | Out-Host
    }
    $bat = Join-Path $HgHome "run-in-sdp.bat"
    New-Item -ItemType Directory -Force $HgHome | Out-Null
    # The folders go in through environment variables: cmd.exe reads a .bat file in the console code page,
    # so a path with Japanese or accented letters written into the file would arrive garbled.
    $env:HG_SDP = $sdp; $env:HG_DIR = $dir; $env:HG_VBOXDIR = Split-Path $HgVBox; $env:HG_TMP = $tmp
    $lines = @("@echo off")
    if ($sdp -ne "env") { $lines += "call `"%HG_SDP%\qnxsdp-env.bat`" >nul", "@echo off" }   # the SDP script turns echo on
    if ($tmp) { $lines += "set `"TEMP=%HG_TMP%`"", "set `"TMP=%HG_TMP%`"", "set `"TMPDIR=%HG_TMP%`"" }
    $lines += "set `"PATH=%HG_VBOXDIR%;%PATH%`"", "cd /d `"%HG_DIR%`"", $cmdline
    [IO.File]::WriteAllLines($bat, $lines)
    & cmd /c "`"$bat`"" | Out-Host
    return $LASTEXITCODE
}

function Get-HgVmState([string]$vm = $HgVm) {
    $ErrorActionPreference = "Continue"     # (callers with "Stop" would turn the "no such VM" message into an error)
    $info = @(& $HgVBox showvminfo $vm --machinereadable 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    foreach ($l in $info) { if ($l -match '^VMState="(.*)"$') { return $Matches[1] } }
    return "unknown"
}

# The test scripts keep their own settings (shares, run folder) in a folder of their own, which names no VM and
# no key. Without these two, the default VM name "qnxvm" would be used there: possibly another VM on this PC.
# Call it after dot-sourcing this file with the user's settings; dot-source this file again afterwards.
function Use-HgTestHome([string]$dir, [string]$vm = $HgVm) {
    $env:HOUSEGUEST_VM = $vm
    $env:HOUSEGUEST_KEY = $HgKey
    $env:HOUSEGUEST_HOME = $dir
}

# Why the tests must not go on with the VM they are about to use, or $null. The tests reset that VM, unplug its
# cable and restart houseguestd, so it has to be the user's VM, and they never start a VM that is off.
function Get-HgTestVmProblem([string]$userVm) {
    if ($HgVm -ne $userVm) { return "the tests would use the VM '$HgVm', but the settings name '$userVm'; nothing was run" }
    $state = Get-HgVmState
    if (-not $state) { return "VirtualBox has no VM named '$HgVm'; nothing was run" }
    if ($state -ne "running") { return "the VM '$HgVm' is $state; start it with houseguest up first (the tests never start a VM); nothing was run" }
    return $null
}

function Get-HgProp([string]$name) {
    $v = @(& $HgVBox guestproperty get $HgVm $name) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
    if ($v) { return $v.Substring(7) }
    return $null
}

function Get-HgIp {
    if ($env:HOUSEGUEST_IP) { return $env:HOUSEGUEST_IP }
    return Get-HgProp "/Houseguest/IP"
}

# The ssh arguments for the known_hosts file in folder $dir. ssh reads UserKnownHostsFile as a list of files
# split at spaces, so a folder with a space (under a user name like "First Last") would give two wrong files,
# and the host key would be neither saved nor checked. Then use the folder's short (8.3) name, which has no
# space; with none (-NoShort: as on a drive without short names), a small ssh config file in that folder with
# the path in quotes (ssh reads the file as UTF-8 and parses the quotes itself; quotes in a -o argument do not
# survive PowerShell 5.1, and an environment variable in the option missed a folder with Japanese letters).
# With -F, ssh reads no other config file. tests\check_ssh_quiet.ps1 logs in with all three forms.
function Get-HgKnownHostsArgs([string]$dir, [switch]$NoShort) {
    $kh = Join-Path $dir "known_hosts"
    if ($kh -notmatch '\s') { return @("-o", "UserKnownHostsFile=$kh") }
    if (-not $NoShort) {
        $s = $null
        try { $s = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($dir).ShortPath } catch { $s = $null }
        if ($s -and $s -notmatch '\s') { return @("-o", "UserKnownHostsFile=$(Join-Path $s 'known_hosts')") }
    }
    $cfg = Join-Path $dir "ssh_config"
    $text = "# written by houseguest (host\common.ps1): the known_hosts path in quotes, so that ssh reads one file`n" +
            "UserKnownHostsFile `"$($kh -replace '\\', '/')`"`n"
    [IO.File]::WriteAllText($cfg, $text, (New-Object Text.UTF8Encoding($false)))
    return @("-F", $cfg)
}

# ssh/scp options (without the user@host part)
function Get-HgSshOpts {
    New-Item -ItemType Directory -Force $HgState | Out-Null
    $a = @("-i", $HgKey, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
           "-o", "StrictHostKeyChecking=accept-new", "-o", "HostKeyAlias=houseguest-$HgVm")
    $a += @(Get-HgKnownHostsArgs $HgState)       # (+= adds each item; inside @(...) it would be one nested item)
    # Windows OpenSSH 9.5 with the QNX 8.0 sshd: the default cipher/MAC pair fails ("Corrupted MAC")
    $a += @("-c", "aes128-ctr", "-o", "MACs=hmac-sha2-256")
    # errors only: no "Warning: Permanently added ... to the list of known hosts" on the first login, but a
    # changed host key still stops ssh with its warning (tests\check_ssh_quiet.ps1). ssh keeps the first value
    # of an option, so leave it out when HOUSEGUEST_SSH_OPTS sets its own LogLevel.
    if ("$env:HOUSEGUEST_SSH_OPTS" -notmatch 'LogLevel') { $a += @("-o", "LogLevel=ERROR") }
    if ($env:HOUSEGUEST_SSH_OPTS) { $a += ($env:HOUSEGUEST_SSH_OPTS -split ' ' | Where-Object { $_ }) }
    return $a
}

function Get-HgTarget {
    $ip = Get-HgIp
    if (-not $ip) { throw "no address for VM '$HgVm': houseguestd has not published /Houseguest/IP (set HOUSEGUEST_IP)" }
    return "$HgUser@$ip"
}

# run a shell command on QNX: output goes to the pipeline, $LASTEXITCODE is ssh's (the command's) status
function Invoke-Qnx([string]$cmd) {
    $o = Get-HgSshOpts
    $t = Get-HgTarget
    & ssh.exe @o $t $cmd
}

function Send-QnxFile([string]$local, [string]$remote) {
    $o = Get-HgSshOpts
    $t = Get-HgTarget
    & scp.exe @o -q $local "${t}:$remote"
}

# the VM's shares (permanent and transient) as Name/Path pairs
function Get-HgShares {
    $info = @(& $HgVBox showvminfo $HgVm --machinereadable)
    $names = @{}; $paths = @{}
    foreach ($l in $info) {
        if ($l -match '^SharedFolderName(\w+Mapping\d+)="(.*)"$') { $names[$Matches[1]] = $Matches[2] }
        elseif ($l -match '^SharedFolderPath(\w+Mapping\d+)="(.*)"$') { $paths[$Matches[1]] = $Matches[2] -replace '\\\\', '\' }  # written with \\
    }
    foreach ($k in $names.Keys) { [pscustomobject]@{ Name = $names[$k]; Path = $paths[$k] } }
}
