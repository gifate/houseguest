# Shared helpers for the Houseguest test scripts (dot-sourced). The caller sets $t (host folder with g2h\
# for HASH/BACK lines), $Expected and $log before using them. Settings: see host\common.ps1.
# SPDX-License-Identifier: MIT
. (Join-Path $PSScriptRoot "..\host\common.ps1")
$vb = $HgVBox

function Add-Result([string]$line) { $log.Add($line); Write-Output $line }

# make sure the VM has a transient share NAME for PATH (re-added if it points elsewhere)
function Set-TestShare([string]$name, [string]$path, [switch]$ReadOnly) {
    New-Item -ItemType Directory -Force $path | Out-Null
    $have = @(Get-HgShares | Where-Object { $_.Name -eq $name })
    if ($have.Count -gt 0 -and $have[0].Path.TrimEnd('\') -eq $path.TrimEnd('\')) { return }
    if ($have.Count -gt 0) { & $HgVBox sharedfolder remove $HgVm --name $name --transient | Out-Null }
    $a = @("sharedfolder", "add", $HgVm, "--name", $name, "--hostpath", $path, "--transient")
    if ($ReadOnly) { $a += "--readonly" }
    & $HgVBox @a
    if ($LASTEXITCODE -ne 0) { throw "could not share $path as $name" }
}

# Run a command on QNX. HASH/BACK lines are checked against the file on the host; other lines are kept.
# Guest stderr is kept as INFO lines (a failing command is caught by its exit status and the result count).
function Invoke-Guest([string]$cmd) {
    $ErrorActionPreference = 'Continue'
    $all = @(Invoke-Qnx $cmd 2>&1)
    $rc = $LASTEXITCODE
    $out = @()
    foreach ($item in $all) {
        if ($item -is [System.Management.Automation.ErrorRecord]) { Add-Result ("INFO stderr: " + $item.Exception.Message) }
        else { $out += "$item" }
    }
    foreach ($line in $out) {
        $p = "$line" -split ' '
        if ($p[0] -eq 'HASH' -or $p[0] -eq 'BACK') {
            $f = Join-Path $t ("g2h\" + $p[1])
            $h = if (Test-Path $f) { (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() } else { "missing" }
            $what = if ($p[0] -eq 'HASH') { "qnx->host sha256" } else { "qnx->host->qnx sha256" }
            if ($h -eq $p[2]) { Add-Result "PASS $what $($p[1])" } else { Add-Result "FAIL $what $($p[1]) (host $h)" }
        } else { Add-Result "$line" }
    }
    if ($rc -ne 0 -and -not ($out -match '^FAIL ')) { Add-Result "FAIL guest command exited with $rc and printed no FAIL line: $cmd" }
}

# Start a guest command in its own ssh session; give up (and kill the ssh client) after $waitMs.
function Start-GuestSession([string]$cmd, [int]$waitMs) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
    $parts = @(Get-HgSshOpts) + @((Get-HgTarget), $cmd)
    $psi.Arguments = (($parts | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit($waitMs)
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if (-not $done) { & cmd /c "taskkill /PID $($p.Id) /T /F >nul 2>&1"; $null = $p.WaitForExit(5000) }
    $null = $o.Wait(5000); $null = $e.Wait(5000)
    $text = ""
    if ($o.IsCompleted) { $text += $o.Result }
    if ($e.IsCompleted) { $text += $e.Result }
    [pscustomobject]@{ Done = $done; Seconds = $secs; Text = $text.Trim() }
}

# SIGHUP makes houseguestd publish its counters in the guest property /Houseguest/Stats ("seq=N key=value ...").
# Returns them only when seq moved on, so an old value is never taken for a new one
# (houseguestd publishes seq=0 when it starts; the first SIGHUP makes seq=1).
$script:seq = 0
function Get-Stats {
    Invoke-Qnx 'slay -s SIGHUP houseguestd > /dev/null 2>&1' | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 150
        $v = Get-HgProp "/Houseguest/Stats"
        if ($v) {
            $h = @{}
            foreach ($kv in ($v -split ' ')) { $a = $kv -split '=', 2; if ($a.Count -eq 2) { $h[$a[0]] = [long]$a[1] } }
            if ($h.ContainsKey('seq') -and $h['seq'] -gt $script:seq) { $script:seq = $h['seq']; return $h }
        }
    }
    return $null
}

# what was tested: the commit, the versions and the VM (the head of every log)
function Get-RunHeader {
    $root = Split-Path $PSScriptRoot -Parent
    $commit = "unknown"
    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        $c = @(& git -C $root rev-parse --short=12 HEAD 2>$null)
        $dirty = @(& git -C $root status --porcelain --untracked-files=no 2>$null)
        if ($c.Count -gt 0) { $commit = $c[0] + $(if ($dirty.Count -gt 0) { " with uncommitted changes" } else { "" }) }
    } elseif (Test-Path (Join-Path $root ".git\HEAD")) {
        $h = [IO.File]::ReadAllText((Join-Path $root ".git\HEAD")).Trim()
        if ($h -match '^ref: (.+)$' -and (Test-Path (Join-Path $root ".git\$($Matches[1])"))) { $h = [IO.File]::ReadAllText((Join-Path $root ".git\$($Matches[1])")).Trim() }
        $commit = $h.Substring(0, [math]::Min(12, $h.Length)) + " (git not on PATH: uncommitted changes not checked)"
    }
    $vbv = (@(& $HgVBox --version 2>$null) -join '')
    $mem = ""; foreach ($l in @(& $HgVBox showvminfo $HgVm --machinereadable 2>$null)) { if ($l -match '^memory=(\d+)$') { $mem = "$($Matches[1]) MB" } }
    $qnx = (@(Invoke-Qnx 'uname -srm' 2>$null) -join ' ')
    $outHash = "missing"; $f = Join-Path $root "out\houseguestd"
    if (Test-Path $f) { $outHash = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() }   # all 64 digits, as openssl dgst -sha256 prints them on QNX
    # the product name, as Windows 11 still reports version 10.0 (10.0.26300 is Windows 11)
    $os = "Windows $([Environment]::OSVersion.Version)"
    try { $w = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; $os = "$($w.Caption), build $($w.BuildNumber)" } catch { }
    return @("# Houseguest test log $(Get-Date -Format 'yyyy-MM-dd HH:mm')",
             "# commit $commit",
             "# host $os, VirtualBox $vbv, VM '$HgVm' with $mem",
             "# guest $qnx, built with the SDP from $(if ($env:HG_SDP_FROM) { $env:HG_SDP_FROM } elseif ($env:QNX_SDP) { 'QNX_SDP' } elseif ($env:QNX_TARGET) { 'qnxsdp-env.bat' } else { 'an unknown place' })",
             "# out\houseguestd sha256 $outHash")
}

# Every result is a PASS/FAIL line. Lines that are neither (INFO is allowed), a result count other than
# $Expected, a failing guest command without a FAIL line or a script error are counted as FAIL.
# Writes <name>.log (header, PASS/FAIL and SUMMARY: the log to publish, no times or rates) and
# <name>.info.log (everything, with the INFO lines). Returns the exit status: 0 only if all passed.
function Complete-Log([string]$file) {
    $odd = @($log | Where-Object { $_ -notmatch '^(PASS|FAIL|INFO) ' })
    $results = @($log | Where-Object { $_ -match '^(PASS|FAIL) ' }).Count
    foreach ($l in $odd) { Add-Result "FAIL unexpected output: '$l'" | Out-Host }   # (to the screen: the function returns only the status)
    if ($results -ne $Expected) { Add-Result "FAIL expected $Expected results, got $results" | Out-Host }
    $pass = @($log | Where-Object { $_ -like 'PASS *' }).Count
    $fail = @($log | Where-Object { $_ -like 'FAIL *' }).Count
    Add-Result "SUMMARY pass=$pass fail=$fail (expected $Expected)" | Out-Host
    $head = @()
    try { $head = @(Get-RunHeader) } catch { $head = @("# header: $($_.Exception.Message)") }
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    [IO.File]::WriteAllLines($file, [string[]]($head + @($log | Where-Object { $_ -notlike 'INFO *' })))
    [IO.File]::WriteAllLines(($file -replace '\.log$', '.info.log'), [string[]]($head + @($log)))
    if ($fail -gt 0) { return 1 }
    return 0
}
