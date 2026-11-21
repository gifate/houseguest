# Houseguest read/write tests, host side (Windows PowerShell 5.1).
# Needs: the VM running and the programs copied to /data/home/root (tools\dev-deploy.ps1 -NoStart).
# The script starts houseguestd itself the default way (no flags = daemon, no request log) and runs
# every test on that daemon. Shares "hgtest" (read/write) and "gwro" (read-only) are added as
# transient shares when missing.
# Every result is a PASS or FAIL line. Any other output line, a missing result (the count must be
# exactly $Expected), a guest command that fails without a FAIL line, or a script error is a FAIL.
# Writes the full log to tests\last_rw.log
param([string]$Share = "C:\Users\you\qnxvm\share-test", [string]$RoShare = "C:\Users\you\qnxvm\share-ro",
      [int]$RaceSeconds = 15)
$ErrorActionPreference = "Stop"
$q = "C:\Users\you\qnxvm\ssh-helper.ps1"
$vb = "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe"
$root = Split-Path $PSScriptRoot -Parent
$t = Join-Path $Share "gw-test"
$HgDir = "/host/hgtest/gw-test"
$GuestBin = "/data/home/root"
$Expected = 97
$log = New-Object System.Collections.Generic.List[string]
function Add-Result([string]$line) { $log.Add($line); Write-Output $line }

# Run a command on QNX. HASH/BACK lines are checked against the file on the host; other lines are kept.
# Guest stderr is kept as INFO lines (a failing command is caught by its exit status and the result count).
function Invoke-Guest([string]$cmd) {
    $ErrorActionPreference = 'Continue'
    $all = @(& $q $cmd 2>&1)
    $rc = $LASTEXITCODE
    $out = @()
    foreach ($item in $all) {
        if ($item -is [System.Management.Automation.ErrorRecord]) { Add-Result ("INFO stderr: " + $item.Exception.Message) }
        else { $out += "$item" }
    }
    foreach ($line in $out) {
        $p = "$line" -split ' '
        if ($p[0] -eq 'HASH' -or $p[0] -eq 'BACK') {
            $f = Join-Path $t ("g2h\" + $p[1])
            $h = if (Test-Path $f) { (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() } else { "missing" }
            $what = if ($p[0] -eq 'HASH') { "qnx->host sha256" } else { "qnx->host->qnx sha256" }
            if ($h -eq $p[2]) { Add-Result "PASS $what $($p[1])" } else { Add-Result "FAIL $what $($p[1]) (host $h)" }
        } else { Add-Result "$line" }
    }
    if ($rc -ne 0 -and -not ($out -match '^FAIL ')) { Add-Result "FAIL guest command exited with $rc and printed no FAIL line: $cmd" }
}

# Start a guest command in its own ssh session; give up (and kill the ssh client) after $waitMs.
function Start-GuestSession([string]$cmd, [int]$waitMs) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$q`" `"$cmd`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit($waitMs)
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $text = ""
    if ($o.IsCompleted) { $text += $o.Result }
    if ($e.IsCompleted) { $text += $e.Result }
    [pscustomobject]@{ Done = $done; Seconds = $secs; Text = $text.Trim() }
}

# SIGHUP makes houseguestd publish its counters in the guest property /Houseguest/Stats ("seq=N key=value ...").
# Returns them only when seq moved on, so an old value is never taken for a new one.
$script:seq = -1
function Get-Stats {
    & $q 'slay -s SIGHUP houseguestd > /dev/null 2>&1' | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 150
        $v = @(& $vb guestproperty get qnxvm /Houseguest/Stats) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
        if ($v) {
            $h = @{}
            foreach ($kv in ($v.Substring(7) -split ' ')) { $a = $kv -split '=', 2; if ($a.Count -eq 2) { $h[$a[0]] = [long]$a[1] } }
            if ($h.ContainsKey('seq') -and $h['seq'] -gt $script:seq) { $script:seq = $h['seq']; return $h }
        }
    }
    return $null
}

