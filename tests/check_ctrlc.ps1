# Quick check on the running VM (needs HOUSEGUEST_KEY): Ctrl+C sent to the console of houseguest run stops
# the command on QNX, and houseguest run ends with 130. Uses the VM's houseguestd. One PASS or FAIL line;
# exit status 0 on PASS. run_break.ps1 has the same check; this script is small enough to break on purpose.
$ErrorActionPreference = "Continue"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root "host\common.ps1")      # the user's settings first: they name the VM and the key
$userVm = $HgVm
Use-HgTestHome (Join-Path $PSScriptRoot "work\home-check")
. (Join-Path $root "host\common.ps1")
$why = Get-HgTestVmProblem $userVm
if ($why) { "FAIL $why"; exit 1 }
# A parent that started this script in a new process group (break_test.py does) turned Ctrl+C off for us,
# and children inherit that: turn it back on, as in a normal console, before starting houseguest.
Add-Type -Namespace HgCheck -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(System.IntPtr handler, bool add);
'@
[void][HgCheck.Native]::SetConsoleCtrlHandler([IntPtr]::Zero, $false)
function Get-Count { $o = @(Invoke-Qnx "pidin arg | grep -c '[s]leep 33'" 2>$null); if ($o.Count -gt 0 -and "$($o[-1])" -match '^\d+$') { return [int]"$($o[-1])" }; return -1 }
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = "powershell.exe"
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$root\host\houseguest.ps1`" run -- sleep 33"
$psi.WorkingDirectory = $root
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true       # a console of its own, without a window
$p = [Diagnostics.Process]::Start($psi)
$seen = $false
for ($i = 0; $i -lt 30 -and -not $seen; $i++) { Start-Sleep -Milliseconds 500; $seen = (Get-Count) -ge 1 }
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "ctrlc.ps1") -TargetPid $p.Id
$sent = $LASTEXITCODE
$code = $null
if ($p.WaitForExit(20000)) { $code = $p.ExitCode } else { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1" }
$gone = $false
for ($i = 0; $i -lt 20 -and -not $gone; $i++) { Start-Sleep -Milliseconds 500; $gone = (Get-Count) -eq 0 }
if ($seen -and $sent -eq 0 -and $code -eq 130 -and $gone) { "PASS Ctrl+C in the console stops houseguest run (exit 130) and the command on QNX"; exit 0 }
"FAIL Ctrl+C: job seen=$seen ctrl-c sent=$sent exit=$code stopped on QNX=$gone"
exit 1
