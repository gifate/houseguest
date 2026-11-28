# Houseguest: the Windows command and the ways things break (Windows PowerShell 5.1).
# Needs: the VM running with houseguestd in its image (houseguest setup), the programs in $GuestBin
# (tools\dev-deploy.ps1 -NoStart; houseguest test does that first) and HOUSEGUEST_KEY (see host\common.ps1).
# Uses its own settings in tests\work\home, shares tests\work\share-up as "hgup" and a folder with a
# Japanese name as "jpshare", moves the QNX clock, stops and kills houseguestd, resets the VM $Resets times
# and unplugs its network cable for a while (plugged back in at the end, also after a failure).
# The VM is the user's (HOUSEGUEST_VM or the settings; houseguest test passes it as -Vm). If -Vm names
# another VM, or the VM is not running, the script stops before it touches anything: it never starts a VM.
# Every result is a PASS or FAIL line (same rules as run_rw.ps1); exit status 0 only if all passed.
# Times and counts go on INFO lines, which the published log leaves out.
param([string]$Work = "", [string]$GuestBin = "/data/home/root",
      [int]$Resets = 10, [string]$Vm = "")
$ErrorActionPreference = "Stop"
if (-not $Work) { $Work = Join-Path $PSScriptRoot "work\share-up" }   # ($PSScriptRoot can be empty in a 5.1 param default)
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")      # the user's settings first: they name the VM and the key
$userVm = $HgVm
$userImage = "$($HgSettings.image)"        # (check_temp.ps1 and check_sdp.ps1 may work in the VM folder when the clone's path is not plain)
if (-not $Vm) { $Vm = $userVm }
Use-HgTestHome (Join-Path $PSScriptRoot "work\home") $Vm
$t = $Work
$Expected = 82
$log = New-Object System.Collections.Generic.List[string]
. (Join-Path $PSScriptRoot "lib.ps1")      # (common.ps1 again, now with the test's settings and the same VM)
$why = Get-HgTestVmProblem $userVm
if ($why) { Write-Output "FAIL $why"; exit 1 }
# A parent that started this script in a new process group (break_test.py, some CI runners) turned Ctrl+C off
# for it, and children inherit that: turn it back on, as in a normal console, before the Ctrl+C check.
Add-Type -Namespace HgBreak -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(System.IntPtr handler, bool add);
'@
[void][HgBreak.Native]::SetConsoleCtrlHandler([IntPtr]::Zero, $false)
$gw = Join-Path $root "host\houseguest.cmd"
$cableOff = $false

