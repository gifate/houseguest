# Shared helpers for the Houseguest test scripts (dot-sourced). The caller sets $q (ssh-helper), $vb (VBoxManage),
# $t (host folder with g2h\ for HASH/BACK lines), $Expected and $log before using them.
# SPDX-License-Identifier: MIT

function Add-Result([string]$line) { $log.Add($line); Write-Output $line }

# Run a command on QNX. HASH/BACK lines are checked against the file on the host; other lines are kept.
# Guest stderr is kept as INFO lines (a failing command is caught by its exit status and the result count).
function Invoke-Guest([string]$cmd) {
    $ErrorActionPreference = 'Continue'
    $all = @(& $q $cmd 2>&1)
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
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$q`" `"$cmd`""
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
    & $q 'slay -s SIGHUP houseguestd > /dev/null 2>&1' | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 150
        $v = @(& $vb guestproperty get qnxvm /Houseguest/Stats) | Where-Object { $_ -like 'Value: *' } | Select-Object -First 1
        if ($v) {
            $h = @{}
            foreach ($kv in ($v.Substring(7) -split ' ')) { $a = $kv -split '=', 2; if ($a.Count -eq 2) { $h[$a[0]] = [long]$a[1] } }
            if ($h.ContainsKey('seq') -and $h['seq'] -gt $script:seq) { $script:seq = $h['seq']; return $h }
        }
    }
    return $null
}

# Every result is a PASS/FAIL line. Lines that are neither (INFO is allowed), a result count other than
# $Expected, a failing guest command without a FAIL line or a script error are counted as FAIL.
function Complete-Log([string]$file) {
    $odd = @($log | Where-Object { $_ -notmatch '^(PASS|FAIL|INFO) ' })
    $results = @($log | Where-Object { $_ -match '^(PASS|FAIL) ' }).Count
    foreach ($l in $odd) { Add-Result "FAIL unexpected output: '$l'" }
    if ($results -ne $Expected) { Add-Result "FAIL expected $Expected results, got $results" }
    $pass = @($log | Where-Object { $_ -like 'PASS *' }).Count
    $fail = @($log | Where-Object { $_ -like 'FAIL *' }).Count
    Add-Result "SUMMARY pass=$pass fail=$fail (expected $Expected)"
    [IO.File]::WriteAllLines($file, $log)
}
