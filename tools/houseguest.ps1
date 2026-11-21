# houseguest - Windows side of Houseguest (shared folders and guest services for QNX 8.0 on VirtualBox)
# Windows PowerShell 5.1. SPDX-License-Identifier: MIT
#
#   houseguest up [folder] [-Name share]       start the VM if needed, share the folder (default: here),
#                                           wait for houseguestd, check that QNX sees the folder
#   houseguest run <file> [args...]            run a program that sits in a shared folder, on QNX (no copy)
#   houseguest sh "<command>"                  run a shell command on QNX
#   houseguest status                          houseguestd's state (exit 0 only if it answers)
#   houseguest share <folder> [-Name share] [-ReadOnly]   share another folder while the VM runs
#   houseguest unshare <share>
#   houseguest restart                         restart houseguestd on QNX
#   houseguest image <mkqnximage dir>          put houseguestd into a mkqnximage VirtualBox image
#                                           (then rebuild its system partition: mkqnximage --build=s)
#   houseguest down                            shut the VM down
#
# Settings (environment variables): HOUSEGUEST_VM (VM name, default qnxvm), HOUSEGUEST_KEY (ssh private key,
# default %USERPROFILE%\.ssh\id_ed25519, the key given to mkqnximage --ssh-ident), HOUSEGUEST_USER (default
# root), HOUSEGUEST_SSH_OPTS (more ssh options). The VM's address comes from houseguestd (/Houseguest/IP).
$ErrorActionPreference = "Continue"
$Vm = if ($env:HOUSEGUEST_VM) { $env:HOUSEGUEST_VM } else { "qnxvm" }
$Key = if ($env:HOUSEGUEST_KEY) { $env:HOUSEGUEST_KEY } else { Join-Path $HOME ".ssh\id_ed25519" }
$User = if ($env:HOUSEGUEST_USER) { $env:HOUSEGUEST_USER } else { "root" }
$vbDir = if ($env:VBOX_MSI_INSTALL_PATH) { $env:VBOX_MSI_INSTALL_PATH } else { "C:\Program Files\Oracle\VirtualBox" }
$vb = Join-Path $vbDir "VBoxManage.exe"
$stateDir = Join-Path $env:LOCALAPPDATA "houseguest"
$repo = Split-Path $PSScriptRoot -Parent

function Stop-Houseguest([string]$msg, [int]$code = 1) { [Console]::Error.WriteLine("houseguest: $msg"); exit $code }

function Get-Prop([string]$name) {
    $v = @(& $vb guestproperty get $Vm $name) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
    if ($v) { return $v.Substring(7) }
    return $null
}

function Test-Running {
    $info = @(& $vb showvminfo $Vm --machinereadable)
    if ($LASTEXITCODE -ne 0) { Stop-Houseguest "VirtualBox has no VM named '$Vm' (set HOUSEGUEST_VM)" }
    return [bool]($info -match '^VMState="running"')
}

