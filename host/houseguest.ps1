# houseguest - Windows side of Houseguest (shared folders, clock and a run command for QNX 8.0 guests
# on VirtualBox). Windows PowerShell 5.1, called through houseguest.cmd. SPDX-License-Identifier: MIT
#
#   houseguest setup <mkqnximage dir> [--yes]  build houseguestd, put it into that VM image and rebuild
#                                              the image's system partition (it then starts at boot)
#   houseguest share add <name> <folder> [--readonly] | share rm <name> | share list
#                                              folders QNX sees as /host/<name> (kept in the settings)
#   houseguest up                              start the VM (no window), share the folders, wait for
#                                              houseguestd, check that QNX sees every folder
#   houseguest run [--ssh] [--] <command...>   run a command on QNX; inside a shared folder it runs in
#                                              the same place under /host; returns its exit status.
#                                              No network needed (--ssh: use ssh instead). Each word
#                                              is quoted; for pipes or &&: run sh -c "a && b"
#   houseguest run --cancel                    stop every command houseguest run started on QNX
#   houseguest sh [command]                    a shell on QNX (ssh)
#   houseguest status [--json]                 VM, houseguestd, run (off with -R), shares, address, QNX, clock
#   houseguest doctor                          check VirtualBox, the VM, its network, the SDP, the key
#   houseguest down                            write the VM's disks out and turn it off
#   houseguest test [--yes]                    build and copy the test programs, run the test scripts
#   houseguest restart                         restart houseguestd on QNX (ssh)
#
# Settings: %USERPROFILE%\.houseguest\settings.json (help prints the file in use and the environment
# variables that win over it: $HgEnvVars in common.ps1).
$ErrorActionPreference = "Continue"
$HgOldEncoding = $null
try { $HgOldEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }   # QNX writes UTF-8 (Japanese file names, output); put back at the end
. (Join-Path $PSScriptRoot "common.ps1")
$Vm = $HgVm
$vb = $HgVBox
$repo = Split-Path $PSScriptRoot -Parent

function Stop-Houseguest([string]$msg, [int]$code = 1) { [Console]::Error.WriteLine("houseguest: $msg"); exit $code }
function Get-Prop([string]$name) { return Get-HgProp $name }
# setup and test ask before they change the VM. With no console to answer (an agent, a script, a pipe) Read-Host
# returns nothing at all, which must not count as a yes: stop and ask for --yes before doing anything.
function Assert-CanAsk([string]$what) {
    if ([Console]::IsInputRedirected) { Stop-Houseguest "$what asks before it goes on, and nobody can answer here (the input is not a console): add --yes to go on" }
}
function Confirm-Hg([string]$question) {
    $ans = Read-Host $question
    return ("$ans" -match '^[yY]')
}