try {
    # --- shares
    New-Item -ItemType Directory -Force $RoShare | Out-Null
    Set-Content -Path (Join-Path $RoShare "ro.txt") -Value "read only" -Encoding ascii
    $info = & $vb showvminfo qnxvm --machinereadable
    if (-not ($info -match '^SharedFolderNameTransientMapping\d+="hgtest"')) {
        New-Item -ItemType Directory -Force $Share | Out-Null
        & $vb sharedfolder add qnxvm --name hgtest --hostpath $Share --transient
    }
    if (-not ($info -match '^SharedFolderNameTransientMapping\d+="gwro"')) {
        & $vb sharedfolder add qnxvm --name gwro --hostpath $RoShare --readonly --transient
    }

    # --- host -> guest data
    if (Test-Path $t) { Remove-Item -Recurse -Force $t }
    New-Item -ItemType Directory -Force (Join-Path $t "h2g"), (Join-Path $t "bin") | Out-Null
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    $manifest = New-Object System.Collections.Generic.List[string]
    foreach ($n in 0, 1, 4095, 4096, 4097, 1048576, 67108864) {
        $b = New-Object byte[] $n
        if ($n -gt 0) { $rng.GetBytes($b) }
        $f = Join-Path $t "h2g\s$n.bin"
        [IO.File]::WriteAllBytes($f, $b)
        $manifest.Add("s$n.bin " + (Get-FileHash $f -Algorithm SHA256).Hash.ToLower())
    }
    [IO.File]::WriteAllText((Join-Path $t "h2g\manifest.txt"), (($manifest -join "`n") + "`n"))
    Copy-Item (Join-Path $root "out\hgprobe") (Join-Path $t "bin\hgprobe")
    $fs = [IO.File]::Create((Join-Path $t "h2g\big256.bin")); $fs.SetLength(256MB); $fs.Close()
    # listings under load: two folders of 300 names each and a file of 0xFF bytes
    foreach ($x in 'a', 'b') {
        $d = Join-Path $t "h2g\race\$x"
        New-Item -ItemType Directory -Force $d | Out-Null
        for ($i = 0; $i -lt 300; $i++) { [IO.File]::WriteAllBytes((Join-Path $d ("{0}_{1:D4}.dat" -f $x, $i)), [byte[]]@(1)) }
    }
    $ff = New-Object byte[] (4MB); for ($i = 0; $i -lt $ff.Length; $i++) { $ff[$i] = 0xFF }
    [IO.File]::WriteAllBytes((Join-Path $t "h2g\race\ff.bin"), $ff)
    # offsets past 4 GB: a sparse 5 GB file (takes almost no disk) with a marker at 4 GB + 123
    Add-Type -Namespace HgTest -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle h, uint code, System.IntPtr inBuf, uint inSize, System.IntPtr outBuf, uint outSize, out uint ret, System.IntPtr ov);