# shares of the VM: permanent and transient
function Get-Shares {
    $info = @(& $vb showvminfo $Vm --machinereadable)
    $names = @{}; $paths = @{}
    foreach ($l in $info) {
        if ($l -match '^SharedFolderName(\w+Mapping\d+)="(.*)"$') { $names[$Matches[1]] = $Matches[2] }
        elseif ($l -match '^SharedFolderPath(\w+Mapping\d+)="(.*)"$') { $paths[$Matches[1]] = $Matches[2] -replace '\\\\', '\' }  # written with \\
    }
    foreach ($k in $names.Keys) { [pscustomobject]@{ Name = $names[$k]; Path = $paths[$k] } }
}

function Get-SshArgs([string]$ip) {
    if (-not (Test-Path $Key)) { Stop-Houseguest "no ssh key at $Key (set HOUSEGUEST_KEY)" }
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    $a = @("-i", $Key, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
           "-o", "StrictHostKeyChecking=accept-new", "-o", "HostKeyAlias=houseguest-$Vm",
           "-o", "UserKnownHostsFile=$stateDir\known_hosts",
           # Windows OpenSSH 9.5 and the QNX 8.0 sshd: the default cipher/MAC pair fails ("Corrupted MAC")
           "-c", "aes128-ctr", "-o", "MACs=hmac-sha2-256")
    if ($env:HOUSEGUEST_SSH_OPTS) { $a += ($env:HOUSEGUEST_SSH_OPTS -split ' ' | Where-Object { $_ }) }
    return $a + @("$User@$ip")
}

function Get-Ip {
    $ip = Get-Prop "/Houseguest/IP"
    if (-not $ip) { Stop-Houseguest "no address from houseguestd yet (is it running? try: houseguest status)" }
    return $ip
}

function ConvertTo-ShQuote([string]$s) { return "'" + ($s -replace "'", "'\''") + "'" }

# wait for houseguestd to say ready and give its address
function Wait-Ready([int]$seconds) {
    for ($i = 0; $i -lt $seconds; $i++) {
        $st = Get-Prop "/Houseguest/Status"; $ip = Get-Prop "/Houseguest/IP"
        if ($st -eq "ready" -and $ip) { return $ip }
        Start-Sleep -Seconds 1
    }
    Stop-Houseguest "houseguestd did not report ready within $seconds s (status: $st)"
}

# the status property stays "ready" if houseguestd was killed: ask QNX itself
function Test-Answers([string]$share) {
    $path = if ($share) { "/host/$share" } else { "/host" }
    $a = Get-SshArgs (Get-Ip)
    $out = @(& ssh.exe @a "ls $(ConvertTo-ShQuote $path) > /dev/null && echo houseguest-ok")
    return [bool]($out -contains 'houseguest-ok')
}

function Add-Share([string]$folder, [string]$name, [bool]$ro) {
    $folder = (Resolve-Path -LiteralPath $folder).ProviderPath.TrimEnd('\')
    if (-not $name) { $name = (Split-Path $folder -Leaf) -replace '[^A-Za-z0-9_.-]', '_' }
    $same = Get-Shares | Where-Object { $_.Name -eq $name }
    if ($same) {
        if (@($same | Where-Object { $_.Path.TrimEnd('\') -eq $folder }).Count -gt 0) { return $name }
        Stop-Houseguest "a share named '$name' already points to $(@($same)[0].Path) (use -Name)"
    }
    $a = @("sharedfolder", "add", $Vm, "--name", $name, "--hostpath", $folder, "--transient")
    if ($ro) { $a += "--readonly" }
    & $vb @a
    if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not share $folder" }
    return $name
}

function Split-Options([object[]]$list) {
    $o = @{ Name = $null; ReadOnly = $false; Rest = @() }
    for ($i = 0; $i -lt $list.Count; $i++) {
        switch -Regex ($list[$i]) {
            '^-Name$' { $o.Name = $list[++$i] }
            '^-ReadOnly$' { $o.ReadOnly = $true }
            default { $o.Rest += $list[$i] }
        }
    }
    return $o
}

$cmd = if ($args.Count -gt 0) { "$($args[0])".ToLower() } else { "help" }
$rest = @()      # (an if/else expression would turn a single argument into a string)
if ($args.Count -gt 1) { $rest = @($args[1..($args.Count - 1)]) }

switch ($cmd) {
    "up" {
        $o = Split-Options $rest
        $folder = if ($o.Rest.Count -gt 0) { $o.Rest[0] } else { (Get-Location).ProviderPath }
        if (-not (Test-Running)) {
            Write-Output "starting $Vm (no window)"
            & $vb startvm $Vm --type headless | Out-Null
            if ($LASTEXITCODE -ne 0) { Stop-Houseguest "could not start $Vm" }
        }
        $name = Add-Share $folder $o.Name $o.ReadOnly
        $ip = Wait-Ready 180
        if (-not (Test-Answers $name)) { Stop-Houseguest "houseguestd at $ip does not answer for /host/$name (try: houseguest restart)" 2 }
        Write-Output "ready: QNX at $ip sees $((Resolve-Path -LiteralPath $folder).ProviderPath) as /host/$name"
        exit 0
    }
    "run" {
        if ($rest.Count -lt 1) { Stop-Houseguest "usage: houseguest run <file> [args...]" }
        $full = (Resolve-Path -LiteralPath $rest[0]).ProviderPath
        $hit = Get-Shares | Where-Object { $full.StartsWith($_.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) } |
               Sort-Object { $_.Path.Length } -Descending | Select-Object -First 1
        if (-not $hit) { Stop-Houseguest "$full is not in a shared folder (houseguest up <folder> first)" }
        $rel = $full.Substring($hit.Path.TrimEnd('\').Length + 1) -replace '\\', '/'
        $qp = "/host/$($hit.Name)/$rel"
        $dir = $qp.Substring(0, $qp.LastIndexOf('/'))
        $line = "cd $(ConvertTo-ShQuote $dir) && exec $(ConvertTo-ShQuote $qp)"
        foreach ($x in @($rest | Select-Object -Skip 1)) { $line += " " + (ConvertTo-ShQuote "$x") }
        $a = Get-SshArgs (Get-Ip)
        & ssh.exe @a $line
        exit $LASTEXITCODE
    }
    "sh" {
        if ($rest.Count -lt 1) { Stop-Houseguest 'usage: houseguest sh "<command>"' }
        $a = Get-SshArgs (Get-Ip)
        & ssh.exe @a ($rest -join ' ')
        exit $LASTEXITCODE
    }
    "status" {
        if (-not (Test-Running)) { Write-Output "$Vm is not running"; exit 3 }
        foreach ($p in "Status", "Version", "IP", "Stats") { Write-Output ("{0,-8} {1}" -f $p.ToLower(), (Get-Prop "/Houseguest/$p")) }
        if (-not (Get-Prop "/Houseguest/IP")) { Write-Output "houseguestd has not reported (not started?)"; exit 2 }
        $a = Get-SshArgs (Get-Ip)
        $out = @(& ssh.exe @a "cat /dev/houseguest && ls /host > /dev/null && echo houseguest-ok")
        $out | Where-Object { $_ -ne 'houseguest-ok' } | ForEach-Object { Write-Output "  $_" }
        if ($out -contains 'houseguest-ok') { exit 0 }
        Write-Output "houseguestd does not answer (the status above may be left over; try: houseguest restart)"
        exit 2
    }
    "share" {
        $o = Split-Options $rest
        if ($o.Rest.Count -lt 1) { Stop-Houseguest "usage: houseguest share <folder> [-Name share] [-ReadOnly]" }
        $name = Add-Share $o.Rest[0] $o.Name $o.ReadOnly
        Write-Output "shared as /host/$name"
        exit 0
    }
    "unshare" {
        if ($rest.Count -lt 1) { Stop-Houseguest "usage: houseguest unshare <share>" }
        & $vb sharedfolder remove $Vm --name $rest[0] --transient
        exit $LASTEXITCODE
    }
    "restart" {
        $line = 'slay -f houseguestd > /dev/null 2>&1; sleep 1; p=$(which houseguestd 2>/dev/null); ${p:-/data/home/root/houseguestd}'
        $a = Get-SshArgs (Get-Ip)
        & ssh.exe @a $line
        if ($LASTEXITCODE -ne 0) { Stop-Houseguest "houseguestd did not start (exit $LASTEXITCODE)" }
        $null = Wait-Ready 30
        if (-not (Test-Answers $null)) { Stop-Houseguest "houseguestd started but /host does not answer" 2 }
        exit 0
    }
    "image" {
        if ($rest.Count -lt 1) { Stop-Houseguest "usage: houseguest image <mkqnximage dir>" }
        $ErrorActionPreference = "Stop"
        $dir = (Resolve-Path -LiteralPath $rest[0]).ProviderPath
        if (-not (Test-Path (Join-Path $dir "local\options"))) { Stop-Houseguest "$dir has no local\options (not a mkqnximage directory?)" }
        $bin = Join-Path $dir "local\houseguest"
        New-Item -ItemType Directory -Force $bin | Out-Null
        foreach ($f in "houseguestd", "hgprobe") {
            $src = Join-Path $repo "out\$f"
            if (-not (Test-Path $src)) { Stop-Houseguest "$src is missing (run build.cmd first)" }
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
        Write-Output "houseguestd added to $dir\local. Rebuild the system partition there: mkqnximage --build=s"
        exit 0
    }
    "down" {
        if (-not (Test-Running)) { exit 0 }
        & $vb controlvm $Vm acpipowerbutton 2>$null | Out-Null
        for ($i = 0; $i -lt 30 -and (Test-Running); $i++) { Start-Sleep -Seconds 1 }
        if (Test-Running) { & $vb controlvm $Vm poweroff | Out-Null }
        exit 0
    }
    default {
        Get-Content $PSCommandPath | Select-Object -Skip 1 -First 18 | ForEach-Object { $_ -replace '^# ?', '' }
        exit $(if ($cmd -eq "help") { 0 } else { 1 })
    }
}
