# Houseguest: the Windows command and the ways things break (Windows PowerShell 5.1).
# Needs: the VM running, the programs in /data/home/root (tools\dev-deploy.ps1 -NoStart) and, for the
# reset test, an image made with "houseguest image" (houseguestd starts by itself at boot).
#   houseguest up / run / sh / status / share / unshare / restart from Windows
#   SIGTERM and kill -9 of houseguestd, a share removed and added back, clock jumps, VM resets
# Every result is a PASS or FAIL line (same rules as run_rw.ps1). Writes tests\last_break.log
param([string]$Work = "C:\Users\you\qnxvm\share-up", [int]$Resets = 10)
$ErrorActionPreference = "Stop"
$q = "C:\Users\you\qnxvm\ssh-helper.ps1"
$vb = "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe"
$root = Split-Path $PSScriptRoot -Parent
$t = $Work
$GuestBin = "/data/home/root"
$Expected = 17
$log = New-Object System.Collections.Generic.List[string]
. (Join-Path $PSScriptRoot "lib.ps1")
$env:HOUSEGUEST_KEY = "C:\Users\you\qnxvm\ssh\id_ed25519"
$gw = Join-Path $root "tools\houseguest.cmd"

# run houseguest.cmd; returns its exit status and output lines
function Invoke-Houseguest {
    $ErrorActionPreference = 'Continue'
    $out = @(& $gw @args 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ Rc = $LASTEXITCODE; Out = $out; Text = ($out -join ' | ') }
}
function Get-Prop([string]$name) {
    $v = @(& $vb guestproperty get qnxvm $name) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
    if ($v) { $v.Substring(7) } else { $null }
}
# QNX clock minus host clock, in ms (hgprobe reads the host time through the VMMDev)
function Get-ClockDiff {
    $o = @(& $q "$GuestBin/hgprobe time 2>&1") -join ' '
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

try {
    if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
    New-Item -ItemType Directory -Force (Join-Path $Work "bin") | Out-Null
    $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
    [IO.File]::WriteAllText((Join-Path $Work "hello.txt"), "hello $token`n")
    Copy-Item (Join-Path $root "out\hgprobe") (Join-Path $Work "bin\hgprobe")

    # --- the Windows command
    $r = Invoke-Houseguest up $Work -Name gwup
    if ($r.Rc -eq 0 -and $r.Text -match 'ready: QNX at') { Add-Result "PASS houseguest up shares the folder and finds houseguestd ready: $(@($r.Out)[-1])" }
    else { Add-Result "FAIL houseguest up: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest sh "cat /host/gwup/hello.txt"
    if ($r.Rc -eq 0 -and $r.Text -match $token) { Add-Result "PASS a file saved on Windows is read on QNX" } else { Add-Result "FAIL QNX read: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest run (Join-Path $Work "bin\hgprobe") info
    if ($r.Rc -eq 0 -and $r.Text -match 'VMMDev bdf=') { Add-Result "PASS houseguest run starts a program from the Windows folder, no copy" } else { Add-Result "FAIL houseguest run: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest run (Join-Path $Work "bin\hgprobe") no-such-command
    if ($r.Rc -eq 2) { Add-Result "PASS houseguest run returns the program's exit status (2)" } else { Add-Result "FAIL houseguest run exit status: $($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest sh "echo log-$token >> /host/gwup/qnx.log"
    $lf = Join-Path $Work "qnx.log"
    if ((Test-Path $lf) -and ([IO.File]::ReadAllText($lf) -match "log-$token")) { Add-Result "PASS a log written on QNX appears on Windows" } else { Add-Result "FAIL QNX log not on Windows (rc=$($r.Rc))" }
    $r = Invoke-Houseguest status
    $ip = Get-Prop "/Houseguest/IP"
    if ($r.Rc -eq 0 -and $r.Text -match 'status ready' -and $r.Text -match 'completions by interrupt' -and $r.Text -match "address $([regex]::Escape($ip))") {
        Add-Result "PASS houseguest status: ready, completions by interrupt, address $ip"
    } else { Add-Result "FAIL houseguest status: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest sh "df -k /host/gwup"
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Work))
    $kb = $null; foreach ($l in $r.Out) { if ($l -match '^/host/gwup\s+(\d+)\s') { $kb = [double]$Matches[1] } }
    $want = $drive.TotalSize / 1024
    if ($kb -and [math]::Abs($kb - $want) -le $want * 0.01) { Add-Result "PASS df on QNX shows the size of the Windows drive ($([math]::Round($kb / 1MB)) GB)" }
    else { Add-Result "FAIL df: QNX $kb KB, Windows $want KB ($($r.Text))" }

    # --- SIGTERM: /host goes away and the host is told "stopped"; restart brings it back
    Invoke-Guest 'slay houseguestd > /dev/null 2>&1; sleep 2; ls /host > /dev/null 2>&1 && echo INFO host-still-there; true'
    $st = Get-Prop "/Houseguest/Status"
    $gone = -not ($log | Select-Object -Last 3 | Where-Object { $_ -match 'host-still-there' })
    if ($st -eq 'stopped' -and $gone) { Add-Result "PASS SIGTERM: /host is detached and the host sees status 'stopped'" } else { Add-Result "FAIL SIGTERM: status '$st', /host gone: $gone" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/gwup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS houseguest restart: serving again" } else { Add-Result "FAIL houseguest restart: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }

    # --- kill -9 while QNX holds a file open: the property still says ready, houseguest status must not believe it
    Invoke-Guest '( sleep 20 < /host/gwup/hello.txt > /dev/null 2>&1 & ); sleep 1; slay -s SIGKILL houseguestd; sleep 1; true'
    $st = Get-Prop "/Houseguest/Status"
    $r = Invoke-Houseguest status
    if ($r.Rc -ne 0 -and $r.Text -match 'does not answer') { Add-Result "PASS kill -9: houseguest status says houseguestd does not answer (the property still says '$st')" }
    else { Add-Result "FAIL kill -9: houseguest status rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/gwup/hello.txt; slay sleep > /dev/null 2>&1; true"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS houseguest restart after kill -9: serving again" } else { Add-Result "FAIL restart after kill -9: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }

    # --- a share removed while in use, then added back (houseguestd keeps running)
    $r = Invoke-Houseguest unshare gwup
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r2 = Invoke-Houseguest sh "cat /host/gwup/hello.txt"
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if ($r.Rc -eq 0 -and $r2.Rc -ne 0 -and $r2.Text -match 'No such file' -and $secs -lt 10) { Add-Result "PASS a removed share fails at once with ENOENT ($secs s), no hang" }
    else { Add-Result "FAIL removed share: unshare rc=$($r.Rc), read rc=$($r2.Rc) after $secs s: $($r2.Text)" }
    $r = Invoke-Houseguest share $Work -Name gwup
    $r2 = Invoke-Houseguest sh "cat /host/gwup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS the share added back works without restarting houseguestd" } else { Add-Result "FAIL share added back: $($r.Text) / $($r2.Text)" }
    $r = Invoke-Houseguest sh "ls /host | grep -c '^gwup$'"
    if (@($r.Out)[-1] -eq '1') { Add-Result "PASS /host lists the share once" } else { Add-Result "FAIL /host lists gwup $(@($r.Out)[-1]) times" }

    # --- clock: a jump of 5 s is set back; a difference of 800 ms is slewed away (no jump)
    Invoke-Guest "$GuestBin/hgtest clockshift 5000 > /dev/null"
    $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 100 } 30
    if ($secs -ne $null) { Add-Result "PASS a 5 s jump of the QNX clock is set back to host time within $secs s" } else { Add-Result "FAIL QNX clock still $(Get-ClockDiff) ms off after 30 s" }
    $before = Get-Stats
    Invoke-Guest "$GuestBin/hgtest clockshift -800 > /dev/null"
    $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 50 } 45
    $after = Get-Stats
    if ($secs -ne $null -and $before -and $after -and $after.clock_steps -eq $before.clock_steps -and $after.clock_slews -gt $before.clock_slews) {
        Add-Result "PASS an 800 ms difference is slewed away within $secs s without a jump (slews $($before.clock_slews) -> $($after.clock_slews))"
    } else { Add-Result "FAIL slew: secs=$secs diff=$(Get-ClockDiff) steps $($before.clock_steps)->$($after.clock_steps) slews $($before.clock_slews)->$($after.clock_slews)" }

    # --- VM resets: houseguestd must start by itself (image made with "houseguest image") and serve the share
    $ok = 0; $times = @()
    for ($i = 1; $i -le $Resets; $i++) {
        & $vb guestproperty unset qnxvm /Houseguest/Status | Out-Null
        & $vb controlvm qnxvm reset | Out-Null
        $secs = Wait-Until { (Get-Prop "/Houseguest/Status") -eq 'ready' -and (Get-Prop "/Houseguest/IP") } 180
        if ($secs -eq $null) { Add-Result "INFO reset $i/${Resets}: no 'ready' within 180 s"; continue }
        $r = Invoke-Houseguest sh "cat /host/gwup/hello.txt"
        if ($r.Text -match $token) { $ok++; $times += $secs } else { Add-Result "INFO reset $i/${Resets}: ready after $secs s but: $($r.Text)" }
    }
    Set-Content -Path "C:\Users\you\qnxvm\ssh\vmip.txt" -Value (Get-Prop "/Houseguest/IP") -Encoding ascii   # for ssh-helper
    if ($ok -eq $Resets) { Add-Result "PASS houseguestd came up by itself after $ok/$Resets VM resets (ready in $(($times | Measure-Object -Minimum).Minimum)-$(($times | Measure-Object -Maximum).Maximum) s)" }
    else { Add-Result "FAIL houseguestd served after only $ok/$Resets VM resets" }
} catch {
    Add-Result ("FAIL script error: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
}
Complete-Log (Join-Path $root "tests\last_break.log")
