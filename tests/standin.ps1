# Stand-ins for the quick checks that run houseguest setup and houseguest test as a person types them, but
# without the QNX SDP, a build or a VM (dot-source it after host\common.ps1; check_temp.ps1 and check_sdp.ps1
# use it). host\houseguest.ps1 and host\common.ps1 of this clone are copied as they are into a stand-in
# repository folder, next to a build.cmd that builds nothing, and run there through powershell.exe -File, as
# houseguest.cmd runs them: the commands take their way through the code (also where setup and test call the
# helpers in common.ps1), and this clone's out\ and image\ are not touched. The SDP and mkqnximage are
# stand-ins too, and the VM name is always one that VirtualBox does not have ($HgNoVm), so nothing can stop,
# start or change a VM (VirtualBox itself must be installed: setup and test ask it about the VM).
# SPDX-License-Identifier: MIT

$HgNoVm = "houseguest-check-no-vm"

# A folder with a plain path (no space, ASCII letters only) for a check's stand-ins, or $null: <name> in this
# clone's tests\work, else the same under the short name of tests\work, else houseguest-<name> in TEMP or TMP
# (or under their short name), else local\houseguest\<name> in the VM folder $image. A clone, TEMP or VM
# folder that does not exist rules that place out. Stand-ins under a path with a space or a non-ASCII letter
# would not be the plain places the checks need.
function Get-HgCheckBase([string]$name, [string]$image = "") {
    $work = Join-Path $PSScriptRoot "work"
    New-Item -ItemType Directory -Force $work | Out-Null
    $places = New-Object System.Collections.Generic.List[object]
    $places.Add(@($work, $name))
    foreach ($t in @($env:TEMP, $env:TMP)) { if ($t) { $places.Add(@($t, "houseguest-$name")) } }
    if ($image) { $places.Add(@($image, "local\houseguest\$name")) }
    foreach ($p in $places) {
        if (-not (Test-Path -LiteralPath $p[0] -PathType Container)) { continue }
        $b = Get-HgPlainPath $p[0]     # the folder itself if plain, else its short name if that is plain, else $null
        if ($b) { return (Join-Path $b $p[1]) }
    }
    return $null
}

# Why the stand-ins cannot be used here, or $null: VirtualBox must be installed and must not have a VM
# named $HgNoVm
function Get-HgStandInProblem {
    if (-not (Test-Path -LiteralPath $HgVBox)) { return "VBoxManage not found at $HgVBox (setup and test ask VirtualBox about the VM; no VM is used)" }
    if (Get-HgVmState $HgNoVm) { return "VirtualBox has a VM named '$HgNoVm', which the stand-ins must not touch" }
    return $null
}

# A stand-in repository in $dir: this clone's host\houseguest.ps1 and host\common.ps1 and image\snippets, and a
# build.cmd that prints TEMP, TMP and TMPDIR as a build sees them and writes small out\houseguestd and
# out\hgprobe (setup copies those into the VM folder)
function New-HgStandInRepo([string]$dir) {
    $root = Split-Path $PSScriptRoot -Parent
    New-Item -ItemType Directory -Force (Join-Path $dir "host"), (Join-Path $dir "image\snippets") | Out-Null
    foreach ($f in "host\houseguest.ps1", "host\common.ps1") { Copy-Item -LiteralPath (Join-Path $root $f) -Destination (Join-Path $dir $f) -Force }
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root "image\snippets") -File)) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $dir "image\snippets\$($f.Name)") -Force }
    $bat = @("@echo off", "REM stand-in for build.cmd (tests\standin.ps1): builds nothing",
             "echo HGT build TEMP=%TEMP%", "echo HGT build TMP=%TMP%", "echo HGT build TMPDIR=%TMPDIR%",
             "cd /d `"%~dp0`"", "if not exist out mkdir out", "echo stand-in> out\houseguestd", "echo stand-in> out\hgprobe")
    [IO.File]::WriteAllText((Join-Path $dir "build.cmd"), (($bat -join "`r`n") + "`r`n"))
}

# A stand-in SDP in $dir: qnxsdp-env.bat sets TMPDIR to %TMP%, as the real one does, and puts bin on PATH, where
# mkqnximage.bat prints TEMP, TMP, TMPDIR, its arguments and the folder it runs in
function New-HgStandInSdp([string]$dir) {
    New-Item -ItemType Directory -Force (Join-Path $dir "bin"), (Join-Path $dir "target\qnx") | Out-Null
    $env1 = @("@echo off", "REM stand-in for the SDP's qnxsdp-env.bat (tests\standin.ps1)", "set TMPDIR=%TMP%", "set `"PATH=%~dp0bin;%PATH%`"")
    [IO.File]::WriteAllText((Join-Path $dir "qnxsdp-env.bat"), (($env1 -join "`r`n") + "`r`n"))
    $mkq = @("@echo off", "REM stand-in for mkqnximage (tests\standin.ps1)", "echo HGT mkqnximage TEMP=%TEMP%",
             "echo HGT mkqnximage TMP=%TMP%", "echo HGT mkqnximage TMPDIR=%TMPDIR%", "echo HGT mkqnximage args=%*", "echo HGT mkqnximage CD=%CD%")
    [IO.File]::WriteAllText((Join-Path $dir "bin\mkqnximage.bat"), (($mkq -join "`r`n") + "`r`n"))
}

