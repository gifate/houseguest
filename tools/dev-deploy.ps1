# Developer helper: build, copy to the VM, restart houseguestd (verbose log in /tmp/gw.log)
param([switch]$NoStart)
$q = "C:\Users\you\qnxvm\ssh-helper.ps1"
$out = cmd /c "$PSScriptRoot\..\build.cmd" 2>&1
if ($LASTEXITCODE -ne 0) { $out | Select-Object -Last 30; exit 1 }
& $q -NewIp 'slay -f houseguestd >/dev/null 2>&1; sleep 1; true'
& $q -Put "$PSScriptRoot\..\out\houseguestd" -To /data/home/root/houseguestd
& $q -Put "$PSScriptRoot\..\out\hgprobe" -To /data/home/root/hgprobe
& $q -Put "$PSScriptRoot\..\out\hgtest" -To /data/home/root/hgtest
& $q -Put "$PSScriptRoot\..\out\hgrace" -To /data/home/root/hgrace
& $q "chmod +x houseguestd hgprobe hgtest hgrace"
if (-not $NoStart) {
    $v = if ($env:HG_VERBOSE -eq "0") { "-d" } else { "-v" }
    & $q "(./houseguestd $v > /tmp/gw.log 2>&1 &); sleep 1; head -1 /tmp/gw.log"
}
