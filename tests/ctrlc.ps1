# Sends Ctrl+C to the console of process TargetPid, the console event that pressing Ctrl+C there sends
# (used by run_break.ps1 for houseguest run). Windows PowerShell 5.1. SPDX-License-Identifier: MIT
param([int]$TargetPid)
Add-Type -Namespace HgCtrlC -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint pid);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleCtrlHandler(System.IntPtr handler, bool add);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint processGroup);
'@
[void][HgCtrlC.Native]::FreeConsole()
if (-not [HgCtrlC.Native]::AttachConsole([uint32]$TargetPid)) { exit 2 }
[void][HgCtrlC.Native]::SetConsoleCtrlHandler([IntPtr]::Zero, $true)   # this process ignores the Ctrl+C it sends
if (-not [HgCtrlC.Native]::GenerateConsoleCtrlEvent(0, 0)) { exit 3 }  # CTRL_C_EVENT to every process on that console
Start-Sleep -Milliseconds 500
exit 0
