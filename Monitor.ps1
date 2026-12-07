<#
.SYNOPSIS
    NetPulse monitor: runs one pass of checks against every device, updates state and sends alerts.
    Started by the "NetPulse-Monitor" scheduled task every N minutes. Safe to run by hand.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'NetPulse.psm1') -Force -DisableNameChecking

# Only one monitor pass at a time (the task is also set to IgnoreNew).
$mutex = New-Object System.Threading.Mutex($false, 'Global\NetPulseMonitor')
$gotLock = $false
try { $gotLock = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $gotLock = $true }
if (-not $gotLock) { Write-NPLog 'Monitor already running, skipping this pass' 'WARN'; return }

try {
    $runStart = Get-NPNow
    $config  = Get-NPConfig
    $devices = @(Get-NPDevices)
    $state   = Get-NPState

    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    if (-not ('NetPulseCert' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Net.Security;
public static class NetPulseCert {
    public static RemoteCertificateValidationCallback AcceptAll = delegate { return true; };
}
'@
    }

    # ------------------------------------------------------------ the check, run in parallel runspaces
    $check = {
        param([hashtable]$d, [int]$defaultTimeout)
        $r = @{ id = $d.id; ok = $false; latency = -1; message = ''; certDays = $null; code = $null }
        $timeout = $defaultTimeout
        if ($d.timeoutMs -gt 0) { $timeout = [int]$d.timeoutMs }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            switch ($d.type) {
                'ping' {
                    $p = New-Object System.Net.NetworkInformation.Ping
                    $last = 'timeout'
                    for ($i = 0; $i -lt 2 -and -not $r.ok; $i++) {
                        try {
                            $reply = $p.Send($d.host, $timeout)
                            $last = [string]$reply.Status
                            if ($reply.Status -eq 'Success') {
                                $r.ok = $true; $r.latency = [int]$reply.RoundtripTime
                                $r.message = "Reply from $($reply.Address)"
                            }
                        } catch { $last = $_.Exception.GetBaseException().Message; break }
                    }
                    if (-not $r.ok) { $r.message = "No reply: $last" }
                    $p.Dispose()
                }
                'tcp' {
                    $c = New-Object System.Net.Sockets.TcpClient
                    try {
                        $iar = $c.BeginConnect($d.host, [int]$d.port, $null, $null)
                        if ($iar.AsyncWaitHandle.WaitOne($timeout)) {
                            try {
                                $c.EndConnect($iar)
                                $r.ok = $true; $r.latency = [int]$sw.ElapsedMilliseconds
                                $r.message = "Port $($d.port) open"
                            } catch { $r.message = "Port $($d.port): " + $_.Exception.GetBaseException().Message }
                        } else { $r.message = "Port $($d.port) timed out after $timeout ms" }
                    } finally { $c.Close() }
                }
                'http' {
                    $req = [System.Net.HttpWebRequest]::Create($d.host)
                    $req.Timeout = $timeout; $req.ReadWriteTimeout = $timeout
                    $req.UserAgent = 'NetPulse/1.0'; $req.KeepAlive = $false; $req.AllowAutoRedirect = $true
                    if ($d.ignoreCert) { $req.ServerCertificateValidationCallback = [NetPulseCert]::AcceptAll }
                    $resp = $null
                    try { $resp = $req.GetResponse() }
                    catch {
                        $ex = $_.Exception
                        while ($ex -and $ex -isnot [System.Net.WebException]) { $ex = $ex.InnerException }
                        if ($ex -and $ex.Response) { $resp = $ex.Response } else { throw }
                    }
                    try {
                        $code = [int]$resp.StatusCode
                        $r.code = $code
                        $r.latency = [int]$sw.ElapsedMilliseconds
                        $expect = if ($d.expect) { $d.expect } else { '200-399' }
                        $codeOk = $false
                        foreach ($part in ($expect -split ',')) {
                            $part = $part.Trim()
                            if ($part -match '^(\d+)\s*-\s*(\d+)$') { if ($code -ge [int]$Matches[1] -and $code -le [int]$Matches[2]) { $codeOk = $true } }
                            elseif ($part -match '^\d+$') { if ($code -eq [int]$part) { $codeOk = $true } }
                        }
                        if (-not $codeOk) { $r.message = "HTTP $code (expected $expect)" }
                        elseif ($d.match) {
                            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
                            $body = $reader.ReadToEnd(); $reader.Close()
                            if ($body.IndexOf($d.match, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $r.ok = $true; $r.message = "HTTP $code, found '$($d.match)'" }
                            else { $r.message = "HTTP $code but '$($d.match)' not found in page" }
                        } else { $r.ok = $true; $r.message = "HTTP $code $($resp.StatusDescription)" }
                    } finally { $resp.Close() }
                    if ($req.ServicePoint.Certificate) {
                        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($req.ServicePoint.Certificate)
                        $r.certDays = [int][Math]::Floor(($cert.NotAfter - (Get-Date)).TotalDays)
                    }
                }
                'dns' {
                    $addrs = [System.Net.Dns]::GetHostAddresses($d.host) | ForEach-Object { $_.IPAddressToString }
                    $r.latency = [int]$sw.ElapsedMilliseconds
                    if (-not $addrs) { $r.message = 'No addresses returned' }
                    elseif ($d.match -and ($addrs -notcontains $d.match)) { $r.message = "Resolved to $($addrs -join ', '), expected $($d.match)" }
                    else { $r.ok = $true; $r.message = "Resolved to $(@($addrs)[0..2] -join ', ')" }
                }
            }
        } catch {
            $r.message = $_.Exception.GetBaseException().Message
        }
        if (-not $r.ok) { $r.latency = -1 }
        return $r
    }

    # ------------------------------------------------------------ run checks
    $toCheck = @($devices | Where-Object { -not $_.paused })
    $results = @{}
    if ($toCheck.Count -gt 0) {
        $pool = [RunspaceFactory]::CreateRunspacePool(1, [Math]::Max(1, [Math]::Min([int]$config.maxParallel, $toCheck.Count)))
        $pool.Open()
        $jobs = foreach ($d in $toCheck) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($check).AddArgument($d).AddArgument([int]$config.defaultTimeoutMs)
            @{ ps = $ps; handle = $ps.BeginInvoke(); device = $d }
        }
        # Hard deadline so one stuck check can never hang the task.
        $maxTimeout = ($toCheck | ForEach-Object { if ($_.timeoutMs -gt 0) { $_.timeoutMs } else { $config.defaultTimeoutMs } } | Measure-Object -Maximum).Maximum
        $deadline = [DateTime]::UtcNow.AddMilliseconds([double]$maxTimeout * 3 + 15000 + 100 * $toCheck.Count / [Math]::Max(1, $config.maxParallel))
        foreach ($j in $jobs) {
            $remaining = [int][Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
            $res = $null
            if ($j.handle.AsyncWaitHandle.WaitOne($remaining)) {
                try {
                    $out = $j.ps.EndInvoke($j.handle)
                    if ($out.Count -gt 0) { $res = $out[0]; if ($res.PSObject.BaseObject -is [hashtable]) { $res = $res.PSObject.BaseObject } }
                } catch { $res = @{ id = $j.device.id; ok = $false; latency = -1; message = $_.Exception.GetBaseException().Message } }
                $j.ps.Dispose()
            } else {
                [void]$j.ps.BeginStop($null, $null)
                $res = @{ id = $j.device.id; ok = $false; latency = -1; message = 'Check did not finish in time' }
            }
            if ($res) { $results[$j.device.id] = $res }
        }
        $pool.Close()
    }

    # ------------------------------------------------------------ evaluate state changes
    $now = Get-NPNow
    $alerts = New-Object System.Collections.ArrayList
    $newStates = @{}
    $threshold = [Math]::Max(1, [int]$config.failThreshold)
    $histLen = [Math]::Max(10, [int]$config.historyLength)

    foreach ($d in $devices) {
        $prev = $state.devices[$d.id]
        if (-not ($prev -is [hashtable])) {
            $prev = @{ status = 'unknown'; since = $now; fails = 0; checks = 0; ups = 0; h = @(); lastAlert = 0 }
        }
        $s = @{}
        foreach ($k in $prev.Keys) { $s[$k] = $prev[$k] }
        $prevStatus = [string]$prev.status

        if ($d.paused) {
            $s.status = 'paused'
            $s.message = 'Paused (maintenance)'
        } else {
            $r = $results[$d.id]
            if (-not $r) { $r = @{ ok = $false; latency = -1; message = 'No result' } }
            $s.lastCheck = $now
            $s.latency = $r.latency
            $s.message = $r.message
            $s.code = $r.code
            $s.certDays = $r.certDays
            $s.checks = [int]$s.checks + 1
            $old = @(); if ($s.h) { $old = @($s.h) }
            $hist = $old + @([int]$r.latency)
            if ($hist.Count -gt $histLen) { $hist = $hist[($hist.Count - $histLen)..($hist.Count - 1)] }
            $s.h = $hist

            if ($r.ok) {
                $s.fails = 0
                $s.ups = [int]$s.ups + 1
                $s.status = 'up'
                if ($d.latencyWarnMs -gt 0 -and $r.latency -gt $d.latencyWarnMs) {
                    $s.status = 'warn'; $s.message = "Slow: $($r.latency) ms (limit $($d.latencyWarnMs) ms)"
                }
                if ($null -ne $r.certDays -and $r.certDays -lt [int]$config.certWarnDays) {
                    $s.status = 'warn'; $s.message = "Certificate expires in $($r.certDays) days"
                }
            } else {
                $s.fails = [int]$s.fails + 1
                if ($s.fails -ge $threshold) { $s.status = 'down' }
                elseif ($prevStatus -eq 'up' -or $prevStatus -eq 'warn') { $s.status = $prevStatus; $s.message = "Failed $($s.fails)/$threshold - $($r.message)" }
                else { $s.status = 'unknown'; $s.message = "Failed $($s.fails)/$threshold - $($r.message)" }
            }
        }

        if ($s.status -ne $prevStatus) {
            $durationMs = $now - [double]$prev.since
            $s.since = $now
            $quietStart = ($prevStatus -eq 'unknown' -and $s.status -eq 'up')
            if (-not $quietStart) {
                Add-NPEvent @{ ts = $now; id = $d.id; name = $d.name; from = $prevStatus; to = $s.status; message = $s.message }
            }
            $kind = $null
            if ($s.status -eq 'down') { $kind = 'DOWN' }
            elseif ($prevStatus -eq 'down' -and ($s.status -eq 'up' -or $s.status -eq 'warn') -and $config.alertOnRecovery) { $kind = 'RECOVERED' }
            elseif ($s.status -eq 'warn' -and $prevStatus -eq 'up' -and $config.alertOnWarn) { $kind = 'WARN' }
            if ($kind) {
                $dur = $null
                if ($kind -eq 'RECOVERED') { $dur = 'Was down for ' + (Format-NPDuration $durationMs) }
                [void]$alerts.Add(@{ kind = $kind; device = $d; message = $s.message; duration = $dur })
                $s.lastAlert = $now
            }
        } elseif ($s.status -eq 'down' -and [int]$config.repeatAlertMinutes -gt 0 -and ($now - [double]$s.lastAlert) -ge ([int]$config.repeatAlertMinutes * 60000)) {
            [void]$alerts.Add(@{ kind = 'STILL DOWN'; device = $d; message = $s.message; duration = 'Down for ' + (Format-NPDuration ($now - [double]$s.since)) })
            $s.lastAlert = $now
        }
        $newStates[$d.id] = $s
    }

    $runInfo = @{
        lastRun        = $now
        lastDurationMs = $now - $runStart
        checked        = $toCheck.Count
        host           = $env:COMPUTERNAME
        devices        = $newStates
        lastAlertError = $state.lastAlertError
    }

    if ($alerts.Count -gt 0 -and ($config.smtp.enabled -or $config.webhook.enabled)) {
        $errs = Send-NPAlert -Config $config -Alerts $alerts.ToArray()
        if ($errs -and $errs.Count) { $runInfo.lastAlertError = @{ ts = $now; message = ($errs -join '; ') } }
        else { $runInfo.lastAlertError = $null }
    }

    Write-NPJson (Get-NPPath state) $runInfo -Compress
    Limit-NPEvents
    Write-NPLog ("Checked {0} devices in {1} ms, {2} alert(s)" -f $toCheck.Count, ($now - $runStart), $alerts.Count)
}
catch {
    Write-NPLog ("Monitor failed: " + $_.Exception.Message + ' ' + $_.InvocationInfo.PositionMessage) 'ERROR'
    throw
}
finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
