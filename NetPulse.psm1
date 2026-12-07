# NetPulse shared module
# Works on Windows PowerShell 5.1 and PowerShell 7+. Keep this file ASCII-only.

Set-StrictMode -Off
# Windows PowerShell 5.1 serializes some arrays as {"value":[...],"Count":n}; removing this type data fixes it.
if ($PSVersionTable.PSVersion.Major -lt 6) { Remove-TypeData System.Array -ErrorAction SilentlyContinue }
$script:Root    = $PSScriptRoot
$script:DataDir = Join-Path $PSScriptRoot 'data'
$script:Utf8    = New-Object System.Text.UTF8Encoding($false)
$script:MonitorTaskName = 'NetPulse-Monitor'
$script:WebTaskName     = 'NetPulse-Web'

if (-not (Test-Path $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }

function Get-NPPath {
    param([ValidateSet('root','data','config','devices','state','events','www','log')] [string]$Name)
    switch ($Name) {
        'root'    { $script:Root }
        'data'    { $script:DataDir }
        'config'  { Join-Path $script:DataDir 'config.json' }
        'devices' { Join-Path $script:DataDir 'devices.json' }
        'state'   { Join-Path $script:DataDir 'state.json' }
        'events'  { Join-Path $script:DataDir 'events.jsonl' }
        'log'     { Join-Path $script:DataDir 'netpulse.log' }
        'www'     { Join-Path $script:Root 'www' }
    }
}

function Get-NPNow { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

function New-NPId { ([guid]::NewGuid().ToString('N')).Substring(0, 12) }

function Write-NPLog {
    param([string]$Message, [string]$Level = 'INFO')
    try {
        $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        $log = Get-NPPath log
        if ((Test-Path $log) -and (Get-Item $log).Length -gt 2MB) { Move-Item $log "$log.old" -Force }
        [IO.File]::AppendAllText($log, $line + "`r`n", $script:Utf8)
    } catch { }
}

# ---------------------------------------------------------------- JSON helpers

# Turns ConvertFrom-Json output (PSCustomObject) into plain hashtables/arrays so it is easy to edit.
function ConvertTo-NPHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-NPHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [hashtable]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-NPHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [datetime]) { return ([DateTimeOffset]$InputObject.ToUniversalTime()).ToUnixTimeMilliseconds() }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($i in $InputObject) { [void]$list.Add((ConvertTo-NPHashtable $i)) }
        return , $list.ToArray()
    }
    return $InputObject
}

function ConvertFrom-NPJsonText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $obj = ConvertFrom-Json -InputObject $Text
    return ConvertTo-NPHashtable $obj
}

function ConvertTo-NPJsonText {
    param($InputObject, [switch]$Compress)
    if ($Compress) { return ConvertTo-Json -InputObject $InputObject -Depth 12 -Compress }
    return ConvertTo-Json -InputObject $InputObject -Depth 12
}

function Read-NPJson {
    param([string]$Path, $Default = $null)
    if (-not (Test-Path $Path)) { return $Default }
    for ($i = 0; $i -lt 6; $i++) {
        try {
            $text = [IO.File]::ReadAllText($Path, $script:Utf8)
            $o = ConvertFrom-NPJsonText $text
            if ($null -eq $o) { return $Default }
            return $o
        } catch { Start-Sleep -Milliseconds 120 }
    }
    Write-NPLog "Could not read $Path, using defaults" 'WARN'
    return $Default
}

# Atomic write: write a temp file, then swap it in so readers never see half a file.
function Write-NPJson {
    param([string]$Path, $InputObject, [switch]$Compress)
    $json = ConvertTo-NPJsonText $InputObject -Compress:$Compress
    $tmp = "$Path.$PID.tmp"
    [IO.File]::WriteAllText($tmp, $json, $script:Utf8)
    for ($i = 0; $i -lt 10; $i++) {
        try {
            if (Test-Path $Path) { [IO.File]::Replace($tmp, $Path, $null) } else { [IO.File]::Move($tmp, $Path) }
            return
        } catch { Start-Sleep -Milliseconds 100 }
    }
    Remove-Item $tmp -ErrorAction SilentlyContinue
    throw "Could not write $Path (file locked?)"
}

