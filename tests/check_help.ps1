# Quick check (no VM, no SDP, no key): "houseguest help" names the settings file in use (also when
# HOUSEGUEST_HOME moves it), and help, the Settings part of docs\SETUP.md and the code name the same
# environment variables. Prints two PASS or FAIL lines; exit status 0 only if both passed.
# run_break.ps1 runs this script too, so its lines count there.
# SPDX-License-Identifier: MIT
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$env:HOUSEGUEST_HOME = Join-Path $PSScriptRoot "work\home-help"
$want = Join-Path $env:HOUSEGUEST_HOME "settings.json"
$fails = 0
$names = '^(HOUSEGUEST_[A-Z_]+|QNX_SDP|VBOX_MSI_INSTALL_PATH)$'

$help = @(& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "host\houseguest.ps1") help)
$rc = $LASTEXITCODE
if ($rc -eq 0 -and ($help -contains "Settings: $want")) { "PASS houseguest help names the settings file in use (HOUSEGUEST_HOME moves it)" }
else { "FAIL houseguest help does not name $want (exit $rc): $(@($help | Where-Object { $_ -like 'Settings*' }) -join ' | ')"; $fails++ }

# the variables help lists (indented lines after "Environment variables")
$inHelp = @(); $on = $false
foreach ($l in $help) {
    if ($l -like 'Environment variables*') { $on = $true; continue }
    if ($on -and $l -match '^\s+([A-Z][A-Z0-9_]+)\s') { $inHelp += $Matches[1] }
}
# the variables docs\SETUP.md lists in its Settings part
$inDoc = @(); $on = $false
foreach ($l in [IO.File]::ReadAllLines((Join-Path $root "docs\SETUP.md"))) {
    if ($l -match '^## ') { $on = ($l -eq '## Settings'); continue }
    if ($on) { foreach ($m in [regex]::Matches($l, '`([A-Z][A-Z0-9_]+)`')) { if ($m.Groups[1].Value -match $names) { $inDoc += $m.Groups[1].Value } } }
}
# the variables the Windows side reads
$inCode = @()
foreach ($f in @(Get-ChildItem (Join-Path $root "host"), (Join-Path $root "tools") -Filter *.ps1)) {
    foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '\$env:([A-Za-z0-9_]+)')) { if ($m.Groups[1].Value -cmatch $names) { $inCode += $m.Groups[1].Value } }
}
$h = @($inHelp | Sort-Object -Unique); $d = @($inDoc | Sort-Object -Unique); $c = @($inCode | Sort-Object -Unique)
$same = ($h.Count -gt 0) -and (($h -join ',') -eq ($d -join ',')) -and (($h -join ',') -eq ($c -join ','))
if ($same) { "PASS houseguest help and docs\SETUP.md list the same $($h.Count) environment variables, the ones the code reads" }
else { "FAIL environment variables differ: help [$($h -join ' ')] SETUP.md [$($d -join ' ')] code [$($c -join ' ')]"; $fails++ }
if ($fails -gt 0) { exit 1 }
exit 0
