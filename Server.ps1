<#
.SYNOPSIS
    NetPulse web server: serves the dashboard and a small JSON API using the built-in HttpListener.
    Started at boot by the "NetPulse-Web" scheduled task. No IIS, no Node, no extra modules.
.EXAMPLE
    .\Server.ps1 -Port 8088
#>
[CmdletBinding()]
param([int]$Port = 0, [switch]$BindAll)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'NetPulse.psm1') -Force -DisableNameChecking

$Version = '1.0.0'
$config = Get-NPConfig
if (-not $Port) { $Port = [int]$config.web.port }
if (-not $PSBoundParameters.ContainsKey('BindAll')) { $BindAll = [bool]$config.web.bindAll }

$listener = New-Object System.Net.HttpListener
if ($BindAll) { $listener.Prefixes.Add("http://+:$Port/") }
else { $listener.Prefixes.Add("http://localhost:$Port/"); $listener.Prefixes.Add("http://127.0.0.1:$Port/") }
try { $listener.Start() }
catch {
    Write-NPLog "Could not listen on all interfaces ($($_.Exception.Message)); falling back to localhost" 'WARN'
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$Port/"); $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
}
Write-NPLog "Web UI listening on port $Port (bindAll=$BindAll)"
Write-Host "NetPulse dashboard: http://localhost:$Port/  (Ctrl+C may need a final request to stop)"

$script:authCache = @{}
$script:taskCache = $null
$script:taskCacheAt = [DateTime]::MinValue

# ---------------------------------------------------------------- helpers
function Send-Bytes {
    param($Ctx, [int]$Code, [string]$Type, [byte[]]$Bytes, [hashtable]$Headers)
    $res = $Ctx.Response
    $res.StatusCode = $Code
    $res.ContentType = $Type
    $res.AddHeader('Cache-Control', 'no-store')
    $res.AddHeader('X-Content-Type-Options', 'nosniff')
    $res.AddHeader('X-Frame-Options', 'DENY')
    if ($Headers) { foreach ($k in $Headers.Keys) { $res.AddHeader($k, $Headers[$k]) } }
    $res.ContentLength64 = $Bytes.Length
    $res.OutputStream.Write($Bytes, 0, $Bytes.Length)
}

function Send-Json {
    param($Ctx, $Object, [int]$Code = 200)
    $json = ConvertTo-NPJsonText $Object -Compress
    Send-Bytes $Ctx $Code 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($json))
}

function Send-Error { param($Ctx, [string]$Message, [int]$Code = 400) Send-Json $Ctx @{ error = $Message } $Code }

