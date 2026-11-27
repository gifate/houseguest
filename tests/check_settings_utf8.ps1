# Quick check (no VM needed): a folder whose name has Japanese letters and a space keeps its name through
# the settings file, which houseguest writes and reads as UTF-8. Prints one PASS or FAIL line; exit status
# 0 on PASS. run_break.ps1 checks the same across houseguest down and up on a real VM.
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$env:HOUSEGUEST_HOME = Join-Path $PSScriptRoot "work\home-utf8"
$env:HOUSEGUEST_VM = "houseguest-check-no-vm"          # no VM: the share is only written to the settings
$dir = Join-Path $PSScriptRoot ("work\" + (-join ([char[]](0x65E5, 0x672C, 0x8A9E))) + " folder")
New-Item -ItemType Directory -Force $dir, $env:HOUSEGUEST_HOME | Out-Null
[Console]::OutputEncoding = [Text.Encoding]::UTF8       # houseguest writes UTF-8
$hg = Join-Path $root "host\houseguest.ps1"
$null = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $hg share add jpshare $dir)
$out = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $hg share list)
if ($out -contains "$dir -> /host/jpshare") { "PASS a folder name with Japanese letters and a space survives the settings file"; exit 0 }
"FAIL settings file: share list says: $($out -join ' | ')"
exit 1