function Merge-NPDefaults {
    param([hashtable]$Defaults, $Actual)
    $out = @{}
    foreach ($k in $Defaults.Keys) { $out[$k] = $Defaults[$k] }
    if ($Actual -is [hashtable]) {
        foreach ($k in $Actual.Keys) {
            if ($Defaults[$k] -is [hashtable] -and $Actual[$k] -is [hashtable]) {
                $out[$k] = Merge-NPDefaults $Defaults[$k] $Actual[$k]
            } else { $out[$k] = $Actual[$k] }
        }
    }
    return $out
}

# ---------------------------------------------------------------- config / devices / state

function Get-NPDefaultConfig {
    @{
        siteName           = 'NetPulse'
        intervalMinutes    = 1
        failThreshold      = 2       # consecutive failures before a device is DOWN
        repeatAlertMinutes = 60      # remind while still down (0 = never)
        alertOnWarn        = $false  # also alert when a device turns WARN (slow / cert expiring)
        alertOnRecovery    = $true
        certWarnDays       = 14
        defaultTimeoutMs   = 2000
        historyLength      = 120     # samples kept per device for sparklines
        maxParallel        = 32
        smtp = @{
            enabled     = $false
            server      = ''
            port        = 587
            useSsl      = $true
            username    = ''
            passwordEnc = ''
            from        = ''
            to          = ''
        }
        webhook = @{
            enabled = $false
            url     = ''
        }
        web = @{
            port         = 8088
            bindAll      = $false
            username     = 'admin'
            passwordHash = ''
        }
    }
}

function Get-NPConfig {
    $raw = Read-NPJson (Get-NPPath config) @{}
    return Merge-NPDefaults (Get-NPDefaultConfig) $raw
}

function Save-NPConfig { param([hashtable]$Config) Write-NPJson (Get-NPPath config) $Config }

function Get-NPDevices {
    $raw = Read-NPJson (Get-NPPath devices) @{ devices = @() }
    $list = @()
    if ($raw.devices) { $list = @($raw.devices | Where-Object { $_ -is [hashtable] }) }
    # Emits devices one by one: always call as @(Get-NPDevices).
    return $list
}

function Save-NPDevices {
    param([object[]]$Devices)
    Write-NPJson (Get-NPPath devices) @{ devices = @($Devices); updated = (Get-NPNow) }
}

function Get-NPState {
    $s = Read-NPJson (Get-NPPath state) @{}
    if (-not ($s.devices -is [hashtable])) { $s.devices = @{} }
    return $s
}

# ---------------------------------------------------------------- device validation

$script:DeviceTypes = @('ping', 'tcp', 'http', 'dns')

function ConvertTo-NPBool {
    param($Value)
    if ($Value -is [bool]) { return $Value }
    if ($null -eq $Value) { return $false }
    return @('1', 'true', 'yes', 'y', 'on', 'x') -contains ([string]$Value).Trim().ToLower()
}