function Read-Body {
    param($Ctx)
    $reader = New-Object System.IO.StreamReader($Ctx.Request.InputStream, [Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd(); $reader.Close()
    if (-not $text) { return @{} }
    return ConvertFrom-NPJsonText $text
}

function Get-SafeConfig {
    param([hashtable]$Cfg)
    $c = ConvertTo-NPHashtable $Cfg
    $c.smtp.hasPassword = [bool]$c.smtp.passwordEnc
    $c.smtp.Remove('passwordEnc')
    $c.web.authEnabled = [bool]$c.web.passwordHash
    $c.web.Remove('passwordHash')
    return $c
}

function Get-TaskInfoCached {
    if (([DateTime]::UtcNow - $script:taskCacheAt).TotalSeconds -gt 15) {
        $script:taskCache = Get-NPTaskInfo
        $script:taskCacheAt = [DateTime]::UtcNow
    }
    return $script:taskCache
}

function Test-Auth {
    param($Ctx, [hashtable]$Cfg)
    if (-not $Cfg.web.passwordHash) { return $true }
    $h = $Ctx.Request.Headers['Authorization']
    if ($h -and $script:authCache.ContainsKey($h) -and $script:authCache[$h] -gt [DateTime]::UtcNow) { return $true }
    if ($h -and $h.StartsWith('Basic ')) {
        try {
            $pair = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($h.Substring(6)))
            $i = $pair.IndexOf(':')
            if ($i -gt 0 -and $pair.Substring(0, $i) -eq $Cfg.web.username -and (Test-NPPassword $pair.Substring($i + 1) $Cfg.web.passwordHash)) {
                $script:authCache[$h] = [DateTime]::UtcNow.AddMinutes(15)
                return $true
            }
        } catch { }
        Start-Sleep -Milliseconds 400   # slow down guessing
    }
    Send-Bytes $Ctx 401 'text/plain' ([Text.Encoding]::UTF8.GetBytes('Authentication required')) @{ 'WWW-Authenticate' = 'Basic realm="NetPulse", charset="UTF-8"' }
    return $false
}

function Get-Clamped { param($Value, [int]$Min, [int]$Max, [int]$Default) $n = 0; if (-not [int]::TryParse("$Value", [ref]$n)) { return $Default }; [Math]::Min($Max, [Math]::Max($Min, $n)) }

# ---------------------------------------------------------------- routes
function Invoke-Route {
    param($Ctx)
    $req = $Ctx.Request
    $method = $req.HttpMethod
    $path = $req.Url.AbsolutePath.TrimEnd('/')
    if (-not $path) { $path = '/' }
    $cfg = Get-NPConfig

    if (-not (Test-Auth $Ctx $cfg)) { return }

    # Mutating calls must carry a custom header: browsers will not send it cross-site (CSRF guard).
    if ($method -ne 'GET' -and $req.Headers['X-NetPulse'] -ne '1') { return Send-Error $Ctx 'Missing X-NetPulse header' 403 }

    if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
        $file = Join-Path (Get-NPPath www) 'index.html'
        return Send-Bytes $Ctx 200 'text/html; charset=utf-8' ([IO.File]::ReadAllBytes($file))
    }
    if ($path -eq '/favicon.ico') { return Send-Bytes $Ctx 204 'text/plain' (New-Object byte[] 0) }

    if ($method -eq 'GET' -and $path -eq '/api/status') {
        $state = Get-NPState
        return Send-Json $Ctx @{
            now     = Get-NPNow
            version = $Version
            host    = $env:COMPUTERNAME
            config  = Get-SafeConfig $cfg
            devices = @(Get-NPDevices)
            state   = $state
            task    = Get-TaskInfoCached
        }
    }

    if ($method -eq 'GET' -and $path -eq '/api/events') {
        $limit = Get-Clamped $req.QueryString['limit'] 1 2000 200
        return Send-Json $Ctx @{ events = @(Get-NPEvents -Limit $limit) }
    }

    if ($method -eq 'POST' -and $path -eq '/api/devices') {
        $body = Read-Body $Ctx
        try { $dev = Test-NPDevice $body } catch { return Send-Error $Ctx $_.Exception.Message }
        $list = New-Object System.Collections.ArrayList
        $found = $false
        foreach ($d in (Get-NPDevices)) {
            if ($body.id -and $d.id -eq $body.id) { $dev.created = $d.created; [void]$list.Add($dev); $found = $true }
            else {
                if ((Get-NPDeviceKey $d) -eq (Get-NPDeviceKey $dev)) { return Send-Error $Ctx "'$($d.name)' already monitors that target" 409 }
                [void]$list.Add($d)
            }
        }
        if (-not $found) { [void]$list.Add($dev) }
        Save-NPDevices $list.ToArray()
        return Send-Json $Ctx @{ ok = $true; device = $dev }
    }

    if ($method -eq 'DELETE' -and $path -match '^/api/devices/([A-Za-z0-9_-]+)$') {
        $id = $Matches[1]
        Save-NPDevices @(Get-NPDevices | Where-Object { $_.id -ne $id })
        return Send-Json $Ctx @{ ok = $true }
    }

    if ($method -eq 'POST' -and $path -eq '/api/devices/delete') {
        $ids = @((Read-Body $Ctx).ids)
        $keep = @(Get-NPDevices | Where-Object { $ids -notcontains $_.id })
        Save-NPDevices $keep
        return Send-Json $Ctx @{ ok = $true; remaining = $keep.Count }
    }

    if ($method -eq 'POST' -and $path -eq '/api/devices/update') {
        # Bulk change: { ids: [...], set: { paused: true, group: "Core" } }
        $body = Read-Body $Ctx
        $ids = @($body.ids)
        $set = $body.set
        if (-not ($set -is [hashtable])) { return Send-Error $Ctx 'Nothing to change' }
        $list = foreach ($d in (Get-NPDevices)) {
            if ($ids -contains $d.id) {
                if ($set.ContainsKey('paused')) { $d.paused = ConvertTo-NPBool $set.paused }
                if ($set.ContainsKey('group'))  { $d.group = ([string]$set.group).Trim() }
            }
            $d
        }
        Save-NPDevices @($list)
        return Send-Json $Ctx @{ ok = $true }
    }

    if ($method -eq 'POST' -and $path -eq '/api/devices/import') {
        # { mode: "append"|"replace", rows: [ {name, host, type, port, ...}, ... ] }
        $body = Read-Body $Ctx
        $existing = if ($body.mode -eq 'replace') { @() } else { @(Get-NPDevices) }
        $keys = @{}
        foreach ($d in $existing) { $keys[(Get-NPDeviceKey $d)] = $true }
        $added = New-Object System.Collections.ArrayList
        $errors = New-Object System.Collections.ArrayList
        $skipped = 0; $row = 0
        foreach ($r in @($body.rows)) {
            $row++
            if (-not ($r -is [hashtable])) { continue }
            $r.Remove('id')
            try {
                $dev = Test-NPDevice $r
                $k = Get-NPDeviceKey $dev
                if ($keys.ContainsKey($k)) { $skipped++; continue }
                $keys[$k] = $true
                [void]$added.Add($dev)
            } catch { [void]$errors.Add(@{ row = $row; error = $_.Exception.Message }) }
        }
        Save-NPDevices (@($existing) + $added.ToArray())
        Write-NPLog "CSV import: $($added.Count) added, $skipped duplicates, $($errors.Count) errors (mode=$($body.mode))"
        return Send-Json $Ctx @{ ok = $true; added = $added.Count; skipped = $skipped; errors = $errors.ToArray() }
    }

    if ($method -eq 'GET' -and $path -eq '/api/devices/export') {
        $rows = foreach ($d in (Get-NPDevices)) {
            [pscustomobject][ordered]@{
                name = $d.name; host = $d.host; type = $d.type; port = $(if ($d.port) { $d.port } else { '' }); group = $d.group
                expect = $d.expect; match = $d.match; timeoutMs = $(if ($d.timeoutMs) { $d.timeoutMs } else { '' })
                latencyWarnMs = $(if ($d.latencyWarnMs) { $d.latencyWarnMs } else { '' }); ignoreCert = $d.ignoreCert; paused = $d.paused; notes = $d.notes
            }
        }
        $csv = if ($rows) { ($rows | ConvertTo-Csv -NoTypeInformation) -join "`r`n" } else { 'name,host,type,port,group,expect,match,timeoutMs,latencyWarnMs,ignoreCert,paused,notes' }
        $name = 'netpulse-devices-{0}.csv' -f (Get-Date).ToString('yyyyMMdd')
        return Send-Bytes $Ctx 200 'text/csv; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($csv)) @{ 'Content-Disposition' = "attachment; filename=`"$name`"" }
    }

    if ($method -eq 'POST' -and $path -eq '/api/settings') {
        $b = Read-Body $Ctx
        $new = ConvertTo-NPHashtable $cfg
        $oldInterval = [int]$new.intervalMinutes
        if ($b.ContainsKey('siteName') -and "$($b.siteName)".Trim()) { $new.siteName = "$($b.siteName)".Trim() }
        $new.intervalMinutes    = Get-Clamped $b.intervalMinutes 1 1440 $new.intervalMinutes
        $new.failThreshold      = Get-Clamped $b.failThreshold 1 20 $new.failThreshold
        $new.repeatAlertMinutes = Get-Clamped $b.repeatAlertMinutes 0 10080 $new.repeatAlertMinutes
        $new.certWarnDays       = Get-Clamped $b.certWarnDays 0 365 $new.certWarnDays
        $new.defaultTimeoutMs   = Get-Clamped $b.defaultTimeoutMs 200 30000 $new.defaultTimeoutMs
        $new.historyLength      = Get-Clamped $b.historyLength 10 1440 $new.historyLength
        $new.maxParallel        = Get-Clamped $b.maxParallel 1 128 $new.maxParallel
        if ($b.ContainsKey('alertOnWarn'))     { $new.alertOnWarn = ConvertTo-NPBool $b.alertOnWarn }
        if ($b.ContainsKey('alertOnRecovery')) { $new.alertOnRecovery = ConvertTo-NPBool $b.alertOnRecovery }
        if ($b.smtp -is [hashtable]) {
            foreach ($k in 'server', 'username', 'from', 'to') { if ($b.smtp.ContainsKey($k)) { $new.smtp[$k] = "$($b.smtp[$k])".Trim() } }
            if ($b.smtp.ContainsKey('enabled')) { $new.smtp.enabled = ConvertTo-NPBool $b.smtp.enabled }
            if ($b.smtp.ContainsKey('useSsl'))  { $new.smtp.useSsl = ConvertTo-NPBool $b.smtp.useSsl }
            $new.smtp.port = Get-Clamped $b.smtp.port 1 65535 $new.smtp.port
            if ($b.smtp.password) { $new.smtp.passwordEnc = Protect-NPSecret ([string]$b.smtp.password) }
            if (ConvertTo-NPBool $b.smtp.clearPassword) { $new.smtp.passwordEnc = '' }
        }
        if ($b.webhook -is [hashtable]) {
            if ($b.webhook.ContainsKey('enabled')) { $new.webhook.enabled = ConvertTo-NPBool $b.webhook.enabled }
            if ($b.webhook.ContainsKey('url')) { $new.webhook.url = "$($b.webhook.url)".Trim() }
        }
        if ($b.web -is [hashtable]) {
            if ($b.web.username) { $new.web.username = "$($b.web.username)".Trim() }
            if ($b.web.password) {
                if ("$($b.web.password)".Length -lt 8) { return Send-Error $Ctx 'Dashboard password must be at least 8 characters' }
                $new.web.passwordHash = New-NPPasswordHash ([string]$b.web.password)
                $script:authCache = @{}
            }
            if (ConvertTo-NPBool $b.web.clearPassword) { $new.web.passwordHash = ''; $script:authCache = @{} }
        }
        Save-NPConfig $new
        $warning = $null
        if ([int]$new.intervalMinutes -ne $oldInterval) {
            try { Set-NPMonitorSchedule $new.intervalMinutes; $script:taskCacheAt = [DateTime]::MinValue }
            catch { $warning = "Saved, but could not update the scheduled task: $($_.Exception.Message)" }
        }
        return Send-Json $Ctx @{ ok = $true; warning = $warning; config = Get-SafeConfig $new }
    }

    if ($method -eq 'POST' -and $path -eq '/api/test-alert') {
        $b = Read-Body $Ctx
        $test = ConvertTo-NPHashtable $cfg
        $test.smtp.enabled = ConvertTo-NPBool $b.email
        $test.webhook.enabled = ConvertTo-NPBool $b.webhook
        if (-not $test.smtp.enabled -and -not $test.webhook.enabled) { return Send-Error $Ctx 'Pick email and/or webhook to test' }
        $fake = @{ id = 'test'; name = 'NetPulse test alert'; host = $env:COMPUTERNAME; type = 'test'; port = 0 }
        $errs = Send-NPAlert -Config $test -Alerts @(@{ kind = 'TEST'; device = $fake; message = 'If you can read this, alerts are working.' })
        if ($errs -and $errs.Count) { return Send-Error $Ctx ($errs -join ' | ') 502 }
        return Send-Json $Ctx @{ ok = $true }
    }

    if ($method -eq 'POST' -and $path -eq '/api/run-now') {
        $how = Start-NPMonitorNow
        $script:taskCacheAt = [DateTime]::MinValue
        return Send-Json $Ctx @{ ok = $true; via = $how }
    }

    Send-Error $Ctx "Not found: $method $path" 404
}

# ---------------------------------------------------------------- main loop
try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        try { Invoke-Route $ctx }
        catch {
            Write-NPLog ("Request failed: {0} {1}: {2}" -f $ctx.Request.HttpMethod, $ctx.Request.Url.AbsolutePath, $_.Exception.Message) 'ERROR'
            try { Send-Error $ctx $_.Exception.Message 500 } catch { }
        }
        finally { try { $ctx.Response.Close() } catch { } }
    }
}
finally {
    $listener.Stop()
    Write-NPLog 'Web UI stopped'
}
