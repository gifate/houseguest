# Houseguest: the Windows command and the ways things break (Windows PowerShell 5.1).
# Needs: the VM running with houseguestd in its image (houseguest setup), the programs in $GuestBin
# (tools\dev-deploy.ps1 -NoStart) and HOUSEGUEST_KEY (see host\common.ps1). Uses its own settings in
# tests\work\home, shares tests\work\share-up as "hgup", moves the QNX clock, kills houseguestd and
# resets the VM $Resets times. Every result is a PASS or FAIL line (same rules as run_rw.ps1).
param([string]$Work = (Join-Path $PSScriptRoot "work\share-up"), [string]$GuestBin = "/data/home/root",
      [int]$Resets = 10)
$ErrorActionPreference = "Stop"
$env:HOUSEGUEST_HOME = Join-Path $PSScriptRoot "work\home"
$root = Split-Path $PSScriptRoot -Parent
$t = $Work
$Expected = 40
$log = New-Object System.Collections.Generic.List[string]
. (Join-Path $PSScriptRoot "lib.ps1")
$gw = Join-Path $root "host\houseguest.cmd"

# run houseguest.cmd in folder $dir: exit status, stdout and stderr apart (UTF-8)
function Invoke-HgIn([string]$dir, [string[]]$a, [hashtable]$envs = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c `"`"$gw`" " + (($a | ForEach-Object { if ($_ -match '[\s"&|<>^]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ') + "`""
    $psi.WorkingDirectory = $dir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in $envs.Keys) { $psi.EnvironmentVariables[$k] = $envs[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    $err = @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
    [pscustomobject]@{ Rc = $p.ExitCode; Out = $out; Err = $err; Text = (($out + $err) -join ' | ') }
}
function Invoke-Houseguest { Invoke-HgIn $Work $args }
# run houseguest.cmd and note when each stdout line arrived (seconds from the start)
function Invoke-HgTimed([string]$dir, [string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c `"`"$gw`" " + (($a | ForEach-Object { if ($_ -match '[\s"&|<>^;]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ') + "`""
    $psi.WorkingDirectory = $dir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $lines = @()
    while (($l = $p.StandardOutput.ReadLine()) -ne $null) { $lines += [pscustomobject]@{ T = $sw.Elapsed.TotalSeconds; Line = $l } }
    $p.WaitForExit()
    [pscustomobject]@{ Rc = $p.ExitCode; Lines = $lines; Total = $sw.Elapsed.TotalSeconds }
}
function Get-Prop([string]$name) { return Get-HgProp $name }
# QNX clock minus host clock, in ms (hgprobe reads the host time through the VMMDev)
function Get-ClockDiff {
    $o = @(Invoke-Qnx "$GuestBin/hgprobe time 2>&1") -join ' '
    if ($o -match 'guest - host = (-?\d+) ms') { return [int]$Matches[1] }
    return $null
}
function Wait-Until([scriptblock]$cond, [int]$seconds) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        if (& $cond) { return [math]::Round($sw.Elapsed.TotalSeconds, 1) }
        Start-Sleep -Milliseconds 500
    }
    return $null
}
function Test-Rename([string]$f) {
    try { Rename-Item $f "$f.moved" -ErrorAction Stop; Rename-Item "$f.moved" (Split-Path $f -Leaf); return $true } catch { return $false }
}

