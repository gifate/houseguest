# Quick check (no VM, no SDP, no network): houseguest setup answered N at its question changes nothing in the
# VM folder. setup used to build houseguestd and write the Houseguest lines of local\snippets before it asked,
# so an N still took away a -R that the user had added to the houseguestd line (docs\SETUP.md, "Turning off
# the run command"). Makes a stand-in VM folder in tests\work\setup-no (its local\options names a VM that does
# not exist; its post_start.custom has the houseguestd line with -R), starts houseguest setup in a console of
# its own (no window; on a pipe it would not ask), waits for the question and types n and Enter into that
# console. Afterwards every file in the folder must be the same, with no local\houseguest, and nothing built.
# Prints one PASS or FAIL line; exit status 0 only if it passed. run_break.ps1 runs this script too, so its
# line counts there.
# SPDX-License-Identifier: MIT
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$base = Join-Path $PSScriptRoot "work\setup-no"
$img = Join-Path $base "vm"
if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
New-Item -ItemType Directory -Force (Join-Path $img "local\snippets"), (Join-Path $base "home") | Out-Null
$noVm = "houseguest-check-no-vm"
[IO.File]::WriteAllText((Join-Path $img "local\options"), "OPT_HOSTNAME='$noVm'`n")
# the snippets as houseguest setup writes them after a line of the user's own; then -R added (SETUP.md step 2)
foreach ($s in "system_files.custom", "post_start.custom") {
    $text = "# a line of the user's own`n" + ([IO.File]::ReadAllText((Join-Path $root "image\snippets\$s")) -replace "`r`n", "`n")
    if ($s -eq "post_start.custom") { $text = $text -replace '(/system/bin/houseguestd)\n', "`$1 -R`n" }
    [IO.File]::WriteAllText((Join-Path $img "local\snippets\$s"), $text)
}
$post = Join-Path $img "local\snippets\post_start.custom"
if (-not ([IO.File]::ReadAllText($post) -match '/system/bin/houseguestd -R\n')) { "FAIL check_setup_no could not add -R to the houseguestd line of image\snippets\post_start.custom"; exit 1 }

# every folder and file under the stand-in VM folder, with the SHA-256 of each file
function Get-Snapshot {
    return (@(Get-ChildItem -LiteralPath $img -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($img.Length)
        if ($_.PSIsContainer) { "$rel\" } else { "$rel $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" }
    }) -join "`n")
}

# Types $text into the console of process $id (a new powershell.exe leaves its own console for that one and
# writes key events into its input, as when a person types there). Returns 0 when every key was written.
$keysSource = @'
using System;
using System.Runtime.InteropServices;
public static class HgKeys {
    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
    public struct Rec {
        [FieldOffset(0)] public ushort Type;
        [FieldOffset(4)] public int Down;
        [FieldOffset(8)] public ushort Repeat;
        [FieldOffset(10)] public ushort Vk;
        [FieldOffset(12)] public ushort Scan;
        [FieldOffset(14)] public char Ch;
        [FieldOffset(16)] public uint State;
    }
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool WriteConsoleInputW(IntPtr input, Rec[] recs, uint count, out uint written);
    public static int Type(uint pid, string text) {
        FreeConsole();
        if (!AttachConsole(pid)) return 2;
        IntPtr h = CreateFileW("CONIN" + "$", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return 3;
        Rec[] recs = new Rec[text.Length * 2];
        for (int i = 0; i < text.Length; i++) {
            char c = text[i];
            ushort vk = (c == '\r') ? (ushort)0x0D : (ushort)Char.ToUpperInvariant(c);
            recs[2 * i] = new Rec { Type = 1, Down = 1, Repeat = 1, Vk = vk, Ch = c };
            recs[2 * i + 1] = new Rec { Type = 1, Down = 0, Repeat = 1, Vk = vk, Ch = c };
        }
        uint written;
        if (!WriteConsoleInputW(h, recs, (uint)recs.Length, out written) || written != recs.Length) return 4;
        return 0;
    }
}
'@
function Send-ConsoleKeys([int]$id, [string]$text) {
    $child = @'
$ProgressPreference = 'SilentlyContinue'
Add-Type -TypeDefinition $env:HGK_SOURCE
exit ([HgKeys]::Type([uint32]$env:HGK_PID, $env:HGK_TEXT))
'@
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand " + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables["HGK_SOURCE"] = $keysSource
    $psi.EnvironmentVariables["HGK_PID"] = "$id"
    $psi.EnvironmentVariables["HGK_TEXT"] = $text
    $k = [Diagnostics.Process]::Start($psi)
    if (-not $k.WaitForExit(60000)) { & cmd /c "taskkill /PID $($k.Id) /T /F >nul 2>&1"; return -1 }
    return $k.ExitCode
}

# the text of a file another process is still writing ("" while it does not exist)
function Read-Shared([string]$f) {
    if (-not (Test-Path -LiteralPath $f)) { return "" }
    try {
        $fs = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try { return (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Close() }
    } catch { return "" }
}

$before = Get-Snapshot
# houseguest setup in a console of its own, as when a person types it: nothing of this process is passed on
# (a redirected stream would hand it this script's input, which is not that console), so cmd.exe in that
# console writes its output to two files
$outFile = Join-Path $base "setup-out.txt"; $errFile = Join-Path $base "setup-err.txt"
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = "cmd.exe"
$psi.Arguments = "/d /c `"powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$root\host\houseguest.ps1`" setup `"$img`" > `"$outFile`" 2> `"$errFile`"`""
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.EnvironmentVariables["HOUSEGUEST_HOME"] = Join-Path $base "home"
$psi.EnvironmentVariables["HOUSEGUEST_VM"] = $noVm
$p = [Diagnostics.Process]::Start($psi)
$typed = $null
$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt 90) {
    if ($typed -eq $null -and (Read-Shared $outFile) -match '(?m)^Rebuilding the image') {
        Start-Sleep -Milliseconds 800      # (keys typed before it reads them wait in the console's input)
        $typed = Send-ConsoleKeys $p.Id "n`r"
    }
    Start-Sleep -Milliseconds 200
}
$done = $p.WaitForExit(30000)
if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
$out = @(((Read-Shared $outFile) -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })
$err = @()
foreach ($l in @(((Read-Shared $errFile) -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) {
    if ($l -match '^#< CLIXML') { continue }
    if ($l -match '^<Objs') { foreach ($m in [regex]::Matches($l, '<S S="Error">(.*?)</S>')) { $err += ($m.Groups[1].Value -replace '_x000D_|_x000A_', ' ').Trim() }; continue }
    $err += $l
}
$after = Get-Snapshot
$rc = if ($done) { $p.ExitCode } else { "none (stopped after 120 s)" }
$keptR = [IO.File]::ReadAllText($post) -match '/system/bin/houseguestd -R\n'
$built = @($out | Where-Object { $_ -match '^building' }).Count -gt 0
$installed = Test-Path -LiteralPath (Join-Path $img "local\houseguest")
if ($typed -eq 0 -and $done -and $p.ExitCode -eq 0 -and ($err -match 'stopped') -and -not $built -and $after -eq $before -and $keptR -and -not $installed) {
    "PASS houseguest setup answered N changes nothing in the VM folder (the -R on the houseguestd line stays) and builds nothing"
    exit 0
}
"FAIL setup answered N: keys typed=$typed rc=$rc built=$built same files=$($after -eq $before) -R kept=$keptR local\houseguest made=$installed out='$($out -join ' | ')' err='$($err -join ' | ')'"
exit 1