# Returns a clean device hashtable or throws a friendly message.
function Test-NPDevice {
    param([hashtable]$Device)
    $d = @{}
    $type = ([string]$Device.type).Trim().ToLower()
    if (-not $type) { $type = 'ping' }
    if ($type -eq 'https') { $type = 'http' }
    if ($type -eq 'icmp')  { $type = 'ping' }
    if ($script:DeviceTypes -notcontains $type) { throw "Unknown type '$type' (use ping, tcp, http or dns)" }

    $hostName = ([string]$Device.host).Trim()
    if (-not $hostName) { throw 'Host / URL is required' }
    if ($type -eq 'http' -and $hostName -notmatch '^https?://') { $hostName = 'http://' + $hostName }
    if ($type -ne 'http' -and $hostName -match '\s') { throw "Host '$hostName' contains spaces" }

    $port = 0
    if ($Device.port -and "$($Device.port)".Trim()) {
        if (-not [int]::TryParse("$($Device.port)".Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) { throw "Port '$($Device.port)' is not valid" }
    }
    if ($type -eq 'tcp' -and $port -eq 0) { throw 'TCP checks need a port' }

    $timeout = 0
    if ($Device.timeoutMs -and "$($Device.timeoutMs)".Trim()) {
        [void][int]::TryParse("$($Device.timeoutMs)", [ref]$timeout)
        if ($timeout -lt 200 -or $timeout -gt 30000) { throw 'Timeout must be between 200 and 30000 ms' }
    }
    $warn = 0
    if ($Device.latencyWarnMs -and "$($Device.latencyWarnMs)".Trim()) { [void][int]::TryParse("$($Device.latencyWarnMs)", [ref]$warn) }

    $name = ([string]$Device.name).Trim()
    if (-not $name) { $name = $hostName }

    $d.id            = if ($Device.id) { [string]$Device.id } else { New-NPId }
    $d.name          = $name
    $d.host          = $hostName
    $d.type          = $type
    $d.port          = $port
    $d.group         = ([string]$Device.group).Trim()
    $d.expect        = ([string]$Device.expect).Trim()
    $d.match         = ([string]$Device.match).Trim()
    $d.timeoutMs     = $timeout
    $d.latencyWarnMs = $warn
    $d.ignoreCert    = ConvertTo-NPBool $Device.ignoreCert
    $d.paused        = ConvertTo-NPBool $Device.paused
    $d.notes         = ([string]$Device.notes).Trim()
    $d.created       = if ($Device.created) { $Device.created } else { Get-NPNow }
    return $d
}

function Get-NPDeviceKey { param([hashtable]$Device) ('{0}|{1}|{2}' -f $Device.type, ([string]$Device.host).ToLower(), $Device.port) }

# ---------------------------------------------------------------- secrets

Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue

# DPAPI, machine scope: readable by any account on this machine (the tasks run as SYSTEM), useless elsewhere.
function Protect-NPSecret {
    param([string]$Plain)
    if (-not $Plain) { return '' }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Plain)
    $enc = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Convert]::ToBase64String($enc)
}

function Unprotect-NPSecret {
    param([string]$Cipher)
    if (-not $Cipher) { return '' }
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Cipher), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function New-NPPasswordHash {
    param([string]$Password)
    $salt = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 50000)
    return 'pbkdf2$50000${0}${1}' -f [Convert]::ToBase64String($salt), [Convert]::ToBase64String($kdf.GetBytes(32))
}

function Test-NPPassword {
    param([string]$Password, [string]$Hash)
    $parts = $Hash -split '\$'
    if ($parts.Count -ne 4) { return $false }
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, [Convert]::FromBase64String($parts[2]), [int]$parts[1])
    $a = $kdf.GetBytes(32); $b = [Convert]::FromBase64String($parts[3])
    $diff = $a.Length -bxor $b.Length
    for ($i = 0; $i -lt [Math]::Min($a.Length, $b.Length); $i++) { $diff = $diff -bor ($a[$i] -bxor $b[$i]) }
    return $diff -eq 0
}

# ---------------------------------------------------------------- events

function Add-NPEvent {
    param([hashtable]$Event)
    if (-not $Event.ts) { $Event.ts = Get-NPNow }
    [IO.File]::AppendAllText((Get-NPPath events), (ConvertTo-NPJsonText $Event -Compress) + "`n", $script:Utf8)
}

function Get-NPEvents {
    param([int]$Limit = 200)
    $path = Get-NPPath events
    if (-not (Test-Path $path)) { return }
    $lines = [IO.File]::ReadAllLines($path, $script:Utf8)
    $start = [Math]::Max(0, $lines.Count - $Limit)
    $out = New-Object System.Collections.ArrayList
    for ($i = $lines.Count - 1; $i -ge $start; $i--) {
        if ($lines[$i].Trim()) { try { [void]$out.Add((ConvertFrom-NPJsonText $lines[$i])) } catch { } }
    }
    return $out.ToArray()   # call as @(Get-NPEvents)
}

function Limit-NPEvents {
    param([int]$Max = 5000, [int]$Keep = 3000)
    $path = Get-NPPath events
    if (-not (Test-Path $path)) { return }
    $lines = [IO.File]::ReadAllLines($path, $script:Utf8)
    if ($lines.Count -gt $Max) {
        [IO.File]::WriteAllLines($path, $lines[($lines.Count - $Keep)..($lines.Count - 1)], $script:Utf8)
    }
}

# ---------------------------------------------------------------- alerts