try {
    if (Test-Path $env:HOUSEGUEST_HOME) { Remove-Item -Recurse -Force $env:HOUSEGUEST_HOME }
    if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
    New-Item -ItemType Directory -Force (Join-Path $Work "bin"), (Join-Path $Work "app") | Out-Null
    $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
    [IO.File]::WriteAllText((Join-Path $Work "hello.txt"), "hello $token`n")
    Copy-Item (Join-Path $root "out\hgprobe") (Join-Path $Work "bin\hgprobe")
    [IO.File]::WriteAllText((Join-Path $Work "lines.txt"), ((1..100000 | ForEach-Object { "line $_" }) -join "`n") + "`n")
    if (@(Get-HgShares | Where-Object { $_.Name -eq 'hgup' }).Count -gt 0) { & $vb sharedfolder remove $HgVm --name hgup --transient }

    # --- the Windows command
    $r = Invoke-Houseguest share add hgup $Work
    $r2 = Invoke-Houseguest share list
    if ($r.Rc -eq 0 -and $r2.Text -match '-> /host/hgup') { Add-Result "PASS houseguest share add keeps the folder in the settings" } else { Add-Result "FAIL share add: $($r.Text) / $($r2.Text)" }
    $r = Invoke-Houseguest up
    if ($r.Rc -eq 0 -and $r.Text -match '-> /host/hgup' -and $r.Text -match 'clock: QNX is in step' -and $r.Text -match 'ready: QNX at') { Add-Result "PASS houseguest up shares the folder, finds houseguestd ready and the clock in step" }
    else { Add-Result "FAIL houseguest up: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r.Text -match $token) { Add-Result "PASS a file saved on Windows is read on QNX" } else { Add-Result "FAIL QNX read: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgIn (Join-Path $Work "bin") @("run", "./hgprobe", "info")
    if ($r.Rc -eq 0 -and $r.Text -match 'VMMDev bdf=') { Add-Result "PASS houseguest run starts a program from the Windows folder it is in, no copy" } else { Add-Result "FAIL houseguest run: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgIn (Join-Path $Work "app") @("run", "pwd")
    if ($r.Rc -eq 0 -and @($r.Out)[-1] -eq '/host/hgup/app') { Add-Result "PASS houseguest run works in the matching folder under /host (/host/hgup/app)" } else { Add-Result "FAIL run in folder: $($r.Text)" }
    $r = Invoke-HgIn $Work @("run", "--", "sh", "-c", "echo to-out; echo to-err 1>&2; exit 7")
    if ($r.Rc -eq 7 -and ($r.Out -contains 'to-out') -and ($r.Err -contains 'to-err') -and -not ($r.Out -contains 'to-err')) { Add-Result "PASS houseguest run keeps stdout and stderr apart and returns the exit status (7)" }
    else { Add-Result "FAIL run out/err/status: rc=$($r.Rc) out=$($r.Out -join ',') err=$($r.Err -join ',')" }
    $r = Invoke-HgIn $Work @("run", "cat", "lines.txt")
    if ($r.Rc -eq 0 -and $r.Out.Count -eq 100000 -and $r.Out[-1] -eq 'line 100000') { Add-Result "PASS houseguest run passes 100,000 lines of output through" } else { Add-Result "FAIL long output: rc=$($r.Rc) lines=$($r.Out.Count) last='$(@($r.Out)[-1])'" }
    $jp = -join ([char[]](0x65E5, 0x672C, 0x8A9E))
    [IO.File]::WriteAllText((Join-Path $Work "jp.txt"), "$jp`n", (New-Object Text.UTF8Encoding($false)))
    $r = Invoke-HgIn $Work @("run", "cat", "jp.txt")
    if ($r.Rc -eq 0 -and @($r.Out)[0] -eq $jp) { Add-Result "PASS houseguest run shows Japanese output unchanged" } else { Add-Result "FAIL Japanese output: '$(@($r.Out)[0])'" }
    $r = Invoke-HgIn $Work @("run", "--ssh", "uname", "-s")
    if ($r.Rc -eq 0 -and @($r.Out)[-1] -eq 'QNX') { Add-Result "PASS houseguest run --ssh still works over the network" } else { Add-Result "FAIL run --ssh: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgTimed $Work @("run", "--", "sh", "-c", "echo first; sleep 3; echo second")
    $first = @($r.Lines | Where-Object { $_.Line -eq 'first' })
    if ($r.Rc -eq 0 -and $first.Count -eq 1 -and $first[0].T -lt ($r.Total - 2) -and @($r.Lines | Where-Object { $_.Line -eq 'second' }).Count -eq 1) {
        Add-Result "PASS output reaches Windows while the command still runs (first line after $([math]::Round($first[0].T, 1)) s of $([math]::Round($r.Total, 1)) s)"
    } else { Add-Result "FAIL streaming: rc=$($r.Rc) first at $(@($first)[0].T) of $($r.Total) s" }
    # Ctrl+C on Windows sets /Houseguest/Cancel: the guest stops the job's process group (SIGINT -> 130)
    $runDir = Join-Path $env:HOUSEGUEST_HOME "run"
    $cid = "cancel" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    [IO.File]::WriteAllText((Join-Path $runDir "jobs\$cid.job"), "/`nsleep 30`n", (New-Object Text.UTF8Encoding($false)))
    & $vb guestproperty set $HgVm /Houseguest/Run $cid --flags TRANSRESET
    Start-Sleep -Seconds 2
    & $vb guestproperty set $HgVm /Houseguest/Cancel $cid --flags TRANSRESET
    $secs = Wait-Until { (Get-Prop "/Houseguest/RunDone") -like "$cid *" } 10
    $done = Get-Prop "/Houseguest/RunDone"
    if ($secs -ne $null -and $done -eq "$cid 130") { Add-Result "PASS a cancelled job stops at once (status 130 after $secs s)" } else { Add-Result "FAIL cancel: '$done' after $secs s" }
    Remove-Item (Join-Path $runDir "jobs\$cid.job"), (Join-Path $runDir "out\$cid.*") -Force -ErrorAction SilentlyContinue
    $r = Invoke-Houseguest run hgprobe-not-here
    if ($r.Rc -ne 0) { Add-Result "PASS houseguest run of a missing program fails (exit $($r.Rc))" } else { Add-Result "FAIL missing program returned 0" }
    $r = Invoke-Houseguest sh "echo log-$token >> /host/hgup/qnx.log"
    $lf = Join-Path $Work "qnx.log"
    if ((Test-Path $lf) -and ([IO.File]::ReadAllText($lf) -match "log-$token")) { Add-Result "PASS a log written on QNX appears on Windows" } else { Add-Result "FAIL QNX log not on Windows (rc=$($r.Rc))" }
    $r = Invoke-Houseguest status
    $ip = Get-Prop "/Houseguest/IP"
    if ($r.Rc -eq 0 -and $r.Text -match 'houseguestd ready' -and $r.Text -match "address\s+$([regex]::Escape($ip))" -and $r.Text -match 'qnx\s+QNX 8' -and $r.Text -match 'in step with the host') {
        Add-Result "PASS houseguest status: ready, address $ip, QNX 8, clock in step"
    } else { Add-Result "FAIL houseguest status: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest status --json
    $j = $null; try { $j = ($r.Out -join "`n") | ConvertFrom-Json } catch { }
    if ($r.Rc -eq 0 -and $j -and $j.houseguestd -eq 'ready' -and $j.answers -eq $true -and $j.address -eq $ip) { Add-Result "PASS houseguest status --json is valid JSON with the same facts" } else { Add-Result "FAIL status --json: $($r.Text)" }
    $r = Invoke-Houseguest sh "df -k /host/hgup"
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Work))
    $kb = $null; foreach ($l in $r.Out) { if ($l -match '^/host/hgup\s+(\d+)\s') { $kb = [double]$Matches[1] } }
    $want = $drive.TotalSize / 1024
    if ($kb -and [math]::Abs($kb - $want) -le $want * 0.01) { Add-Result "PASS df on QNX shows the size of the Windows drive ($([math]::Round($kb / 1MB)) GB)" }
    else { Add-Result "FAIL df: QNX $kb KB, Windows $want KB ($($r.Text))" }

    # --- doctor: a good setup, then four broken ones it must name
    $sdpEnv = @{ QNX_SDP = $(if ($env:QNX_SDP) { $env:QNX_SDP } else { "" }) }
    $r = Invoke-HgIn $Work @("doctor") $sdpEnv
    if ($r.Rc -eq 0 -and -not ($r.Text -match 'FIX ')) { Add-Result "PASS houseguest doctor finds nothing wrong in a working setup" } else { Add-Result "FAIL doctor on a good setup: $($r.Text)" }
    $cases = @(
        @{ n = "VBoxManage missing"; e = @{ VBOX_MSI_INSTALL_PATH = "C:\no-virtualbox-here" }; m = 'FIX   VBoxManage' },
        @{ n = "SDP missing"; e = @{ QNX_SDP = "C:\no-sdp-here"; QNX_HOST = ""; QNX_TARGET = "" }; m = 'FIX   QNX SDP' },
        @{ n = "unknown VM"; e = @{ HOUSEGUEST_VM = "no-such-vm" }; m = "FIX   VM 'no-such-vm' exists" },
        @{ n = "ssh key missing"; e = @{ HOUSEGUEST_KEY = "C:\no-key-here" }; m = 'FIX   ssh key' })
    foreach ($c in $cases) {
        $envs = $sdpEnv.Clone(); foreach ($k in $c.e.Keys) { $envs[$k] = $c.e[$k] }
        $r = Invoke-HgIn $Work @("doctor") $envs
        if ($r.Rc -ne 0 -and $r.Text -match [regex]::Escape($c.m)) { Add-Result "PASS houseguest doctor names the problem: $($c.n)" } else { Add-Result "FAIL doctor did not name '$($c.n)': rc=$($r.Rc) $($r.Text)" }
    }

    # --- SIGTERM: /host goes away and the host is told "stopped"; restart brings it back
    Invoke-Guest 'slay houseguestd > /dev/null 2>&1; sleep 2; ls /host > /dev/null 2>&1 && echo INFO host-still-there; true'
    $st = Get-Prop "/Houseguest/Status"
    $gone = -not ($log | Select-Object -Last 3 | Where-Object { $_ -match 'host-still-there' })
    if ($st -eq 'stopped' -and $gone -and -not (Get-Prop "/Houseguest/Ready")) { Add-Result "PASS SIGTERM: /host is detached, the host sees 'stopped' and no ready flag" } else { Add-Result "FAIL SIGTERM: status '$st', /host gone: $gone" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS houseguest restart: serving again" } else { Add-Result "FAIL houseguest restart: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }

    # --- kill -9 of the worker while QNX holds a file open: the supervisor starts a new worker, which
    #     disconnects the old one's host clients, so Windows can rename the file again
    $hf = Join-Path $Work "hello.txt"
    Invoke-Guest '( sleep 30 < /host/hgup/hello.txt > /dev/null 2>&1 & ); sleep 1; true'
    $held = -not (Test-Rename $hf)
    $pid0 = Get-Prop "/Houseguest/Pid"
    Invoke-Guest "kill -9 $pid0; true"
    $secs = Wait-Until { $p = Get-Prop "/Houseguest/Pid"; $p -and $p -ne $pid0 -and (Get-Prop "/Houseguest/Ready") -eq "1" } 30
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt; grep '^worker' /dev/houseguest"
    if ($held -and $secs -ne $null -and $r2.Text -match $token -and $r2.Text -match 'restarts 1, clients of a killed run disconnected [1-9]') {
        Add-Result "PASS kill -9 of the worker: a new worker serves again within $secs s and disconnects the old host clients"
    } else { Add-Result "FAIL worker kill -9: file held before=$held, back after $secs s, $($r2.Text)" }
    if (Test-Rename $hf) { Add-Result "PASS after kill -9 Windows can rename the file QNX still had open" } else { Add-Result "FAIL Windows still cannot rename the file after kill -9 and restart" }
    Invoke-Guest 'slay sleep > /dev/null 2>&1; true'

    # --- kill -9 of everything: the property may say ready, houseguest status must not believe it
    Invoke-Guest 'slay -s SIGKILL houseguestd; sleep 1; true'
    $r = Invoke-Houseguest status
    if ($r.Rc -ne 0 -and $r.Text -match 'does not answer') { Add-Result "PASS kill -9 of supervisor and worker: houseguest status says houseguestd does not answer" }
    else { Add-Result "FAIL kill -9 of all: houseguest status rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS houseguest restart after kill -9: serving again" } else { Add-Result "FAIL restart after kill -9: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }

    # --- a share removed while in use, then added back (houseguestd keeps running)
    $r = Invoke-Houseguest share rm hgup
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if ($r.Rc -eq 0 -and $r2.Rc -ne 0 -and $r2.Text -match 'No such file' -and $secs -lt 10) { Add-Result "PASS a removed share fails at once with ENOENT ($secs s), no hang" }
    else { Add-Result "FAIL removed share: rm rc=$($r.Rc), read rc=$($r2.Rc) after $secs s: $($r2.Text)" }
    $r = Invoke-Houseguest share add hgup $Work
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS the share added back works without restarting houseguestd" } else { Add-Result "FAIL share added back: $($r.Text) / $($r2.Text)" }
    $r = Invoke-Houseguest sh "grep '^share changes' /dev/houseguest"
    if ($r.Text -match 'share changes from the host ([0-9]+)' -and [int]$Matches[1] -ge 2) { Add-Result "PASS the host's notice of share changes reached houseguestd ($($Matches[1]) changes)" } else { Add-Result "FAIL share change notices: $($r.Text)" }
    $r = Invoke-Houseguest sh "ls /host | grep -c '^hgup$'"
    if (@($r.Out)[-1] -eq '1') { Add-Result "PASS /host lists the share once" } else { Add-Result "FAIL /host lists hgup $(@($r.Out)[-1]) times" }

    # --- clock: one hour ahead and one hour behind are set back; a difference of 800 ms is slewed (no jump)
    foreach ($ms in 3600000, -3600000) {
        Invoke-Guest "$GuestBin/hgtest clockshift $ms > /dev/null"
        $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 100 } 30
        $dir = if ($ms -gt 0) { "ahead" } else { "behind" }
        if ($secs -ne $null) { Add-Result "PASS a QNX clock one hour $dir is set back to host time within $secs s" } else { Add-Result "FAIL QNX clock one hour ${dir}: still $(Get-ClockDiff) ms off after 30 s" }
    }
    $before = Get-Stats
    Invoke-Guest "$GuestBin/hgtest clockshift -800 > /dev/null"
    $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 100 } 45
    $after = Get-Stats
    if ($secs -ne $null -and $before -and $after -and $after.clock_steps -eq $before.clock_steps -and $after.clock_slews -gt $before.clock_slews) {
        Add-Result "PASS an 800 ms difference is slewed away within $secs s without a jump (slews $($before.clock_slews) -> $($after.clock_slews))"
    } else { Add-Result "FAIL slew: secs=$secs diff=$(Get-ClockDiff) steps $($before.clock_steps)->$($after.clock_steps) slews $($before.clock_slews)->$($after.clock_slews)" }

    # --- an HGCM request the host keeps waiting is given up: the cancel frees it, the connection still works
    Invoke-Guest "$GuestBin/hgprobe hgcm-timeout 1000"

    # --- VM resets: the ready flag goes with the reset, houseguestd starts by itself and serves the share
    $ok = 0; $cleared = 0; $times = @()
    for ($i = 1; $i -le $Resets; $i++) {
        & $vb controlvm $HgVm reset | Out-Null
        if (-not (Get-Prop "/Houseguest/Ready")) { $cleared++ }
        $secs = Wait-Until { (Get-Prop "/Houseguest/Ready") -eq '1' -and (Get-Prop "/Houseguest/IP") } 180
        if ($secs -eq $null) { Add-Result "INFO reset $i/${Resets}: no 'ready' within 180 s"; continue }
        $r = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
        if ($r.Text -match $token) { $ok++; $times += $secs } else { Add-Result "INFO reset $i/${Resets}: ready after $secs s but: $($r.Text)" }
    }
    if ($cleared -eq $Resets) { Add-Result "PASS the ready flag is gone right after each reset ($cleared/$Resets)" } else { Add-Result "FAIL the ready flag survived $($Resets - $cleared) resets" }
    if ($ok -eq $Resets) { Add-Result "PASS houseguestd came up by itself after $ok/$Resets VM resets" } else { Add-Result "FAIL houseguestd served after only $ok/$Resets VM resets" }

    # --- no network: unplug the VM's cable, start it, use it, plug it back
    $null = Invoke-Houseguest down
    & $vb modifyvm $HgVm --cableconnected1 off
    $r = Invoke-Houseguest up
    if ($r.Rc -eq 0 -and $r.Text -match '-> /host/hgup' -and $r.Text -match 'ready: QNX') { Add-Result "PASS houseguest up works with the network cable unplugged" } else { Add-Result "FAIL up without network: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgIn $Work @("run", "cat", "hello.txt")
    $r2 = Invoke-HgIn $Work @("run", "--", "sh", "-c", "ifconfig | grep -c 'inet 192.168.'")
    if ($r.Rc -eq 0 -and $r.Text -match $token -and @($r2.Out)[-1] -eq '0') { Add-Result "PASS houseguest run works with no network (QNX has no host-only address)" } else { Add-Result "FAIL run without network: $($r.Text) / $($r2.Text)" }
    $null = Invoke-Houseguest down
    & $vb modifyvm $HgVm --cableconnected1 on
    $r = Invoke-Houseguest up
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS with the cable back, the address returns and ssh works again" } else { Add-Result "FAIL network back: $($r.Text) / $($r2.Text)" }
} catch {
    Add-Result ("FAIL script error: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
}
Complete-Log (Join-Path $root ("tests\results\" + (Get-Date -Format 'yyyyMMdd-HHmm') + "-break.log"))
