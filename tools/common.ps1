# Shared by houseguest.ps1, dev-deploy.ps1 and the tests (dot-source it). Windows PowerShell 5.1.
# SPDX-License-Identifier: MIT
#
# Settings (environment variables):
#   HOUSEGUEST_VM        VirtualBox VM name (default qnxvm)
#   HOUSEGUEST_KEY       ssh private key for the QNX user (default %USERPROFILE%\.ssh\id_ed25519,
#                     the key whose .pub was given to mkqnximage --ssh-ident)
#   HOUSEGUEST_USER      user on QNX (default root)
#   HOUSEGUEST_IP        the VM's address; only needed before houseguestd has run once (it publishes /Houseguest/IP)
#   HOUSEGUEST_SSH_OPTS  more ssh options, separated by spaces
$HgVm = if ($env:HOUSEGUEST_VM) { $env:HOUSEGUEST_VM } else { "qnxvm" }
$HgKey = if ($env:HOUSEGUEST_KEY) { $env:HOUSEGUEST_KEY } else { Join-Path $HOME ".ssh\id_ed25519" }
$HgUser = if ($env:HOUSEGUEST_USER) { $env:HOUSEGUEST_USER } else { "root" }
$HgVBox = Join-Path $(if ($env:VBOX_MSI_INSTALL_PATH) { $env:VBOX_MSI_INSTALL_PATH } else { "C:\Program Files\Oracle\VirtualBox" }) "VBoxManage.exe"
$HgState = Join-Path $env:LOCALAPPDATA "houseguest"

function Get-HgProp([string]$name) {
    $v = @(& $HgVBox guestproperty get $HgVm $name) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
    if ($v) { return $v.Substring(7) }
    return $null
}

function Get-HgIp {
    if ($env:HOUSEGUEST_IP) { return $env:HOUSEGUEST_IP }
    return Get-HgProp "/Houseguest/IP"
}

# ssh/scp options (without the user@host part)
function Get-HgSshOpts {
    New-Item -ItemType Directory -Force $HgState | Out-Null
    $a = @("-i", $HgKey, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
           "-o", "StrictHostKeyChecking=accept-new", "-o", "HostKeyAlias=houseguest-$HgVm",
           "-o", "UserKnownHostsFile=$HgState\known_hosts",
           # Windows OpenSSH 9.5 with the QNX 8.0 sshd: the default cipher/MAC pair fails ("Corrupted MAC")
           "-c", "aes128-ctr", "-o", "MACs=hmac-sha2-256")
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