function ConvertTo-CmdArgs([string[]]$a) { (($a | ForEach-Object { if ($_ -match '[\s"&|<>^;]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ') }
# start houseguest.cmd in folder $dir with stdout and stderr captured (UTF-8); Wait-HgAsync collects it
# -NoInput: its input is closed at once, as when an agent or a script runs it (nobody can answer a question)
function Start-HgAsync([string]$dir, [string[]]$a, [hashtable]$envs = @{}, [switch]$NoInput) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c `"`"$gw`" " + (ConvertTo-CmdArgs $a) + "`""
    $psi.WorkingDirectory = $dir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = [bool]$NoInput
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in $envs.Keys) { $psi.EnvironmentVariables[$k] = $envs[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    if ($NoInput) { $p.StandardInput.Close() }
    [pscustomobject]@{ P = $p; O = $p.StandardOutput.ReadToEndAsync(); E = $p.StandardError.ReadToEndAsync() }
}
function Wait-HgAsync($h, [int]$ms = -1) {
    $done = $h.P.WaitForExit($ms)
    if (-not $done) { & cmd /c "taskkill /PID $($h.P.Id) /T /F >nul 2>&1"; $null = $h.P.WaitForExit(5000) }
    $null = $h.O.Wait(5000); $null = $h.E.Wait(5000)
    $out = @(); $err = @()
    if ($h.O.IsCompleted) { $out = @(($h.O.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
    if ($h.E.IsCompleted) { $err = @(($h.E.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
    [pscustomobject]@{ Done = $done; Rc = $(if ($done) { $h.P.ExitCode } else { $null }); Out = $out; Err = $err; Text = (($out + $err) -join ' | ') }
}
# run houseguest.cmd in folder $dir: exit status, stdout and stderr apart
function Invoke-HgIn([string]$dir, [string[]]$a, [hashtable]$envs = @{}) { Wait-HgAsync (Start-HgAsync $dir $a $envs) }
function Invoke-Houseguest { Invoke-HgIn $Work $args }
# run houseguest.cmd and note when each stdout line arrived (seconds from the start)
function Invoke-HgTimed([string]$dir, [string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c `"`"$gw`" " + (ConvertTo-CmdArgs $a) + "`""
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
# houseguest.ps1 in a console of its own (no window, nothing redirected), as when a person types it
function Start-HgConsole([string]$dir, [string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$root\host\houseguest.ps1`" " + (ConvertTo-CmdArgs $a)
    $psi.WorkingDirectory = $dir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [Diagnostics.Process]::Start($psi)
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
# how many processes on QNX run exactly this command line (the [x] keeps grep from counting itself)
function Get-QnxCount([string]$pattern) {
    $o = @(Invoke-Qnx "pidin arg | grep -c '$pattern'" 2>$null)
    if ($o.Count -gt 0 -and "$($o[-1])" -match '^\d+$') { return [int]"$($o[-1])" }
    return -1
}
# run a command three times through houseguest run; how many came back right
function Test-RunThrice([string]$tag) {
    $ok = 0
    foreach ($i in 1..3) { $x = Invoke-HgIn $Work @("run", "echo", "$tag-$i"); if ($x.Rc -eq 0 -and ($x.Out -contains "$tag-$i")) { $ok++ } }
    return $ok
}

try {
    if (Test-Path $env:HOUSEGUEST_HOME) { Remove-Item -Recurse -Force $env:HOUSEGUEST_HOME }
    if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
    New-Item -ItemType Directory -Force (Join-Path $Work "bin"), (Join-Path $Work "app") | Out-Null
    $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
    [IO.File]::WriteAllText((Join-Path $Work "hello.txt"), "hello $token`n")
    Copy-Item (Join-Path $root "out\hgprobe") (Join-Path $Work "bin\hgprobe")
    [IO.File]::WriteAllText((Join-Path $Work "lines.txt"), ((1..100000 | ForEach-Object { "line $_" }) -join "`n") + "`n")
    foreach ($n in "hgup", "jpshare") { if (@(Get-HgShares | Where-Object { $_.Name -eq $n }).Count -gt 0) { & $vb sharedfolder remove $HgVm --name $n --transient } }
    $runDir = Join-Path $env:HOUSEGUEST_HOME "run"

    # --- the Windows command
    $r = Invoke-Houseguest share add hgup $Work
    $r2 = Invoke-Houseguest share list
    if ($r.Rc -eq 0 -and $r2.Text -match '-> /host/hgup') { Add-Result "PASS houseguest share add keeps the folder in the settings" } else { Add-Result "FAIL share add: $($r.Text) / $($r2.Text)" }
    $r = Invoke-Houseguest up
    if ($r.Rc -eq 0 -and $r.Text -match '-> /host/hgup' -and $r.Text -match 'clock: QNX is in step' -and $r.Text -match 'ready: QNX at' -and -not ($r.Text -match '\d ms')) { Add-Result "PASS houseguest up shares the folder, finds houseguestd ready and the clock in step (no ms on screen)" }
    else { Add-Result "FAIL houseguest up: rc=$($r.Rc) $($r.Text)" }
    # restart and the later checks start the image's houseguestd: it must be the one just built
    $img = @(Invoke-Qnx 'openssl dgst -sha256 -r /system/bin/houseguestd') -join ' '
    $want = (Get-FileHash (Join-Path $root "out\houseguestd") -Algorithm SHA256).Hash.ToLower()
    if ($img -match '^([0-9a-f]{64})' -and $Matches[1] -eq $want) { Add-Result "PASS the VM image runs the houseguestd built in out\ (same SHA-256)" }
    else { Add-Result "FAIL the VM image has another houseguestd than out\ (run houseguest setup): $img" }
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
    # outside every shared folder the command runs in /, and houseguest run says so
    $r = Invoke-HgIn $root @("run", "pwd")
    if ($r.Rc -eq 0 -and @($r.Out)[-1] -eq '/' -and $r.Err -match 'not in a shared folder') { Add-Result "PASS houseguest run outside every shared folder says so and runs in /" }
    else { Add-Result "FAIL run outside the shares: rc=$($r.Rc) out=$($r.Out -join ',') err=$($r.Err -join ',')" }
    # nobody can answer the question (input closed, as from an agent or a script): stop and ask for --yes, change nothing.
    # (The VM name below does not exist, so a test that went on anyway would stop at once without touching a VM.)
    $r = Wait-HgAsync (Start-HgAsync $Work @("test") @{ HOUSEGUEST_VM = "houseguest-check-no-vm" } -NoInput) 30000
    if ($r.Rc -eq 1 -and $r.Err -match '--yes' -and -not ($r.Text -match 'deployed|SUMMARY|not running')) { Add-Result "PASS houseguest test with nobody to answer its question stops and asks for --yes" }
    else { Add-Result "FAIL test without a console: rc=$($r.Rc) $($r.Text)" }
    $r = Wait-HgAsync (Start-HgAsync $Work @("setup", $Work) @{} -NoInput) 30000
    if ($r.Rc -eq 1 -and $r.Err -match '--yes' -and -not ($r.Text -match 'building|local\\options')) { Add-Result "PASS houseguest setup with nobody to answer its question stops before it builds or rebuilds anything" }
    else { Add-Result "FAIL setup without a console: rc=$($r.Rc) $($r.Text)" }
    # help: the settings file in use and the same environment variables as docs\SETUP.md (2 lines)
    $ErrorActionPreference = "Continue"
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_help.ps1"))) { Add-Result "$l" }
    # the SDP and the key in a window without qnxsdp-env.bat: what setup saves, and doctor there (3 lines; setup
    # runs with stand-ins, tests\standin.ps1)
    $imageArg = @(); if ($userImage) { $imageArg = @("-Image", $userImage) }   # (5.1 drops an empty argument)
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_sdp.ps1") @imageArg)) { Add-Result "$l" }
    # TEMP and TMP with a space or a non-ASCII letter, which mkqnximage gets plain (Add-Type in these scripts
    # cannot use them): setup and test make them plain, and setup runs mkqnximage in a plain VM folder name (10 lines;
    # houseguest setup and test with stand-ins)
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_temp.ps1") @imageArg)) { Add-Result "$l" }
    # houseguest sh says nothing on a first login and still stops on a changed host key, also with its settings
    # folder (known_hosts) in a folder with a space or an accented letter (5 lines)
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_ssh_quiet.ps1") -Vm $HgVm)) { Add-Result "$l" }
    # setup answered N at its question changes nothing in a VM folder (a stand-in; 1 line)
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_setup_no.ps1"))) { Add-Result "$l" }
    $ErrorActionPreference = "Stop"
    $r = Invoke-HgTimed $Work @("run", "--", "sh", "-c", "echo first; sleep 3; echo second")
    $first = @($r.Lines | Where-Object { $_.Line -eq 'first' })
    if ($r.Rc -eq 0 -and $first.Count -eq 1 -and $first[0].T -lt ($r.Total - 2) -and @($r.Lines | Where-Object { $_.Line -eq 'second' }).Count -eq 1) {
        Add-Result "PASS output reaches Windows while the command still runs"
    } else { Add-Result "FAIL streaming: rc=$($r.Rc), first line not seen before the end" }
    Add-Result "INFO streaming: first line after $([math]::Round(@($first)[0].T, 1)) s of $([math]::Round($r.Total, 1)) s"

    # --- more than one job at a time: houseguest's own checks and a second run do not wait for a long job
    $bg = Start-HgAsync $Work @("run", "--", "sh", "-c", "sleep 20; echo long-done")
    $null = Wait-Until { (Get-QnxCount '[s]leep 20') -ge 1 } 15
    $r = Invoke-Houseguest status
    $during1 = -not $bg.P.HasExited
    $r2 = Invoke-HgIn $Work @("run", "echo", "second-job")
    $during2 = -not $bg.P.HasExited
    $b = Wait-HgAsync $bg 60000
    if ($during1 -and $r.Rc -eq 0 -and $r.Text -match 'houseguestd ready') { Add-Result "PASS houseguest status answers while a 20-second job runs" } else { Add-Result "FAIL status during a job: still running=$during1 rc=$($r.Rc) $($r.Text)" }
    if ($during2 -and $r2.Rc -eq 0 -and ($r2.Out -contains 'second-job')) { Add-Result "PASS a second houseguest run works while the first one runs" } else { Add-Result "FAIL second run during a job: still running=$during2 rc=$($r2.Rc) $($r2.Text)" }
    if ($b.Rc -eq 0 -and ($b.Out -contains 'long-done')) { Add-Result "PASS the long job still ends with its own output and status" } else { Add-Result "FAIL long job: rc=$($b.Rc) $($b.Text)" }

    # --- cancelling: /Houseguest/Cancel stops the job's process group (SIGINT -> 130)
    $cid = "cancel" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    [IO.File]::WriteAllText((Join-Path $runDir "jobs\$cid.job"), "/`nsleep 30`n", (New-Object Text.UTF8Encoding($false)))
    & $vb guestproperty set $HgVm /Houseguest/Run $cid --flags TRANSRESET
    Start-Sleep -Seconds 2
    & $vb guestproperty set $HgVm /Houseguest/Cancel $cid --flags TRANSRESET
    $rcf = Join-Path $runDir "out\$cid.rc"
    $secs = Wait-Until { (Test-Path $rcf) -and ([IO.File]::ReadAllText($rcf) -eq "130`n") } 10
    if ($secs -ne $null) { Add-Result "PASS a cancelled job stops at once with status 130" } else { Add-Result "FAIL cancel: rc file '$(if (Test-Path $rcf) { [IO.File]::ReadAllText($rcf) })'" }
    Add-Result "INFO cancel: status after $secs s"
    Remove-Item (Join-Path $runDir "jobs\$cid.job"), (Join-Path $runDir "out\$cid.*") -Force -ErrorAction SilentlyContinue
    # Ctrl+C typed in the console that runs houseguest run: the job on QNX must stop too
    $p = Start-HgConsole $Work @("run", "--", "sleep", "31")
    $seen = Wait-Until { (Get-QnxCount '[s]leep 31') -ge 1 } 15
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "ctrlc.ps1") -TargetPid $p.Id
    $sent = $LASTEXITCODE
    $exited = $p.WaitForExit(20000)
    $code = if ($exited) { $p.ExitCode } else { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null }
    $gone = Wait-Until { (Get-QnxCount '[s]leep 31') -eq 0 } 10
    if ($seen -ne $null -and $sent -eq 0 -and $code -eq 130 -and $gone -ne $null) { Add-Result "PASS Ctrl+C in the console stops houseguest run (exit 130) and the command on QNX" }
    else { Add-Result "FAIL Ctrl+C: job seen=$($seen -ne $null) ctrl-c sent=$sent exit=$code stopped on QNX=$($gone -ne $null)" }
    # houseguest run --cancel: for a job whose window is gone
    $bg = Start-HgAsync $Work @("run", "--", "sleep", "32")
    $null = Wait-Until { (Get-QnxCount '[s]leep 32') -ge 1 } 15
    $r = Invoke-Houseguest run --cancel
    $b = Wait-HgAsync $bg 20000
    if ($r.Rc -eq 0 -and $b.Rc -eq 130) { Add-Result "PASS houseguest run --cancel stops a running command (its houseguest run returns 130)" } else { Add-Result "FAIL run --cancel: rc=$($r.Rc) job rc=$($b.Rc) $($b.Text)" }
    # a job longer than houseguestd takes is refused as a whole, never cut and run
    $lid = "long" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    [IO.File]::WriteAllText((Join-Path $runDir "jobs\$lid.job"), "/`necho " + ("x" * 70000) + "`n", (New-Object Text.UTF8Encoding($false)))
    & $vb guestproperty set $HgVm /Houseguest/Run $lid --flags TRANSRESET
    $rcf = Join-Path $runDir "out\$lid.rc"; $erf = Join-Path $runDir "out\$lid.err"; $ouf = Join-Path $runDir "out\$lid.out"
    $null = Wait-Until { (Test-Path $rcf) -and ([IO.File]::ReadAllText($rcf)).EndsWith("`n") } 10
    $lrc = if (Test-Path $rcf) { [IO.File]::ReadAllText($rcf).Trim() } else { "none" }
    $lerr = if (Test-Path $erf) { [IO.File]::ReadAllText($erf) } else { "" }
    $lout = if (Test-Path $ouf) { (Get-Item $ouf).Length } else { 0 }
    if ($lrc -eq "126" -and $lerr -match 'longer than 65536' -and $lout -eq 0) { Add-Result "PASS a job longer than 64 KB is refused with status 126 and a message, not cut short" } else { Add-Result "FAIL long job: rc=$lrc out=$lout err='$lerr'" }
    Remove-Item (Join-Path $runDir "jobs\$lid.job"), (Join-Path $runDir "out\$lid.*") -Force -ErrorAction SilentlyContinue
    $r = Invoke-Houseguest run hgprobe-not-here
    if ($r.Rc -eq 126 -or $r.Rc -eq 127) { Add-Result "PASS houseguest run of a missing program fails with 126 or 127 (exit $($r.Rc))" } else { Add-Result "FAIL missing program returned $($r.Rc)" }
    $r = Invoke-Houseguest sh "ls /host; ls /host/hg-run > /dev/null 2>&1 && echo hg-run-visible; true"
    if ($r.Rc -eq 0 -and ($r.Out -contains 'hgup') -and -not ($r.Out -contains 'hg-run') -and -not ($r.Out -contains 'hg-run-visible')) { Add-Result "PASS /host does not show houseguest run's own share" } else { Add-Result "FAIL hg-run under /host: $($r.Text)" }
    $r = Invoke-Houseguest sh "echo log-$token >> /host/hgup/qnx.log"
    $lf = Join-Path $Work "qnx.log"
    if ((Test-Path $lf) -and ([IO.File]::ReadAllText($lf) -match "log-$token")) { Add-Result "PASS a log written on QNX appears on Windows" } else { Add-Result "FAIL QNX log not on Windows (rc=$($r.Rc))" }
    $r = Invoke-Houseguest status
    $ip = Get-Prop "/Houseguest/IP"
    if ($r.Rc -eq 0 -and $r.Text -match 'houseguestd ready' -and $r.Text -match "address\s+$([regex]::Escape($ip))" -and $r.Text -match 'qnx\s+QNX 8' -and $r.Text -match 'in step with the host' -and -not ($r.Text -match '\d ms') -and -not ($r.Text -match 'hg-run')) {
        Add-Result "PASS houseguest status: ready, address, QNX 8, clock in step (no ms, no hg-run)"
    } else { Add-Result "FAIL houseguest status: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest status --json
    $j = $null; try { $j = ($r.Out -join "`n") | ConvertFrom-Json } catch { }
    if ($r.Rc -eq 0 -and $j -and $j.houseguestd -eq 'ready' -and $j.answers -eq $true -and $j.address -eq $ip -and $j.clock_ms -ne $null) { Add-Result "PASS houseguest status --json is valid JSON with the same facts and the clock difference" } else { Add-Result "FAIL status --json: $($r.Text)" }
    # status says when run is off: houseguestd restarted with -R, then without flags again (1 line)
    $ErrorActionPreference = "Continue"
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_status_run.ps1") -Vm $HgVm)) { Add-Result "$l" }
    $ErrorActionPreference = "Stop"
    $r = Invoke-Houseguest sh "df -k /host/hgup"
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Work))
    $kb = $null; foreach ($l in $r.Out) { if ($l -match '^/host/hgup\s+(\d+)\s') { $kb = [double]$Matches[1] } }
    $want = $drive.TotalSize / 1024
    if ($kb -and [math]::Abs($kb - $want) -le $want * 0.01) { Add-Result "PASS df on QNX shows the size of the Windows drive" }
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

    # --- SIGTERM: /host goes away and the host is told "stopped"; restart brings it back. A clean stop
    #     leaves nothing pending on the host: both long waits cancelled, all four clients disconnected
    Invoke-Guest 'slay houseguestd > /dev/null 2>&1; sleep 2; ls /host > /dev/null 2>&1 && echo INFO host-still-there; true'
    $st = Get-Prop "/Houseguest/Status"
    $gone = -not ($log | Select-Object -Last 3 | Where-Object { $_ -match 'host-still-there' })
    if ($st -eq 'stopped' -and $gone -and -not (Get-Prop "/Houseguest/Ready") -and -not (Get-Prop "/Houseguest/RunReady")) { Add-Result "PASS SIGTERM: /host is detached, the host sees 'stopped', no ready flags" } else { Add-Result "FAIL SIGTERM: status '$st', /host gone: $gone" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt; grep '^previous run' /dev/houseguest"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS houseguest restart: serving again" } else { Add-Result "FAIL houseguest restart: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }
    $ok = Test-RunThrice "after-restart"
    if ($r2.Text -match 'stopped cleanly \(waits-cancelled=2 clients-disconnected=4\)' -and $ok -eq 3) { Add-Result "PASS a clean stop cancels both long waits and disconnects all 4 clients; houseguest run works 3 times after it" }
    else { Add-Result "FAIL clean stop: runs ok $ok/3, $($r2.Text)" }

    # --- kill -9 of the worker while QNX holds a file open: the supervisor starts a new worker, which
    #     cancels the old worker's waits and disconnects its host clients, so Windows can rename the file again
    $hf = Join-Path $Work "hello.txt"
    Invoke-Guest '( sleep 30 < /host/hgup/hello.txt > /dev/null 2>&1 & ); sleep 1; true'
    $held = -not (Test-Rename $hf)
    $pid0 = Get-Prop "/Houseguest/Pid"
    Invoke-Guest "kill -9 $pid0; true"
    $secs = Wait-Until { $p = Get-Prop "/Houseguest/Pid"; $p -and $p -ne $pid0 -and (Get-Prop "/Houseguest/Ready") -eq "1" } 30
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt; grep '^worker' /dev/houseguest"
    if ($held -and $secs -ne $null -and $r2.Text -match $token -and $r2.Text -match 'restarts 1, clients of a killed run disconnected 4, waits of a killed run cancelled 2') {
        Add-Result "PASS kill -9 of the worker: a new worker serves again, cancels the old waits and disconnects the old host clients"
    } else { Add-Result "FAIL worker kill -9: file held before=$held, back=$($secs -ne $null), $($r2.Text)" }
    Add-Result "INFO kill -9: a new worker was ready after $secs s"
    if (Test-Rename $hf) { Add-Result "PASS after kill -9 Windows can rename the file QNX still had open" } else { Add-Result "FAIL Windows still cannot rename the file after kill -9 and restart" }
    $ok = Test-RunThrice "after-kill"
    if ($ok -eq 3) { Add-Result "PASS houseguest run works 3 times after kill -9 of the worker" } else { Add-Result "FAIL runs after kill -9: $ok/3" }
    Invoke-Guest 'slay sleep > /dev/null 2>&1; true'

    # --- kill -9 of everything: the property may say ready, houseguest status must not believe it
    Invoke-Guest 'slay -s SIGKILL houseguestd; sleep 1; true'
    $r = Invoke-Houseguest status
    if ($r.Rc -ne 0 -and $r.Text -match 'does not answer') { Add-Result "PASS kill -9 of supervisor and worker: houseguest status says houseguestd does not answer" }
    else { Add-Result "FAIL kill -9 of all: houseguest status rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-Houseguest restart
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt; grep '^worker' /dev/houseguest; ls /dev/shmem/houseguestd-waits"
    if ($r.Rc -eq 0 -and $r2.Text -match $token -and $r2.Text -match 'clients of a killed run disconnected 4' -and $r2.Text -match '/dev/shmem/houseguestd-waits') { Add-Result "PASS houseguest restart after kill -9 of both: serving again, the old clients disconnected, the waits' memory kept in /dev/shmem" } else { Add-Result "FAIL restart after kill -9: rc=$($r.Rc) $($r.Text) / $($r2.Text)" }

    # --- 20 restarts in a row with nothing in between: no waits or clients may pile up on the host
    foreach ($i in 1..20) { Invoke-Qnx 'slay -f houseguestd > /dev/null 2>&1; sleep 1; /system/bin/houseguestd > /dev/null 2>&1; true' | Out-Null }
    $null = Wait-Until { (Get-Prop "/Houseguest/RunReady") -eq "1" } 20
    $r = Invoke-HgIn $Work @("run", "echo", "after-20-restarts")
    if ($r.Rc -eq 0 -and ($r.Out -contains 'after-20-restarts')) { Add-Result "PASS houseguest run works after 20 restarts of houseguestd in a row" } else { Add-Result "FAIL run after 20 restarts: rc=$($r.Rc) $($r.Text)" }

    # --- a share removed while in use, then added back (houseguestd keeps running)
    $r = Invoke-Houseguest share rm hgup
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if ($r.Rc -eq 0 -and $r2.Rc -ne 0 -and $r2.Text -match 'No such file' -and $secs -lt 10) { Add-Result "PASS a removed share fails at once with ENOENT, no hang" }
    else { Add-Result "FAIL removed share: rm rc=$($r.Rc), read rc=$($r2.Rc): $($r2.Text)" }
    Add-Result "INFO removed share: the read failed after $secs s"
    $r = Invoke-Houseguest sh "ls /host"
    if ($r.Rc -eq 0 -and -not ($r.Out -contains 'hgup')) { Add-Result "PASS a removed share is no longer listed in /host" } else { Add-Result "FAIL /host still lists hgup after share rm: $($r.Text)" }
    $r = Invoke-Houseguest share add hgup $Work
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS the share added back works without restarting houseguestd" } else { Add-Result "FAIL share added back: $($r.Text) / $($r2.Text)" }
    $r = Invoke-Houseguest sh "grep '^share changes' /dev/houseguest"
    if ($r.Text -match 'share changes from the host ([0-9]+)' -and [int]$Matches[1] -ge 2) { Add-Result "PASS the host's notice of share changes reached houseguestd (at least 2)" } else { Add-Result "FAIL share change notices: $($r.Text)" }
    $r = Invoke-Houseguest sh "ls /host | grep -c '^hgup$'"
    if (@($r.Out)[-1] -eq '1') { Add-Result "PASS /host lists the share once" } else { Add-Result "FAIL /host lists hgup $(@($r.Out)[-1]) times" }

    # --- clock: one hour ahead and one hour behind are set back; a small difference is slewed (no jump)
    foreach ($ms in 3600000, -3600000) {
        Invoke-Guest "$GuestBin/hgtest clockshift $ms > /dev/null"
        $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 100 } 30
        $dir = if ($ms -gt 0) { "ahead" } else { "behind" }
        if ($secs -ne $null) { Add-Result "PASS a QNX clock one hour $dir is set back to host time" } else { Add-Result "FAIL QNX clock one hour ${dir}: not back on host time" }
        Add-Result "INFO clock one hour ${dir}: back after $secs s"
    }
    $before = Get-Stats
    Invoke-Guest "$GuestBin/hgtest clockshift -800 > /dev/null"
    $secs = Wait-Until { $d = Get-ClockDiff; ($d -ne $null) -and [math]::Abs($d) -lt 100 } 45
    $after = Get-Stats
    if ($secs -ne $null -and $before -and $after -and $after.clock_steps -eq $before.clock_steps -and $after.clock_slews -gt $before.clock_slews) {
        Add-Result "PASS a difference under a second is slewed away without a jump"
    } else { Add-Result "FAIL slew: back=$($secs -ne $null), steps or slews did not move as expected" }
    Add-Result "INFO slew: 800 ms shift, back after $secs s, steps $($before.clock_steps)->$($after.clock_steps), slews $($before.clock_slews)->$($after.clock_slews)"

    # --- an HGCM request the host keeps waiting is given up: the cancel frees it, the connection still works
    Invoke-Guest "$GuestBin/hgprobe hgcm-timeout 1000"

    # --- a run whose VM is reset must end with a reason, not wait forever
    $bg = Start-HgAsync $Work @("run", "--", "sleep", "60")
    $null = Wait-Until { (Get-QnxCount '[s]leep 60') -ge 1 } 15
    & $vb controlvm $HgVm reset | Out-Null
    $b = Wait-HgAsync $bg 30000
    if ($b.Done -and $b.Rc -eq 125 -and $b.Text -match 'cannot be reported') { Add-Result "PASS houseguest run ends with a reason when its VM is reset" } else { Add-Result "FAIL run during reset: done=$($b.Done) rc=$($b.Rc) $($b.Text)" }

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
    Add-Result "INFO ready after each reset (s): $($times -join ' ')"

    # --- a folder whose name has Japanese letters and a space, kept in the (UTF-8) settings across down and up
    $jpDir = Join-Path $PSScriptRoot ("work\" + (-join ([char[]](0x65E5, 0x672C, 0x8A9E))) + " folder")
    New-Item -ItemType Directory -Force $jpDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $jpDir "jp.txt"), "jp $token`n")
    $r = Invoke-Houseguest share add jpshare $jpDir

    # --- no network: unplug the VM's cable, start it, use it, plug it back
    $null = Invoke-Houseguest down
    & $vb modifyvm $HgVm --cableconnected1 off
    $cableOff = $true
    $r = Invoke-Houseguest up
    if ($r.Rc -eq 0 -and $r.Text -match '-> /host/hgup' -and $r.Text -match 'ready: QNX') { Add-Result "PASS houseguest up works with the network cable unplugged" } else { Add-Result "FAIL up without network: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgIn $Work @("run", "cat", "hello.txt")
    $r2 = Invoke-HgIn $Work @("run", "--", "sh", "-c", "ifconfig | grep -c 'inet 192.168.'")
    if ($r.Rc -eq 0 -and $r.Text -match $token -and @($r2.Out)[-1] -eq '0') { Add-Result "PASS houseguest run works with no network (QNX has no host-only address)" } else { Add-Result "FAIL run without network: $($r.Text) / $($r2.Text)" }
    $r = Invoke-HgIn $jpDir @("run", "cat", "jp.txt")
    if ($r.Rc -eq 0 -and $r.Text -match "jp $token") { Add-Result "PASS a folder with a Japanese name and a space is shared again after down and up" } else { Add-Result "FAIL Japanese folder after down/up: rc=$($r.Rc) $($r.Text)" }
    $r = Invoke-HgIn $jpDir @("run", "pwd")
    if ($r.Rc -eq 0 -and @($r.Out)[-1] -eq '/host/jpshare') { Add-Result "PASS houseguest run works from inside that folder (/host/jpshare)" } else { Add-Result "FAIL run from the Japanese folder: $($r.Text)" }
    $r = Invoke-Houseguest down
    $st = Get-HgVmState
    if ($r.Rc -eq 0 -and $st -eq 'poweroff' -and ($r.Out -contains "the VM '$HgVm' is off")) { Add-Result "PASS houseguest down turns the VM off and says so" }
    else { Add-Result "FAIL houseguest down: rc=$($r.Rc) state=$st $($r.Text)" }
    # run, sh and restart while the VM is off: one line that says so and exit 3, nothing about shares or the address (1 line)
    $ErrorActionPreference = "Continue"
    foreach ($l in @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check_vm_off.ps1") -Vm $HgVm)) { Add-Result "$l" }
    $ErrorActionPreference = "Stop"
    & $vb modifyvm $HgVm --cableconnected1 on
    $cableOff = $false
    $r = Invoke-Houseguest up
    $r2 = Invoke-Houseguest sh "cat /host/hgup/hello.txt"
    if ($r.Rc -eq 0 -and $r2.Text -match $token) { Add-Result "PASS with the cable back, the address returns and ssh works again" } else { Add-Result "FAIL network back: $($r.Text) / $($r2.Text)" }
} catch {
    Add-Result ("FAIL script error: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
} finally {
    if ($cableOff) {
        # a failure while the cable was out: plug it back in
        $ErrorActionPreference = "Continue"
        $state = ""; foreach ($l in @(& $vb showvminfo $HgVm --machinereadable 2>$null)) { if ($l -match '^VMState="(.*)"$') { $state = $Matches[1] } }
        if ($state -eq "running") {
            & $vb controlvm $HgVm setlinkstate1 on 2>$null
            Add-Result "INFO the cable is plugged in for this run; the VM's saved setting is still off (VBoxManage modifyvm $HgVm --cableconnected1 on while it is off)"
        } else { & $vb modifyvm $HgVm --cableconnected1 on 2>$null }
    }
}
exit (Complete-Log (Join-Path $root ("tests\results\" + (Get-Date -Format 'yyyyMMdd-HHmm') + "-break.log")))