'@ -ErrorAction SilentlyContinue
    $big5 = Join-Path $t "h2g\big5g.bin"
    $fs = [IO.File]::Create($big5)
    $ret = [uint32]0
    if (-not [HgTest.Native]::DeviceIoControl($fs.SafeFileHandle, 0x900C4, [IntPtr]::Zero, 0, [IntPtr]::Zero, 0, [ref]$ret, [IntPtr]::Zero)) {
        $fs.Close(); throw "could not make $big5 sparse"
    }
    $fs.SetLength(5GB)
    $fs.Position = 4GB + 123
    $m = [Text.Encoding]::ASCII.GetBytes("MARK4G+123"); $fs.Write($m, 0, $m.Length); $fs.Close()

    & $q -Put (Join-Path $root "tests\qnx_rw.sh") -To /tmp/qnx_rw.sh

    # --- start houseguestd the default way (no flags = daemon): the shell must get control back, and the
    # daemon must outlive the ssh session that started it (SIGHUP publishes stats, it does not stop it)
    Invoke-Guest 'slay -f houseguestd > /dev/null 2>&1; sleep 1; true'
    $r = Start-GuestSession "$GuestBin/houseguestd" 15000
    $ready = ($r.Text -split "`r?`n" | Where-Object { $_ -match ' ready ' } | Select-Object -First 1)
    if ($r.Done -and $ready) { Add-Result "PASS houseguestd without flags gives the shell back in $($r.Seconds) s: $ready" }
    else { Add-Result ("FAIL houseguestd without flags: ssh returned=$($r.Done) after $($r.Seconds) s, output: " + ($r.Text -replace "`r?`n", ' | ')) }
    $st0 = Get-Stats
    if ($st0) { Add-Result "PASS SIGHUP puts fresh stats in /Houseguest/Stats (seq $($st0.seq))" } else { Add-Result "FAIL no fresh /Houseguest/Stats after SIGHUP" }
    Invoke-Guest 'sh /tmp/qnx_rw.sh alive after-SIGHUP'

    # --- data both ways
    Invoke-Guest 'sh /tmp/qnx_rw.sh h2g'
    Invoke-Guest 'sh /tmp/qnx_rw.sh g2h'
    Invoke-Guest 'sh /tmp/qnx_rw.sh chunk'

    # --- file system semantics (C test tool on QNX)
    Invoke-Guest "$GuestBin/hgtest sweep $HgDir"
    Invoke-Guest "$GuestBin/hgtest ops $HgDir"
    Invoke-Guest "$GuestBin/hgtest errno $HgDir /host/gwro"
    Invoke-Guest "$GuestBin/hgtest names $HgDir"
    Invoke-Guest "$GuestBin/hgtest parallel $HgDir 8 8"
    Invoke-Guest "$GuestBin/hgtest off64 $HgDir/h2g/big5g.bin"
    $fs = [IO.File]::OpenRead($big5); $fs.Position = 4097MB; $buf = New-Object byte[] 10; $n = $fs.Read($buf, 0, 10); $fs.Close()
    $w = [Text.Encoding]::ASCII.GetString($buf, 0, $n)
    if ($w -eq 'QNX@4097MB') { Add-Result "PASS Windows sees the bytes QNX wrote at 4097 MB" } else { Add-Result "FAIL Windows reads '$w' at 4097 MB" }
    Invoke-Guest "$GuestBin/hgtest read4g $HgDir/h2g/s4095.bin"

    # names written on QNX must look the same on Windows
    Invoke-Guest "$GuestBin/hgtest names-keep $HgDir"
    $jp = -join ([char[]](0x65E5, 0x672C, 0x8A9E, 0x20, 0x30D5, 0x30A1, 0x30A4, 0x30EB)) + ".txt"
    $jf = Join-Path $t $jp
    if ((Test-Path -LiteralPath $jf) -and ([IO.File]::ReadAllText($jf) -eq "jp")) { Add-Result "PASS Japanese name made on QNX appears unchanged on Windows" }
    else { Add-Result ("FAIL Japanese name on Windows: " + ((Get-ChildItem $t -File).Name -join ', ')) }
    if (Test-Path -LiteralPath $jf) { Remove-Item -LiteralPath $jf }

    Invoke-Guest 'sh /tmp/qnx_rw.sh mv'
    Invoke-Guest 'sh /tmp/qnx_rw.sh rmr'

    # --- exec from the share, SIGINT during a read
    Invoke-Guest 'sh /tmp/qnx_rw.sh exec'
    $before = Get-Stats
    Invoke-Guest 'sh /tmp/qnx_rw.sh sigint'
    $after = Get-Stats
    if ($before -and $after -and $after.unblocked -gt $before.unblocked) { Add-Result "PASS the read was cut short inside houseguestd (unblocked $($before.unblocked) -> $($after.unblocked))" }
    else { Add-Result "FAIL the signal did not reach houseguestd mid-read (unblocked $($before.unblocked) -> $($after.unblocked))" }
    & (Join-Path $PSScriptRoot "exec_cycle.ps1") -Share $Share | ForEach-Object { Add-Result $_ }
    & (Join-Path $PSScriptRoot "exec_same_size.ps1") -Share $Share | ForEach-Object { Add-Result $_ }

    # --- listings while 11 other threads use /host (replies must not share a scratch buffer)
    Invoke-Guest "$GuestBin/hgrace $HgDir/h2g/race/a $HgDir/h2g/race/b $HgDir/h2g/race/ff.bin $RaceSeconds 300"
    Invoke-Guest 'sh /tmp/qnx_rw.sh alive'

    # --- completions came by interrupt: none missed, the 50 ms fallback timer almost never fired
    $st = Get-Stats
    if ($st -and $st.use_irq -eq 1 -and $st.irq -gt 0 -and $st.waits -ge 1000 -and $st.missed -eq 0 -and ($st.slow * 100) -lt $st.waits) {
        Add-Result "PASS HGCM completions come by interrupt (waits=$($st.waits) irq=$($st.irq) missed=0 slow=$($st.slow))"
    } elseif ($st) {
        Add-Result "FAIL interrupt counters: use_irq=$($st.use_irq) waits=$($st.waits) irq=$($st.irq) missed=$($st.missed) slow=$($st.slow)"
    } else { Add-Result "FAIL no stats from houseguestd at the end" }

    # --- host sees what QNX created / removed
    $left = @(Get-ChildItem $t -Recurse -File | Where-Object { $_.FullName -notmatch '\\(h2g|g2h|bin)\\' })
    if ($left.Count -eq 0) { Add-Result "PASS no stray files left on the host" } else { Add-Result ("FAIL stray files on host: " + (($left | Select-Object -First 5).Name -join ', ')) }
    Remove-Item -Force $big5
} catch {
    Add-Result ("FAIL script error: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
}

$odd = @($log | Where-Object { $_ -notmatch '^(PASS|FAIL|INFO) ' })
$results = @($log | Where-Object { $_ -match '^(PASS|FAIL) ' }).Count
foreach ($l in $odd) { Add-Result "FAIL unexpected output: '$l'" }
if ($results -ne $Expected) { Add-Result "FAIL expected $Expected results, got $results" }
$pass = @($log | Where-Object { $_ -like 'PASS *' }).Count
$fail = @($log | Where-Object { $_ -like 'FAIL *' }).Count
Add-Result "SUMMARY pass=$pass fail=$fail (expected $Expected)"
[IO.File]::WriteAllLines((Join-Path $root "tests\last_rw.log"), $log)
