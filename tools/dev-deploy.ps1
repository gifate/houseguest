# Developer helper: build, copy the programs to the VM (/data/home/root), optionally restart houseguestd
# there with a request log in /tmp/hg.log. Needs QNX_SDP (or the SDP environment) for build.cmd and the
# settings described in common.ps1 (HOUSEGUEST_KEY, HOUSEGUEST_VM; HOUSEGUEST_IP before houseguestd ever ran).
param([switch]$NoStart, [string]$To = "/data/home/root")
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\host\common.ps1")
$ErrorActionPreference = "Continue"      # compiler warnings on stderr are not errors
$out = cmd /c "`"$PSScriptRoot\..\build.cmd`"" 2>&1
$ErrorActionPreference = "Stop"
if ($LASTEXITCODE -ne 0) { $out | Select-Object -Last 30; exit 1 }
# a running program cannot be overwritten: stop houseguestd (the address stays published in /Houseguest/IP)
Invoke-Qnx "slay -f houseguestd > /dev/null 2>&1; sleep 1; true"
foreach ($p in "houseguestd", "hgprobe", "hgtest", "hgrace") {
    Send-QnxFile "$PSScriptRoot\..\out\$p" "$To/$p"
    if ($LASTEXITCODE -ne 0) { "copy of $p failed"; exit 1 }
}
Invoke-Qnx "chmod +x $To/houseguestd $To/hgprobe $To/hgtest $To/hgrace"
if (-not $NoStart) {
    $v = if ($env:HG_VERBOSE -eq "0") { "-d" } else { "-v" }
    Invoke-Qnx "slay -f houseguestd > /dev/null 2>&1; sleep 1; ($To/houseguestd $v > /tmp/hg.log 2>&1 &); sleep 1; head -1 /tmp/hg.log"
}
"deployed to $To"
