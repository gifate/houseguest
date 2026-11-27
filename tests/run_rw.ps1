# Houseguest read/write tests, host side (Windows PowerShell 5.1).
# Needs: the VM running, the programs copied to $GuestBin (tools\dev-deploy.ps1 -NoStart; houseguest test
# does that first) and the settings in host\common.ps1 (HOUSEGUEST_KEY at least). Exit status 0 only if
# every check passed. The script stops the image's houseguestd and starts the copied one the default
# way (no flags = daemon, no request log) and runs every test on that daemon. It shares two host
# folders as "hgtest" (read/write) and "hgro" (read-only) while the VM runs.
# Every result is a PASS or FAIL line. Any other output line, a missing result (the count must be
# exactly $Expected), a guest command that fails without a FAIL line, or a script error is a FAIL.
# Writes tests\results\<date>-rw.log (PASS/FAIL only) and <date>-rw.info.log (with the INFO lines).
# The VM is the user's (HOUSEGUEST_VM or the settings; houseguest test passes it as -Vm). If -Vm names
# another VM, or the VM is not running, the script stops before it touches anything.
param([string]$Share = "", [string]$RoShare = "",
      [string]$GuestBin = "/data/home/root", [int]$RaceSeconds = 15, [string]$Vm = "")
$ErrorActionPreference = "Stop"
if (-not $Share) { $Share = Join-Path $PSScriptRoot "work\share-test" }   # ($PSScriptRoot can be empty in a 5.1 param default)
if (-not $RoShare) { $RoShare = Join-Path $PSScriptRoot "work\share-ro" }
$root = Split-Path $PSScriptRoot -Parent
$t = Join-Path $Share "hg-test"
$HgDir = "/host/hgtest/hg-test"
$Expected = 97
$log = New-Object System.Collections.Generic.List[string]
. (Join-Path $PSScriptRoot "lib.ps1")
$userVm = $HgVm
if ($Vm) { $env:HOUSEGUEST_VM = $Vm; $HgVm = $Vm }
$why = Get-HgTestVmProblem $userVm
if ($why) { Write-Output "FAIL $why"; exit 1 }

try {
    # --- shares
    Set-TestShare hgtest $Share
    Set-TestShare hgro $RoShare -ReadOnly
    Set-Content -Path (Join-Path $RoShare "ro.txt") -Value "read only" -Encoding ascii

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

    # QNX's shell needs LF line endings, even if the checkout turned them into CRLF
    $sh = Join-Path $PSScriptRoot "work\qnx_rw.sh"
    [IO.File]::WriteAllText($sh, ([IO.File]::ReadAllText((Join-Path $root "tests\qnx_rw.sh")) -replace "`r`n", "`n"))
    Send-QnxFile $sh /tmp/qnx_rw.sh

    # --- start houseguestd the default way (no flags = daemon): the shell must get control back, and the
    # daemon must outlive the ssh session that started it (SIGHUP publishes stats, it does not stop it)
    Invoke-Guest 'slay -f houseguestd > /dev/null 2>&1; sleep 1; true'
    $r = Start-GuestSession "$GuestBin/houseguestd" 15000
    $ready = ($r.Text -split "`r?`n" | Where-Object { $_ -match ' ready ' } | Select-Object -First 1)
    if ($r.Done -and $ready) { Add-Result "PASS houseguestd without flags gives the shell back: $ready" }
    else { Add-Result ("FAIL houseguestd without flags: ssh returned=$($r.Done), output: " + ($r.Text -replace "`r?`n", ' | ')) }
    Add-Result "INFO the shell came back after $($r.Seconds) s"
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
    Invoke-Guest "$GuestBin/hgtest errno $HgDir /host/hgro"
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
    Invoke-Guest "HG_BIN=$GuestBin sh /tmp/qnx_rw.sh sigint"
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
        Add-Result "PASS HGCM completions come by interrupt (none missed; the fallback timer fired for under 1 % of the waits)"
        Add-Result "INFO interrupt counters: waits=$($st.waits) irq=$($st.irq) missed=$($st.missed) slow=$($st.slow)"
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

exit (Complete-Log (Join-Path $root ("tests\results\" + (Get-Date -Format 'yyyyMMdd-HHmm') + "-rw.log")))