function Test-VBox { return (Test-Path $vb) }
function Get-VmState {
    $info = @(& $vb showvminfo $Vm --machinereadable 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    foreach ($l in $info) { if ($l -match '^VMState="(.*)"$') { return $Matches[1] } }
    return "unknown"
}
function Test-Running { return (Get-VmState) -eq "running" }
# run, sh, restart and test need the VM up. Say that first: with the VM off, VirtualBox has dropped the shares and
# houseguestd has no address, and those messages would send people to share add (tests\check_vm_off.ps1)
function Assert-Running { if (-not (Test-Running)) { Stop-Houseguest "the VM '$Vm' is not running (houseguest up)" 3 } }

function Get-SshArgs([string]$ip, [switch]$Tty) {
    if (-not (Test-Path $HgKey)) { Stop-Houseguest "no ssh key at $HgKey (set HOUSEGUEST_KEY)" }
    $a = Get-HgSshOpts
    if ($Tty) { $a += "-t" }
    return $a + @("$HgUser@$ip")
}
function Get-Ip {
    $ip = Get-HgIp
    if (-not $ip) { Stop-Houseguest "no address from houseguestd yet (is it running? try: houseguest status)" }
    return $ip
}
function ConvertTo-ShQuote([string]$s) { return "'" + ($s -replace "'", "'\''") + "'" }

# wait until houseguestd says ready (the property dies with every VM reset, so an old value cannot fool us)
function Wait-Ready([int]$seconds) {
    for ($i = 0; $i -lt $seconds; $i++) {
        if ((Get-Prop "/Houseguest/Ready") -eq "1") { return $true }   # no address needed (no network is fine)
        Start-Sleep -Seconds 1
    }
    return $false
}

# the property can be left over (houseguestd killed): ask QNX itself
function Test-Answers([string]$path) {
    $out = @(Invoke-QnxQuiet "ls $(ConvertTo-ShQuote $path) > /dev/null && echo houseguest-ok")
    return [bool]($out -contains 'houseguest-ok')
}

# right after boot sshd may still be starting: ask again for a while
function Wait-Answers([string]$path, [int]$seconds) {
    for ($i = 0; $i -lt $seconds; $i += 2) { if (Test-Answers $path) { return $true }; Start-Sleep -Seconds 2 }
    return $false
}

function Get-Shares { Get-HgShares }
function Test-RealIp { $ip = Get-HgIp; return [bool]($ip -and -not ($ip -like '169.254.*')) }

# share a folder with the running VM for this run (houseguestd picks it up without a restart)
function Add-LiveShare([string]$name, [string]$path, [bool]$ro) {
    $same = @(Get-Shares | Where-Object { $_.Name -eq $name })
    if ($same.Count -gt 0) {
        if ($same[0].Path.TrimEnd('\') -eq $path.TrimEnd('\')) { return }
        & $vb sharedfolder remove $Vm --name $name --transient 2>$null | Out-Null
    }
    $a = @("sharedfolder", "add", $Vm, "--name", $name, "--hostpath", $path, "--transient")
    if ($ro) { $a += "--readonly" }
    & $vb @a
    if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not share $path as $name" }
}

# C:\work\app -> /host/work/app when C:\work is shared as "work"
function Get-QnxPath([string]$winPath) {
    $full = [IO.Path]::GetFullPath($winPath).TrimEnd('\')
    $hit = Get-Shares | Where-Object { $p = $_.Path.TrimEnd('\'); $full -eq $p -or $full.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase) } |
           Sort-Object { $_.Path.Length } -Descending | Select-Object -First 1
    if (-not $hit) { return $null }
    $rel = $full.Substring($hit.Path.TrimEnd('\').Length).TrimStart('\') -replace '\\', '/'
    if ($rel) { return "/host/$($hit.Name)/$rel" }
    return "/host/$($hit.Name)"
}

function Get-ClockDiff([string[]]$lines) {
    if (-not $PSBoundParameters.ContainsKey('lines')) { $lines = @(Invoke-QnxQuiet "grep '^clock ' /dev/houseguest") }
    $o = (@($lines) -join ' ')
    if ($o -match 'clock host-qnx (-?\d+) ms') { return [int]$Matches[1] }
    return $null
}
# whether houseguest run works without the network: "on"; "off (-R)" when houseguestd was started with -R
# (its /dev/houseguest says so); "not ready" when it does not offer it for another reason. Either way without
# it, houseguest run uses ssh. $lines: the clock and run lines of /dev/houseguest.
function Get-RunState([string[]]$lines) {
    if ((Get-Prop "/Houseguest/RunReady") -eq "1") { return "on" }
    if (@($lines | Where-Object { "$_" -match '^run off \(-R\)' }).Count -gt 0) { return "off (-R)" }
    return "not ready"
}

# --- run without a network: jobs and output go through the share "hg-run" (%USERPROFILE%\.houseguest\run)
$RunDir = Join-Path $HgHome "run"
function Add-RunShare {
    New-Item -ItemType Directory -Force (Join-Path $RunDir "jobs"), (Join-Path $RunDir "out") | Out-Null
    Add-LiveShare "hg-run" $RunDir $false
}
# copy what was added to $file since $pos to $stream; returns the new position
function Copy-NewBytes([string]$file, [long]$pos, $stream) {
    if (-not (Test-Path -LiteralPath $file)) { return $pos }
    try {
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try {
            if ($fs.Length -gt $pos) {
                $fs.Position = $pos
                $buf = New-Object byte[] ($fs.Length - $pos)
                $n = $fs.Read($buf, 0, $buf.Length)
                $stream.Write($buf, 0, $n); $stream.Flush()
                $pos += $n
            }
        } finally { $fs.Close() }
    } catch { }
    return $pos
}
# a job: jobs\<id>.job (folder, command) in; out\<id>.out, .err while it runs; out\<id>.rc when it has ended
function New-RunJob([string]$where, [string]$cmdline) {
    Add-RunShare
    $id = [guid]::NewGuid().ToString("N").Substring(0, 12)
    $j = [pscustomobject]@{ Id = $id; Job = (Join-Path $RunDir "jobs\$id.job"); Out = (Join-Path $RunDir "out\$id.out")
                            Err = (Join-Path $RunDir "out\$id.err"); Rc = (Join-Path $RunDir "out\$id.rc") }
    [IO.File]::WriteAllText($j.Job, "$where`n$cmdline`n", (New-Object Text.UTF8Encoding($false)))
    return $j
}
# the exit status once houseguestd has written it (after closing out and err), else $null
function Read-RunRc($j) {
    if (-not (Test-Path -LiteralPath $j.Rc)) { return $null }
    try { $s = [IO.File]::ReadAllText($j.Rc) } catch { return $null }
    if ($s -match '^(-?\d+)\n$') { return [int]$Matches[1] }
    return $null
}
function Remove-RunFiles($j) { Remove-Item -LiteralPath $j.Job, $j.Out, $j.Err, $j.Rc -Force -ErrorAction SilentlyContinue }
function Invoke-RunNoNet([string]$where, [string]$cmdline) {
    $j = New-RunJob $where $cmdline
    $so = [Console]::OpenStandardOutput(); $se = [Console]::OpenStandardError()
    $po = 0; $pe = 0; $code = $null; $sw = [Diagnostics.Stopwatch]::StartNew(); $next = 3
    $pid0 = Get-Prop "/Houseguest/Pid"
    & $vb guestproperty set $Vm /Houseguest/Run $j.Id --flags TRANSRESET | Out-Null
    try {
        while ($true) {
            $po = Copy-NewBytes $j.Out $po $so
            $pe = Copy-NewBytes $j.Err $pe $se
            if ($code -ne $null) { break }
            $rc = Read-RunRc $j
            if ($rc -ne $null) { $code = $rc; continue }   # one more copy of out and err
            if ($sw.Elapsed.TotalSeconds -gt 15 -and -not (Test-Path -LiteralPath $j.Out)) {
                $code = 125; [Console]::Error.WriteLine("houseguest: houseguestd did not take the job (try: houseguest restart, or houseguest run --ssh)"); break
            }
            if ($sw.Elapsed.TotalSeconds -ge $next) {
                # a reset, a power-off or a killed houseguestd means the end will never be written
                $next += 3
                $why = $null
                $state = Get-VmState
                if ($state -ne "running") { $why = "the VM is $state" }
                elseif ((Get-Prop "/Houseguest/Pid") -ne $pid0) { $why = "houseguestd stopped or was restarted" }
                if ($why) { $code = 125; [Console]::Error.WriteLine("houseguest: $why, so the command's end cannot be reported"); break }
            }
            Start-Sleep -Milliseconds 100
        }
    } finally {
        if ($code -eq $null) {
            # Ctrl+C: PowerShell is stopping this script, so nothing after this block runs. Stop the job on
            # QNX, clean up, and end with 130 (128 + SIGINT) ourselves.
            & $vb guestproperty set $Vm /Houseguest/Cancel $j.Id --flags TRANSRESET | Out-Null
            Remove-RunFiles $j
            if ($HgOldEncoding) { try { [Console]::OutputEncoding = $HgOldEncoding } catch { } }
            [Environment]::Exit(130)
        }
        Remove-RunFiles $j
    }
    return $code
}
# the same, quietly: returns the exit status and the output lines (for checks inside houseguest)
function Invoke-RunCapture([string]$where, [string]$cmdline, [int]$seconds = 20) {
    $j = New-RunJob $where $cmdline
    & $vb guestproperty set $Vm /Houseguest/Run $j.Id --flags TRANSRESET | Out-Null
    $code = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($code -eq $null -and $sw.Elapsed.TotalSeconds -lt $seconds) {
        $code = Read-RunRc $j
        if ($code -eq $null) { Start-Sleep -Milliseconds 100 }
    }
    if ($code -eq $null) { & $vb guestproperty set $Vm /Houseguest/Cancel $j.Id --flags TRANSRESET | Out-Null }
    $out = @()
    if (Test-Path -LiteralPath $j.Out) { $out = @(([IO.File]::ReadAllText($j.Out) -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
    Remove-RunFiles $j
    return [pscustomobject]@{ Code = $code; Out = $out }
}
# commands for houseguest's own checks: through the share when houseguestd offers it, else ssh
function Invoke-QnxQuiet([string]$cmdline) {
    if ((Get-Prop "/Houseguest/RunReady") -eq "1") { return (Invoke-RunCapture "/" $cmdline).Out }
    $ip = Get-HgIp
    if (-not $ip -or -not (Test-Path $HgKey)) { return @() }
    $a = Get-SshArgs $ip
    return @(& ssh.exe @a $cmdline 2>$null)
}
# "env" where qnxsdp-env.bat ran, else the SDP folder (QNX_SDP or the one setup saved), else $null
function Find-Sdp {
    if ($env:QNX_HOST -and $env:QNX_TARGET) { return "env" }
    return Get-HgSdpDir
}

# run a command in the SDP environment with VirtualBox on PATH, TEMP and TMP plain (Invoke-HgInSdp in common.ps1;
# $image: the VM image folder, one more place for a plain TEMP)
function Invoke-InSdp([string]$dir, [string]$cmdline, [string]$image) {
    $sdp = Find-Sdp
    if (-not $sdp) { Stop-Houseguest "QNX SDP 8.0 not found: run qnxsdp-env.bat first or set QNX_SDP to the SDP folder" }
    try { return (Invoke-HgInSdp $sdp $dir $cmdline $repo $image) } catch { Stop-Houseguest $_.Exception.Message }
}

function Install-Image([string]$dir) {
    $bin = Join-Path $dir "local\houseguest"
    New-Item -ItemType Directory -Force $bin | Out-Null
    foreach ($f in "houseguestd", "hgprobe") {
        $src = Join-Path $repo "out\$f"
        if (-not (Test-Path $src)) { Stop-Houseguest "$src is missing (build failed?)" }
        Copy-Item $src (Join-Path $bin $f) -Force
    }
    foreach ($s in "system_files.custom", "post_start.custom") {
        $dst = Join-Path $dir "local\snippets\$s"
        $old = if (Test-Path $dst) { [IO.File]::ReadAllText($dst) -replace "`r`n", "`n" } else { "" }
        $old = [regex]::Replace($old, "(?s)# Houseguest \(begin\).*?# Houseguest \(end\)\n?", "")
        if ($old.Length -gt 0 -and -not $old.EndsWith("`n")) { $old += "`n" }
        $add = [IO.File]::ReadAllText((Join-Path $repo "image\snippets\$s")) -replace "`r`n", "`n"
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        [IO.File]::WriteAllText($dst, $old + $add)
    }
}

$cmd = if ($args.Count -gt 0) { "$($args[0])".ToLower() } else { "help" }
$rest = @()      # (an if/else expression would turn a single argument into a string)
if ($args.Count -gt 1) { $rest = @($args[1..($args.Count - 1)]) }
if (-not (Test-VBox) -and @("help", "doctor", "share", "image") -notcontains $cmd -and $cmd -notlike "-*") {
    Stop-Houseguest "VBoxManage not found at $vb (install VirtualBox 7.2, or set VBOX_MSI_INSTALL_PATH to its folder)"
}

try {
switch ($cmd) {
    "setup" {
        $yes = $rest -contains "--yes"
        $dirs = @($rest | Where-Object { $_ -ne "--yes" })
        if ($dirs.Count -lt 1) { Stop-Houseguest "usage: houseguest setup <mkqnximage dir> [--yes]" }
        $dir = [IO.Path]::GetFullPath($dirs[0])
        if (-not $yes) { Assert-CanAsk "houseguest setup" }
        $optFile = Join-Path $dir "local\options"
        if (-not (Test-Path -LiteralPath $optFile)) { Stop-Houseguest "$dir has no local\options (make the VM with mkqnximage --type=vbox first)" }
        # mkqnximage names the VirtualBox VM after the image's host name
        foreach ($l in [IO.File]::ReadAllLines($optFile)) { if ($l -match "^OPT_HOSTNAME='(.+)'$") { if (-not $env:HOUSEGUEST_VM) { $Vm = $Matches[1]; $HgVm = $Vm } } }
        $plainDir = Get-HgPlainPath $dir    # mkqnximage gets the folder without spaces: its short name
        # ask before anything is built or written: an N leaves the VM folder as it was (also a -R that the user
        # added to the houseguestd line, which Install-Image writes again without it; tests\check_setup_no.ps1)
        if (-not $yes) {
            Write-Output "Rebuilding the image's system partition also recreates its data partition: files under /data in the VM are deleted. The VM '$Vm' is stopped first if it runs."
            if (-not (Confirm-Hg "Continue? (y/N)")) { Stop-Houseguest "stopped; nothing was built, and $dir was not changed" 0 }
        }
        Write-Output "building houseguestd"
        $rc = Invoke-InSdp $repo "call `"%HG_DIR%\build.cmd`"" $dir
        if ($rc -ne 0) { Stop-Houseguest "build failed (exit $rc)" }
        Install-Image $dir
        if (Test-Running) {
            # (VBoxManage's progress line, 0%...100%, said nothing about why the VM went off)
            Write-Output "stopping the VM '$Vm' to rebuild its image (houseguest up starts it again)"
            & $vb controlvm $Vm poweroff 2>$null | Out-Null; Start-Sleep -Seconds 2
        }
        $rc = Invoke-InSdp $(if ($plainDir) { $plainDir } else { $dir }) "call mkqnximage --build=s" $dir
        if ($rc -ne 0) { Stop-Houseguest "mkqnximage failed (exit $rc), see its output above$(if (-not $plainDir) { "; the folder '$dir' has a space or a non-ASCII letter and no plain short name: use a VM folder with a plain path like C:\qnxvm" })" }
        $HgSettings.image = $dir
        $HgSettings.vm = $Vm
        # the SDP that just built houseguestd: a later window without qnxsdp-env.bat (doctor, setup, test) finds it
        $sdpDir = Get-HgSdpDir
        if ($sdpDir) { $HgSettings.sdp = $sdpDir }
        # "set HOUSEGUEST_KEY=..." lasts only for that window: keep the key so a new window finds it too
        if ($env:HOUSEGUEST_KEY -and (Test-Path -LiteralPath $env:HOUSEGUEST_KEY -PathType Leaf)) { $HgSettings.key = [IO.Path]::GetFullPath($env:HOUSEGUEST_KEY) }
        Save-HgSettings $HgSettings
        if (-not (Get-VmState)) { Write-Output "note: VirtualBox has no VM named '$Vm' yet; start the image once with mkqnximage --run, or set HOUSEGUEST_VM" }
        Write-Output "done: houseguestd starts with the VM '$Vm', which is off now. Next: houseguest share add <name> <folder>, then houseguest up"
        exit 0
    }
    "share" {
        $sub = if ($rest.Count -gt 0) { "$($rest[0])".ToLower() } else { "list" }
        $list = @($HgSettings.shares)
        switch ($sub) {
            "add" {
                if ($rest.Count -lt 3) { Stop-Houseguest "usage: houseguest share add <name> <folder> [--readonly]" }
                $name = $rest[1]; $ro = $rest -contains "--readonly"
                if ($name -notmatch '^[A-Za-z0-9_.-]+$') { Stop-Houseguest "share names use letters, digits, _ . - only" }
                $path = [IO.Path]::GetFullPath($rest[2]).TrimEnd('\')
                if (-not (Test-Path -LiteralPath $path -PathType Container)) { Stop-Houseguest "$path is not a folder" }
                $list = @($list | Where-Object { $_.name -ne $name }) + @([pscustomobject]@{ name = $name; path = $path; readonly = $ro })
                $HgSettings.shares = $list
                Save-HgSettings $HgSettings
                if (Test-Running) { Add-LiveShare $name $path $ro }
                Write-Output "$path -> /host/$name$(if ($ro) { ' (read-only)' })"
            }
            "rm" {
                if ($rest.Count -lt 2) { Stop-Houseguest "usage: houseguest share rm <name>" }
                $HgSettings.shares = @($list | Where-Object { $_.name -ne $rest[1] })
                Save-HgSettings $HgSettings
                if ((Test-Running) -and @(Get-Shares | Where-Object { $_.Name -eq $rest[1] }).Count -gt 0) { & $vb sharedfolder remove $Vm --name $rest[1] --transient | Out-Null }
                Write-Output "removed /host/$($rest[1])"
            }
            default {
                if ($list.Count -eq 0) { Write-Output "no shares (houseguest share add <name> <folder>)" }
                foreach ($s in $list) { Write-Output ("{0} -> /host/{1}{2}" -f $s.path, $s.name, $(if ($s.readonly) { " (read-only)" } else { "" })) }
            }
        }
        exit 0
    }
    "up" {
        if (-not (Test-VBox)) { Stop-Houseguest "VBoxManage not found (install VirtualBox or set VBOX_MSI_INSTALL_PATH)" }
        $state = Get-VmState
        if (-not $state) { Stop-Houseguest "VirtualBox has no VM named '$Vm' (set HOUSEGUEST_VM or run houseguest setup)" }
        if ($state -ne "running") {
            # flags, an address or jobs saved from the last run (a power-off can keep them) would fool the waits below
            foreach ($n in "/Houseguest/Ready", "/Houseguest/IP", "/VirtualBox/GuestInfo/Net/0/V4/IP", "/Houseguest/RunReady", "/Houseguest/Run",
                           "/Houseguest/Cancel", "/Houseguest/RunDone", "/Houseguest/Clients", "/Houseguest/Pid", "/Houseguest/Status") { & $vb guestproperty unset $Vm $n 2>$null | Out-Null }
            Write-Output "starting $Vm (no window)"
            & $vb startvm $Vm --type headless | Out-Null
            if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not start $Vm" }
        }
        foreach ($s in @($HgSettings.shares)) { Add-LiveShare $s.name $s.path ([bool]$s.readonly) }
        Add-RunShare
        if (-not (Wait-Ready 180)) { Stop-Houseguest "houseguestd did not report ready within 180 s (is it in the image? houseguest setup)" }
        $bad = 0
        foreach ($s in @($HgSettings.shares)) {
            if (Wait-Answers "/host/$($s.name)" 30) { Write-Output "$($s.path) -> /host/$($s.name)" } else { Write-Output "$($s.path) -> /host/$($s.name): QNX cannot read it"; $bad++ }
        }
        if (@($HgSettings.shares).Count -eq 0 -and -not (Wait-Answers "/host" 30)) { $bad++ }
        $d = Get-ClockDiff     # the difference itself is in houseguest status --json and /dev/houseguest
        if ($d -ne $null) { Write-Output ("clock: QNX is {0} with the host" -f $(if ([math]::Abs($d) -lt 100) { "in step" } else { "being brought in step" })) }
        if ($bad -gt 0) { Stop-Houseguest "houseguestd does not answer for every share (try: houseguest restart)" 2 }
        # with a cable connected, give DHCP a little time (houseguestd usually starts first)
        $cable = @(& $vb showvminfo $Vm --machinereadable) -contains 'cableconnected1="on"'
        for ($i = 0; $cable -and $i -lt 30 -and -not (Test-RealIp); $i++) { Start-Sleep -Seconds 1 }
        $ip = Get-HgIp
        Write-Output $(if ($ip) { "ready: QNX at $ip" } else { "ready: QNX has no network address (houseguest run works; houseguest sh needs the network)" })
        exit 0
    }
    "run" {
        Assert-Running
        $c = @($rest)
        if ($c.Count -gt 0 -and $c[0] -eq "--cancel") {
            # every job (also one whose window was closed before it could cancel it)
            & $vb guestproperty set $Vm /Houseguest/Cancel "*" --flags TRANSRESET | Out-Null
            if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not reach the VM '$Vm'" }
            Write-Output "asked houseguestd to stop every command started by houseguest run"
            exit 0
        }
        $viaSsh = $false
        if ($c.Count -gt 0 -and $c[0] -eq "--ssh") { $viaSsh = $true; $c = @($c | Select-Object -Skip 1) }
        if ($c.Count -gt 0 -and $c[0] -eq "--") { $c = @($c | Select-Object -Skip 1) }
        if ($c.Count -lt 1) { Stop-Houseguest "usage: houseguest run [--ssh] [--] <command...>" }
        $where = Get-QnxPath (Get-Location).ProviderPath
        if (-not $where) { [Console]::Error.WriteLine("houseguest: $((Get-Location).ProviderPath) is not in a shared folder, so the command runs in / on QNX (houseguest share add)") }
        $words =(($c | ForEach-Object { $x = "$_"; if ($x -match '^[A-Za-z0-9_./=:,+-]+$') { $x } else { ConvertTo-ShQuote $x } }) -join ' ')
        if (-not $viaSsh -and (Get-Prop "/Houseguest/RunReady") -eq "1") {
            # no network needed: the job goes through a share and a guest property
            exit (Invoke-RunNoNet $(if ($where) { $where } else { "/" }) "exec $words")
        }
        $line = ""
        if ($where) { $line = "cd $(ConvertTo-ShQuote $where) && " }
        $line += "exec $words"
        $a = Get-SshArgs (Get-Ip)
        & ssh.exe @a $line
        exit $LASTEXITCODE
    }
    "sh" {
        Assert-Running
        if ($rest.Count -gt 0) {
            $a = Get-SshArgs (Get-Ip)
            & ssh.exe @a ($rest -join ' ')
        } else {
            $a = Get-SshArgs (Get-Ip) -Tty
            & ssh.exe @a
        }
        exit $LASTEXITCODE
    }
    "status" {
        $json = $rest -contains "--json"
        $st = [ordered]@{ vm = $Vm; vm_state = (Get-VmState); houseguestd = "not running"; answers = $false; run = $null; address = $null;
                          qnx = $null; version = $null; clock_ms = $null; shares = @() }
        if ($st.vm_state -eq "running") {
            $st.address = Get-HgIp
            $st.version = Get-Prop "/Houseguest/Version"
            $st.qnx = "$(Get-Prop '/VirtualBox/GuestInfo/OS/Product') $(Get-Prop '/VirtualBox/GuestInfo/OS/Release')".Trim()
            if ((Get-Prop "/Houseguest/Ready") -eq "1") { $st.houseguestd = "ready" }
            if ($st.houseguestd -eq "ready" -or $st.address) {
                $st.answers = Test-Answers "/host"
                if ($st.answers) {
                    $st.houseguestd = "ready"
                    $dev = @(Invoke-QnxQuiet "grep -e '^clock ' -e '^run ' /dev/houseguest")
                    $st.clock_ms = Get-ClockDiff $dev
                    $st.run = Get-RunState $dev       # (tests\check_status_run.ps1)
                } elseif ($st.houseguestd -eq "ready") { $st.houseguestd = "does not answer" }
            }
            $st.shares = @(Get-Shares | Where-Object { $_.Name -ne "hg-run" } | ForEach-Object { [ordered]@{ name = $_.Name; path = $_.Path } })
        }
        if ($json) { $st | ConvertTo-Json -Depth 4 }
        else {
            Write-Output "vm          $($st.vm) ($($st.vm_state))"
            Write-Output "houseguestd $($st.houseguestd)$(if ($st.version) { " $($st.version)" })"
            if ($st.run -and $st.run -ne "on") { Write-Output "run         $($st.run): houseguest run uses ssh" }
            if ($st.address) { Write-Output "address     $($st.address)" }
            if ($st.qnx) { Write-Output "qnx         $($st.qnx)" }
            if ($st.clock_ms -ne $null) { Write-Output "clock       $(if ([math]::Abs($st.clock_ms) -lt 100) { 'in step with the host' } else { 'being brought in step' })" }
            foreach ($s in $st.shares) { Write-Output "share       $($s.path) -> /host/$($s.name)" }
            if ($st.houseguestd -eq "does not answer") { Write-Output "houseguestd does not answer (the ready flag may be left over; try: houseguest restart)" }
        }
        if ($st.vm_state -ne "running") { exit 3 }
        if (-not $st.answers) { exit 2 }
        exit 0
    }
    "doctor" {
        $script:bad = 0
        function Show-Check([bool]$ok, [string]$what, [string]$fix) {
            if ($ok) { Write-Output "ok    $what" } else { Write-Output "FIX   $what -> $fix"; $script:bad++ }
        }
        $hasVb = Test-VBox
        Show-Check $hasVb "VBoxManage ($vb)" "install VirtualBox 7.2 or set VBOX_MSI_INSTALL_PATH to its folder"
        try { if ((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).HypervisorPresent) { Write-Output "note  a hypervisor runs under Windows (Hyper-V, WSL2 or memory integrity): VirtualBox then runs on top of it, which Houseguest was not tested with" } } catch { }
        if ($hasVb) {
            $ver = (& $vb --version 2>$null) -join ''
            Show-Check ($ver -like '7.*') "VirtualBox $ver (tested with 7.2.22)" "use VirtualBox 7.2"
            $state = Get-VmState
            Show-Check ([bool]$state) "VM '$Vm' exists" "make it with mkqnximage --type=vbox, or set HOUSEGUEST_VM"
            if ($state) {
                $info = @(& $vb showvminfo $Vm --machinereadable)
                $net = $null
                foreach ($l in $info) { if ($l -match '^hostonlyadapter1="(.*)"$') { $net = $Matches[1] } }
                Show-Check ([bool]$net) "network adapter 1 is host-only" "mkqnximage sets this up; or VBoxManage modifyvm $Vm --nic1 hostonly"
                if ($net) {
                    $dh = (@(& $vb list dhcpservers) -join "`n")
                    Show-Check ($dh -match [regex]::Escape($net)) "DHCP server on '$net'" "add one for that network (VirtualBox Manager > Network > Host-only Networks)"
                }
            }
        }
        $sdp = Find-Sdp
        Show-Check ([bool]$sdp) "QNX SDP 8.0 ($(if ($sdp -eq 'env') { 'environment' } elseif ($sdp) { $sdp } else { 'not found' }))" "run qnxsdp-env.bat, or set QNX_SDP to the SDP folder"
        # setup and test call the SDP's qnxsdp-env.bat themselves; the user's own qcc needs it in the window
        if ($sdp -and $sdp -ne 'env' -and -not (Get-Command qcc -ErrorAction SilentlyContinue)) { Write-Output "note  qcc is not on this window's PATH: run `"$sdp\qnxsdp-env.bat`" before you build your own programs here" }
        $shf = Join-Path $repo "tests\qnx_rw.sh"
        if (Test-Path $shf) { Show-Check (-not ([IO.File]::ReadAllText($shf).Contains("`r`n"))) "shell scripts have LF line endings" "clone again; the repository's .gitattributes keeps them LF" }
        Show-Check ([bool](Get-Command ssh.exe -ErrorAction SilentlyContinue)) "ssh.exe (Windows OpenSSH client)" "Settings > Apps > Optional features > OpenSSH Client"
        Show-Check (Test-Path $HgKey) "ssh key $HgKey" "set HOUSEGUEST_KEY to the private key whose .pub was given to mkqnximage --ssh-ident"
        if ($hasVb -and (Test-Running)) {
            $ready = (Get-Prop "/Houseguest/Ready") -eq "1"
            Show-Check $ready "houseguestd reports ready" "houseguest setup <mkqnximage dir> puts it into the image; or houseguest restart"
            if ($ready -and (Test-Path $HgKey)) { Show-Check (Test-Answers "/host") "QNX reads /host" "houseguest restart" }
        } else { Write-Output "skip  houseguestd checks: the VM is not running (houseguest up)" }
        exit $script:bad
    }
    "down" {
        $state = Get-VmState
        if (-not $state) { Stop-Houseguest "VirtualBox has no VM named '$Vm' (set HOUSEGUEST_VM or run houseguest setup)" }
        if ($state -eq "running") {
            # the QNX image does not answer the ACPI power button: write the disks out, then power off
            $null = Invoke-QnxQuiet "sync; sync; echo synced"
            & $vb controlvm $Vm poweroff 2>$null | Out-Null
            $state = Get-VmState
        }
        if ($state -eq "running") { Stop-Houseguest "the VM '$Vm' is still running" }
        Write-Output "the VM '$Vm' is $(if ($state -eq 'poweroff' -or $state -eq 'aborted') { 'off' } else { $state })"
        exit 0
    }
    "test" {
        $yes = $rest -contains "--yes"
        Write-Output "houseguest test builds the test programs and copies them to /data/home/root on the VM '$Vm' (ssh),"
        Write-Output "then runs tests\run_rw.ps1 and tests\run_break.ps1. They share folders under tests\work, stop and"
        Write-Output "restart houseguestd many times, move the QNX clock, reset the VM 10 times and unplug its network"
        Write-Output "cable for a while (it is plugged back in at the end, also after a failure). Logs: tests\results."
        Write-Output "Your shares are put back on the VM at the end."
        if (-not $yes) {
            Assert-CanAsk "houseguest test"
            if (-not (Confirm-Hg "Continue? (y/N)")) { Stop-Houseguest "stopped; nothing was run" 0 }
        }
        # the scripts compile helpers with Add-Type, which a TEMP with some letters breaks (Use-HgPlainTemp; it
        # sets TEMP, TMP and TMPDIR of this process, which the scripts inherit). Before Assert-Running, so that
        # tests\check_temp.ps1 sees the note from this very command with a VM that does not exist
        $note = Use-HgPlainTemp $repo "$($HgSettings.image)"
        if ($note) { Write-Output $note }
        Assert-Running
        # build.cmd and the doctor checks read QNX_SDP: in a window without qnxsdp-env.bat, pass the saved folder
        $sdp = Find-Sdp
        # the head of each test log says where the SDP came from (tests\lib.ps1), before QNX_SDP is set here
        # (the same order as Find-Sdp and Get-HgSdpDir: this window's SDP environment, QNX_SDP, QNX_TARGET, the settings)
        $env:HG_SDP_FROM = ""
        if ($sdp -eq "env") { $env:HG_SDP_FROM = "qnxsdp-env.bat" }
        elseif ($sdp -and $env:QNX_SDP) { $env:HG_SDP_FROM = "QNX_SDP" }
        elseif ($sdp -and $sdp -ne "$($HgSettings.sdp)") { $env:HG_SDP_FROM = "qnxsdp-env.bat" }
        elseif ($sdp) { $env:HG_SDP_FROM = "the settings" }
        if ($sdp -and $sdp -ne "env") { $env:QNX_SDP = $sdp }
        & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo "tools\dev-deploy.ps1") -NoStart
        if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not build or copy the test programs (exit $LASTEXITCODE)" }
        $rc = 0
        try {
            # -Vm: the scripts use their own settings folder, which names no VM; they stop if it is not this one
            foreach ($t in "run_rw.ps1", "run_break.ps1") {
                & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo "tests\$t") -Vm $Vm
                if ($LASTEXITCODE -ne 0) { $rc = 1 }
            }
        } finally {
            # the tests leave their own shares (and their own hg-run folder) on the VM: put the user's back
            if (Test-Running) {
                $mine = @(@($HgSettings.shares) | ForEach-Object { $_.name })
                foreach ($n in "hgtest", "hgro", "hgup", "jpshare") {
                    if ($mine -notcontains $n -and @(Get-Shares | Where-Object { $_.Name -eq $n }).Count -gt 0) { & $vb sharedfolder remove $Vm --name $n --transient 2>$null | Out-Null }
                }
                foreach ($s in @($HgSettings.shares)) { Add-LiveShare $s.name $s.path ([bool]$s.readonly) }
                Add-RunShare
                Write-Output "your shares are back: $(if ($mine.Count -gt 0) { ($mine | ForEach-Object { "/host/$_" }) -join ', ' } else { 'none in the settings' })"
            }
        }
        exit $rc
    }
    "restart" {
        Assert-Running
        $line = 'slay -f houseguestd > /dev/null 2>&1; sleep 1; p=$(which houseguestd 2>/dev/null); ${p:-/data/home/root/houseguestd}'
        $a = Get-SshArgs (Get-Ip)
        & ssh.exe @a $line
        if ($LASTEXITCODE -ne 0) { Stop-Houseguest "houseguestd did not start (exit $LASTEXITCODE)" }
        if (-not (Wait-Ready 30)) { Stop-Houseguest "houseguestd did not report ready" }
        if (-not (Test-Answers "/host")) { Stop-Houseguest "houseguestd started but /host does not answer" 2 }
        exit 0
    }
    "image" {
        # the install step of setup without rebuilding (for people who run mkqnximage themselves)
        if ($rest.Count -lt 1) { Stop-Houseguest "usage: houseguest image <mkqnximage dir>" }
        Install-Image ([IO.Path]::GetFullPath($rest[0]))
        Write-Output "houseguestd added to $($rest[0])\local. Rebuild the system partition there: mkqnximage --build=s"
        exit 0
    }
    default {
        Get-Content $PSCommandPath | Select-Object -Skip 3 -First 17 | ForEach-Object { $_ -replace '^# ?', '' }
        Write-Output ""
        Write-Output "Settings: $HgSettingsFile"
        Write-Output "Environment variables win over the settings:"
        foreach ($k in $HgEnvVars.Keys) { Write-Output ("  {0,-22}{1}" -f $k, $HgEnvVars[$k]) }
        exit $(if ($cmd -eq "help") { 0 } else { 1 })
    }
}
} finally {
    if ($HgOldEncoding) { try { [Console]::OutputEncoding = $HgOldEncoding } catch { } }   # leave the console as we found it
}