function Format-NPDuration {
    param([double]$Ms)
    $ts = [TimeSpan]::FromMilliseconds([Math]::Max(0, $Ms))
    if ($ts.TotalDays -ge 1) { return '{0}d {1}h' -f [int][Math]::Floor($ts.TotalDays), $ts.Hours }
    if ($ts.TotalHours -ge 1) { return '{0}h {1}m' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes }
    if ($ts.TotalMinutes -ge 1) { return '{0}m' -f [int][Math]::Floor($ts.TotalMinutes) }
    return '{0}s' -f [int]$ts.TotalSeconds
}

function ConvertTo-NPHtmlSafe { param([string]$s) [System.Net.WebUtility]::HtmlEncode($s) }

function Send-NPEmail {
    param([hashtable]$Config, [string]$Subject, [string]$Html)
    $s = $Config.smtp
    if (-not $s.server -or -not $s.from -or -not $s.to) { throw 'SMTP server, From and To are required' }
    $msg = New-Object System.Net.Mail.MailMessage
    $msg.From = $s.from
    foreach ($addr in ($s.to -split '[;,]')) { if ($addr.Trim()) { $msg.To.Add($addr.Trim()) } }
    $msg.Subject = $Subject
    $msg.SubjectEncoding = [Text.Encoding]::UTF8
    $msg.Body = $Html
    $msg.BodyEncoding = [Text.Encoding]::UTF8
    $msg.IsBodyHtml = $true
    $client = New-Object System.Net.Mail.SmtpClient($s.server, [int]$s.port)
    $client.EnableSsl = [bool]$s.useSsl
    $client.Timeout = 20000
    if ($s.username) {
        $client.Credentials = New-Object System.Net.NetworkCredential($s.username, (Unprotect-NPSecret $s.passwordEnc))
    }
    try { $client.Send($msg) } finally { $msg.Dispose(); $client.Dispose() }
}

function Send-NPWebhook {
    param([hashtable]$Config, [string]$Text)
    if (-not $Config.webhook.url) { throw 'Webhook URL is empty' }
    # "text" works for Slack / Teams / Mattermost / Google Chat, "content" for Discord.
    $body = ConvertTo-NPJsonText @{ text = $Text; content = $Text } -Compress
    Invoke-RestMethod -Uri $Config.webhook.url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 15 | Out-Null
}