# A stand-in VM folder in $dir: local\options names $HgNoVm (setup takes the VM name from there)
function New-HgStandInVm([string]$dir) {
    New-Item -ItemType Directory -Force (Join-Path $dir "local") | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir "local\options"), "OPT_HOSTNAME='$HgNoVm'`n")
}

# host\houseguest.ps1 of the stand-in repository $repo with arguments $a, in a new powershell.exe with this
# environment less the SDP's and Houseguest's variables, then with $set (a $null value removes the variable);
# HOUSEGUEST_VM is always $HgNoVm. Returns the exit status, the output and error lines (of the CLIXML that
# powershell.exe writes to a redirected stderr, only the error text), the values the stand-in build.cmd and
# mkqnximage printed (Seen["build TEMP"], Seen["mkqnximage args"] ...), the number of note lines about TEMP,
# and all of it in one line.
function Invoke-HgStandIn([string]$repo, [string[]]$a, [hashtable]$set = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $repo 'host\houseguest.ps1')`" " + (($a | ForEach-Object { "`"$_`"" }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true        # (closed at once: nobody answers; the checks pass --yes)
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in "QNX_SDP", "QNX_TARGET", "QNX_HOST", "QNX_BASE", "TMPDIR", "HG_TMP", "HOUSEGUEST_HOME", "HOUSEGUEST_KEY", "HOUSEGUEST_IP", "HOUSEGUEST_SSH_OPTS") { $psi.EnvironmentVariables.Remove($k) }
    foreach ($k in $set.Keys) { if ($null -eq $set[$k]) { $psi.EnvironmentVariables.Remove($k) } else { $psi.EnvironmentVariables[$k] = "$($set[$k])" } }
    $psi.EnvironmentVariables["HOUSEGUEST_VM"] = $HgNoVm      # (never another VM: setup stops a VM that runs)
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit(120000)
    if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $out = @(); $err = @()
    if ($o.IsCompleted) { $out = @(($o.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" }) }
    if ($e.IsCompleted) {
        foreach ($l in @(($e.Result -replace "`r", "") -split "`n" | Where-Object { $_ -ne "" })) {
            if ($l -match '^#< CLIXML') { continue }
            if ($l -match '^<Objs') {
                foreach ($m in [regex]::Matches($l, '<S S="Error">(.*?)</S>')) { $err += ($m.Groups[1].Value -replace '_x000D_|_x000A_', ' ').Trim() }
                continue
            }
            $err += $l
        }
    }
    $seen = @{}
    foreach ($l in $out) { if ($l -match '^HGT (build|mkqnximage) (TEMP|TMP|TMPDIR|args|CD)=(.*)$') { $seen["$($Matches[1]) $($Matches[2])"] = $Matches[3].Trim() } }
    $rc = if ($done) { $p.ExitCode } else { "none (stopped after 120 s)" }
    [pscustomobject]@{ Rc = $rc; Out = $out; Err = $err; Seen = $seen; Notes = @($out | Where-Object { $_ -match '^note: TEMP' }).Count
                       Text = ("rc=$rc | " + ((@($out) + @($err)) -join ' | ')) }
}
