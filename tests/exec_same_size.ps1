# Replace a program on Windows with one of the SAME size (a few bytes differ) and run it again on QNX.
# A = new content a later second, B = the same second, C = an identical time stamp.
# QNX must run the new program every time (no stale cached copy).
param([string]$Share = "")
if (-not $Share) { $Share = Join-Path $PSScriptRoot "work\share-test" }   # ($PSScriptRoot can be empty in a 5.1 param default)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\host\common.ps1")
$root = Split-Path $PSScriptRoot -Parent
$b = [IO.File]::ReadAllBytes((Join-Path $root "out\hgtest"))
$dst = Join-Path $Share "ss_app"
$marker = [Text.Encoding]::ASCII.GetBytes("usage: hgtest")
$at = -1
for ($i = 0; $i -le $b.Length - $marker.Length -and $at -lt 0; $i++) {
    if ($b[$i] -ne $marker[0]) { continue }
    $ok = $true
    for ($j = 1; $j -lt $marker.Length; $j++) { if ($b[$i + $j] -ne $marker[$j]) { $ok = $false; break } }
    if ($ok) { $at = $i }
}
if ($at -lt 0) { "FAIL same-size replace: marker not found in hgtest"; exit 0 }
function Write-Variant([string]$word, $stamp) {
    $v = [byte[]]$b.Clone()
    $w = [Text.Encoding]::ASCII.GetBytes($word)
    [Array]::Copy($w, 0, $v, $at, $w.Length)
    [IO.File]::WriteAllBytes($dst, $v)
    if ($stamp) { (Get-Item $dst).LastWriteTimeUtc = $stamp }
}
function Invoke-App { (Invoke-Qnx '/host/hgtest/ss_app 2>&1 | head -1') -join '' }

Write-Variant "usage" $null
$r0 = Invoke-App
Start-Sleep -Seconds 2
Write-Variant "USAGE" $null
$r1 = Invoke-App
if ($r0 -cmatch '^usage: hgtest' -and $r1 -cmatch '^USAGE: hgtest') { "PASS same size, later second: the new program runs" }
else { "FAIL same size, later second: ran '$r0' then '$r1'" }

$t = (Get-Item $dst).LastWriteTimeUtc
$t = [DateTime]::new($t.Ticks - ($t.Ticks % 10000000), [DateTimeKind]::Utc).AddMilliseconds(100)
(Get-Item $dst).LastWriteTimeUtc = $t
$null = Invoke-App
Write-Variant "Usage" $t.AddMilliseconds(600)
$r2 = Invoke-App
if ($r2 -cmatch '^Usage: hgtest') { "PASS same size, same second: the new program runs" } else { "FAIL same size, same second: ran '$r2'" }

$t2 = (Get-Item $dst).LastWriteTimeUtc
Write-Variant "uSAGE" $t2
$r3 = Invoke-App
if ($r3 -cmatch '^uSAGE: hgtest') { "PASS same size, identical time stamp: the new program runs" } else { "FAIL same size, identical time stamp: ran '$r3'" }
Remove-Item $dst -Force