# $Alerts: list of @{ kind = DOWN|RECOVERED|WARN|STILL DOWN|TEST; device = hashtable; message; duration }
function Send-NPAlert {
    param([hashtable]$Config, [object[]]$Alerts)
    if (-not $Alerts -or $Alerts.Count -eq 0) { return }
    $red = [char]::ConvertFromUtf32(0x1F534); $green = [char]::ConvertFromUtf32(0x1F7E2); $amber = [char]::ConvertFromUtf32(0x1F7E0)
    $down = @($Alerts | Where-Object { $_.kind -eq 'DOWN' -or $_.kind -eq 'STILL DOWN' }).Count
    $up   = @($Alerts | Where-Object { $_.kind -eq 'RECOVERED' }).Count
    $warn = @($Alerts | Where-Object { $_.kind -eq 'WARN' }).Count
    $bits = @()
    if ($down) { $bits += "$red $down down" }
    if ($warn) { $bits += "$amber $warn warning" }
    if ($up)   { $bits += "$green $up recovered" }
    if (-not $bits) { $bits += 'Test alert' }
    $subject = '[{0}] {1}' -f $Config.siteName, ($bits -join ' | ')

    $colors = @{ 'DOWN' = '#ff4d6d'; 'STILL DOWN' = '#ff4d6d'; 'RECOVERED' = '#2ee6a6'; 'WARN' = '#ffb547'; 'TEST' = '#7aa2ff' }
    $rows = foreach ($a in $Alerts) {
        $c = $colors[$a.kind]; if (-not $c) { $c = '#7aa2ff' }
        $d = $a.device
        $target = $d.host; if ($d.port) { $target = "$($d.host):$($d.port)" }
        "<tr><td style='padding:10px 12px;border-bottom:1px solid #1e2a44'><span style='display:inline-block;padding:3px 9px;border-radius:999px;background:$c;color:#0b1020;font-weight:700;font-size:11px;letter-spacing:.5px'>$($a.kind)</span></td>" +
        "<td style='padding:10px 12px;border-bottom:1px solid #1e2a44;color:#e8edf8;font-weight:600'>$(ConvertTo-NPHtmlSafe $d.name)<div style='color:#8a96b3;font-weight:400;font-size:12px;font-family:Consolas,monospace'>$(ConvertTo-NPHtmlSafe $d.type) &middot; $(ConvertTo-NPHtmlSafe $target)</div></td>" +
        "<td style='padding:10px 12px;border-bottom:1px solid #1e2a44;color:#b8c2da;font-size:13px'>$(ConvertTo-NPHtmlSafe $a.message)$(if ($a.duration) { "<div style='color:#8a96b3;font-size:12px'>$($a.duration)</div>" })</td></tr>"
    }
    $when = (Get-Date).ToString('dddd, MMM d yyyy  HH:mm:ss')
    $html = @"
<div style="background:#070b16;padding:28px 0;font-family:'Segoe UI',Arial,sans-serif">
 <table align="center" width="640" cellpadding="0" cellspacing="0" style="background:#0d1428;border:1px solid #1e2a44;border-radius:14px;overflow:hidden">
  <tr><td style="padding:22px 24px;background:linear-gradient(90deg,#0d1428,#141f3d);border-bottom:1px solid #1e2a44">
   <div style="color:#2ee6a6;font-size:12px;letter-spacing:3px;font-weight:700">NETPULSE ALERT</div>
   <div style="color:#ffffff;font-size:20px;font-weight:700;margin-top:4px">$(ConvertTo-NPHtmlSafe $Config.siteName)</div>
   <div style="color:#8a96b3;font-size:12px;margin-top:4px">$when &middot; from $env:COMPUTERNAME</div>
  </td></tr>
  <tr><td><table width="100%" cellpadding="0" cellspacing="0">$($rows -join '')</table></td></tr>
  <tr><td style="padding:14px 24px;color:#5d6a89;font-size:11px">Sent by NetPulse. Open the dashboard on $env:COMPUTERNAME for live status.</td></tr>
 </table>
</div>
"@
    $text = $subject + "`n" + (($Alerts | ForEach-Object { '- {0}: {1} ({2}) {3}' -f $_.kind, $_.device.name, $_.device.host, $_.message }) -join "`n")

    $errors = @()
    if ($Config.smtp.enabled) {
        try { Send-NPEmail -Config $Config -Subject $subject -Html $html; Write-NPLog "Email sent: $subject" }
        catch { $errors += "Email: $($_.Exception.GetBaseException().Message)"; Write-NPLog "Email failed: $($_.Exception.GetBaseException().Message)" 'ERROR' }
    }
    if ($Config.webhook.enabled) {
        try { Send-NPWebhook -Config $Config -Text $text; Write-NPLog 'Webhook sent' }
        catch { $errors += "Webhook: $($_.Exception.GetBaseException().Message)"; Write-NPLog "Webhook failed: $($_.Exception.GetBaseException().Message)" 'ERROR' }
    }
    return , $errors
}

# ---------------------------------------------------------------- scheduled tasks

function Set-NPMonitorSchedule {
    param([int]$Minutes)
    if ($Minutes -lt 1) { $Minutes = 1 }
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(20) -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
    Set-ScheduledTask -TaskName $script:MonitorTaskName -Trigger $trigger -ErrorAction Stop | Out-Null
}

function Get-NPTaskInfo {
    $info = @{ installed = $false }
    try {
        $t = Get-ScheduledTask -TaskName $script:MonitorTaskName -ErrorAction Stop
        $i = $t | Get-ScheduledTaskInfo
        $info.installed = $true
        $info.state = [string]$t.State
        $info.lastResult = $i.LastTaskResult
        if ($i.NextRunTime) { $info.nextRun = ([DateTimeOffset]$i.NextRunTime.ToUniversalTime()).ToUnixTimeMilliseconds() }
    } catch { }
    return $info
}

function Start-NPMonitorNow {
    try { Start-ScheduledTask -TaskName $script:MonitorTaskName -ErrorAction Stop; return 'task' }
    catch {
        $ps = (Get-Process -Id $PID).Path
        Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $script:Root 'Monitor.ps1')`"") -WindowStyle Hidden
        return 'process'
    }
}

Export-ModuleMember -Function * -Variable DeviceTypes
