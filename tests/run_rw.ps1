# Houseguest read/write tests, host side (Windows PowerShell 5.1).
# Needs: the VM running, houseguestd started, the shares "hgtest" (read/write) and "gwro" (read-only).
# Prints PASS/FAIL lines and a summary; writes the full log to tests\last_rw.log
param([string]$Share = "C:\Users\you\qnxvm\share-test", [string]$RoShare = "C:\Users\you\qnxvm\share-ro")
$ErrorActionPreference = "Stop"
$q = "C:\Users\you\qnxvm\ssh-helper.ps1"
$vb = "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe"
$root = Split-Path $PSScriptRoot -Parent
$t = Join-Path $Share "gw-test"
$log = New-Object System.Collections.Generic.List[string]
function Add-Result([string]$line) { $log.Add($line); Write-Output $line }
function Invoke-Guest([string]$cmd) { & $q $cmd | ForEach-Object { $_ } }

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

& $q -Put (Join-Path $root "tests\qnx_rw.sh") -To /tmp/qnx_rw.sh

Invoke-Guest 'sh /tmp/qnx_rw.sh h2g' | ForEach-Object { Add-Result $_ }

# --- guest -> host data
$g = Invoke-Guest 'sh /tmp/qnx_rw.sh g2h'
foreach ($line in $g) {
    $p = $line -split ' '
    if ($p[0] -eq 'HASH') {
        $f = Join-Path $t ("g2h\" + $p[1])
        $h = if (Test-Path $f) { (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() } else { "missing" }
        if ($h -eq $p[2]) { Add-Result "PASS qnx->host sha256 $($p[1])" } else { Add-Result "FAIL qnx->host sha256 $($p[1]) (host $h)" }
    } elseif ($p[0] -eq 'BACK') {
        $f = Join-Path $t ("g2h\" + $p[1])
        $h = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
        if ($h -eq $p[2]) { Add-Result "PASS qnx->host->qnx sha256 $($p[1])" } else { Add-Result "FAIL read back $($p[1])" }
    } else { Add-Result $line }
}

# --- file system semantics (C test tool on QNX)
Invoke-Guest './hgtest sweep /host/hgtest/gw-test' | ForEach-Object { Add-Result $_ }
Invoke-Guest './hgtest ops /host/hgtest/gw-test' | ForEach-Object { Add-Result $_ }
Invoke-Guest './hgtest errno /host/hgtest/gw-test /host/gwro' | ForEach-Object { Add-Result $_ }
Invoke-Guest './hgtest names /host/hgtest/gw-test' | ForEach-Object { Add-Result $_ }
Invoke-Guest './hgtest parallel /host/hgtest/gw-test 8 8' | ForEach-Object { Add-Result $_ }

# names written on QNX must look the same on Windows
Invoke-Guest ('./hgtest names-keep /host/hgtest/gw-test') | Out-Null
$jp = -join ([char[]](0x65E5, 0x672C, 0x8A9E, 0x20, 0x30D5, 0x30A1, 0x30A4, 0x30EB)) + ".txt"
$jf = Join-Path $t $jp
if ((Test-Path -LiteralPath $jf) -and ([IO.File]::ReadAllText($jf) -eq "jp")) { Add-Result "PASS Japanese name made on QNX appears unchanged on Windows" }
else { Add-Result ("FAIL Japanese name on Windows: " + ((Get-ChildItem $t -File).Name -join ', ')) }
if (Test-Path -LiteralPath $jf) { Remove-Item -LiteralPath $jf }

# --- exec from the share, SIGINT during a read
Invoke-Guest 'sh /tmp/qnx_rw.sh exec' | ForEach-Object { Add-Result $_ }
Invoke-Guest 'sh /tmp/qnx_rw.sh sigint' | ForEach-Object { Add-Result $_ }
& (Join-Path $PSScriptRoot "exec_cycle.ps1") | ForEach-Object { Add-Result $_ }
Invoke-Guest 'sh /tmp/qnx_rw.sh alive' | ForEach-Object { Add-Result $_ }

# --- host sees what QNX created / removed
$left = Get-ChildItem $t -Recurse -File | Where-Object { $_.FullName -notmatch '\\(h2g|g2h|bin)\\' }
if ($left.Count -eq 0) { Add-Result "PASS no stray files left on the host" } else { Add-Result ("FAIL stray files on host: " + (($left | Select-Object -First 5).Name -join ', ')) }

$pass = ($log | Where-Object { $_ -like 'PASS*' }).Count
$fail = ($log | Where-Object { $_ -like 'FAIL*' }).Count
Add-Result "SUMMARY pass=$pass fail=$fail"
[IO.File]::WriteAllLines((Join-Path $root "tests\last_rw.log"), $log)
