# "Build on Windows, run on QNX" cycle: put a program in the share, run it from /host,
# replace it on Windows with a different program, run again, delete it on Windows.
param([string]$Share = "")
if (-not $Share) { $Share = Join-Path $PSScriptRoot "work\share-test" }   # ($PSScriptRoot can be empty in a 5.1 param default)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\host\common.ps1")
$root = Split-Path $PSScriptRoot -Parent
$dst = Join-Path $Share "cycle_app"
Copy-Item (Join-Path $root "out\hgprobe") $dst -Force
$a = Invoke-Qnx '/host/hgtest/cycle_app 2>&1 | head -1'
if ($a -match 'usage: hgprobe') { "PASS run 1 (hgprobe)" } else { "FAIL run 1: $a" }
try { Copy-Item (Join-Path $root "out\hgtest") $dst -Force; "PASS Windows replaced the program after it ran" }
catch { "FAIL Windows could not replace the program: $($_.Exception.Message)" }
$b = Invoke-Qnx '/host/hgtest/cycle_app 2>&1 | head -1'
if ($b -match 'usage: hgtest') { "PASS run 2 runs the new program" } else { "FAIL run 2 ran: $b" }
try { Remove-Item $dst -Force; "PASS Windows deleted the program after it ran" }
catch { "FAIL Windows could not delete: $($_.Exception.Message)" }
