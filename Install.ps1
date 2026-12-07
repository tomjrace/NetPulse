<#
.SYNOPSIS
    Installs (or upgrades) NetPulse: copies the app, creates two scheduled tasks and opens the dashboard.

.DESCRIPTION
    NetPulse-Monitor  runs Monitor.ps1 every N minutes as SYSTEM (checks devices, sends alerts).
    NetPulse-Web      runs Server.ps1 at boot as SYSTEM (dashboard + API on http://localhost:<Port>/).
    Re-running the installer upgrades the scripts and keeps your devices, settings and history.

.PARAMETER InstallPath     Where NetPulse lives. Default: C:\ProgramData\NetPulse
.PARAMETER Port            Dashboard port. Default 8088.
.PARAMETER BindAll         Make the dashboard reachable from other PCs (adds a firewall rule for Domain/Private networks).
.PARAMETER LocalOnly       Undo -BindAll: listen on localhost only and remove the firewall rule.
.PARAMETER IntervalMinutes How often to check devices. Default 1.
.PARAMETER NoBrowser       Do not open the dashboard when done.

.EXAMPLE
    .\Install.ps1
.EXAMPLE
    .\Install.ps1 -BindAll -Port 8088 -IntervalMinutes 2
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$InstallPath = (Join-Path $env:ProgramData 'NetPulse'),
    [ValidateRange(1, 65535)] [int]$Port = 8088,
    [switch]$BindAll,
    [switch]$LocalOnly,
    [ValidateRange(1, 1440)] [int]$IntervalMinutes = 1,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
function Step($msg) { Write-Host "  > $msg" -ForegroundColor Cyan }
function Ok($msg)   { Write-Host "  + $msg" -ForegroundColor Green }

Write-Host ''
Write-Host '  NetPulse installer' -ForegroundColor Green
Write-Host '  ------------------' -ForegroundColor DarkGray

if ($PSVersionTable.PSVersion -lt [version]'5.1') { throw 'NetPulse needs Windows PowerShell 5.1 or newer.' }
if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { throw 'The ScheduledTasks module is missing (Windows 8 / Server 2012 or newer is required).' }

# ---------------------------------------------------------------- stop anything running
Step 'Stopping existing NetPulse tasks (if any)'
foreach ($t in 'NetPulse-Web', 'NetPulse-Monitor') {
    if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
}
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'NetPulse' -and $_.CommandLine -match 'Server\.ps1' -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# ---------------------------------------------------------------- copy files
$src = $PSScriptRoot
New-Item -ItemType Directory -Force -Path $InstallPath, (Join-Path $InstallPath 'www'), (Join-Path $InstallPath 'data') | Out-Null
if ((Resolve-Path $src).Path.TrimEnd('\') -ne (Resolve-Path $InstallPath).Path.TrimEnd('\')) {
    Step "Copying files to $InstallPath"
    foreach ($f in 'NetPulse.psm1', 'Monitor.ps1', 'Server.ps1', 'Install.ps1', 'Uninstall.ps1', 'README.md', 'devices-template.csv') {
        if (Test-Path (Join-Path $src $f)) { Copy-Item (Join-Path $src $f) (Join-Path $InstallPath $f) -Force }
    }
    Copy-Item (Join-Path $src 'www\*') (Join-Path $InstallPath 'www') -Recurse -Force
}
Get-ChildItem $InstallPath -Recurse -File | Unblock-File -ErrorAction SilentlyContinue

# Data folder: SYSTEM + Administrators only (it holds the encrypted SMTP password and password hash).
Step 'Locking down the data folder'
& icacls.exe (Join-Path $InstallPath 'data') /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null

# ---------------------------------------------------------------- config
Import-Module (Join-Path $InstallPath 'NetPulse.psm1') -Force -DisableNameChecking
$cfgPath = Get-NPPath config
$firstRun = -not (Test-Path $cfgPath)
$cfg = Get-NPConfig
if ($firstRun -or $PSBoundParameters.ContainsKey('Port'))            { $cfg.web.port = $Port }
if ($firstRun -or $PSBoundParameters.ContainsKey('IntervalMinutes')) { $cfg.intervalMinutes = $IntervalMinutes }
if ($BindAll)   { $cfg.web.bindAll = $true }
if ($LocalOnly) { $cfg.web.bindAll = $false }
Save-NPConfig $cfg
if (-not (Test-Path (Get-NPPath devices))) { Save-NPDevices @() }
$Port = [int]$cfg.web.port
Ok "Settings: port $Port, network access $(if ($cfg.web.bindAll) { 'ON' } else { 'off (localhost only)' }), check every $($cfg.intervalMinutes) min"

# ---------------------------------------------------------------- scheduled tasks
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Step 'Registering scheduled task NetPulse-Monitor'
$monAction = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $InstallPath `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $InstallPath 'Monitor.ps1')`""
$monTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes ([int]$cfg.intervalMinutes))
$monSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
    -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'NetPulse-Monitor' -Description 'NetPulse: checks network devices and sends alerts.' `
    -Action $monAction -Trigger $monTrigger -Settings $monSettings -Principal $principal -Force | Out-Null
Ok 'NetPulse-Monitor registered'

Step 'Registering scheduled task NetPulse-Web'
$webAction = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $InstallPath `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $InstallPath 'Server.ps1')`""
$webTrigger = New-ScheduledTaskTrigger -AtStartup
$webSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -DontStopOnIdleEnd
Register-ScheduledTask -TaskName 'NetPulse-Web' -Description 'NetPulse: dashboard web server.' `
    -Action $webAction -Trigger $webTrigger -Settings $webSettings -Principal $principal -Force | Out-Null
Ok 'NetPulse-Web registered'

# ---------------------------------------------------------------- firewall
$ruleName = 'NetPulse Dashboard'
Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
if ($cfg.web.bindAll) {
    Step "Opening TCP $Port in Windows Firewall (Domain + Private profiles)"
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Domain, Private | Out-Null
    Ok 'Firewall rule added'
}

# ---------------------------------------------------------------- start
Step 'Starting NetPulse'
Start-ScheduledTask -TaskName 'NetPulse-Web'
Start-ScheduledTask -TaskName 'NetPulse-Monitor'
$url = "http://localhost:$Port/"
$up = $false
for ($i = 0; $i -lt 20 -and -not $up; $i++) {
    Start-Sleep -Milliseconds 750
    try { Invoke-WebRequest -Uri ($url + 'api/status') -UseBasicParsing -TimeoutSec 3 | Out-Null; $up = $true }
    catch { if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 401) { $up = $true } }
}

Write-Host ''
if ($up) { Ok "Dashboard is live at $url" }
else { Write-Host "  ! The dashboard did not answer yet. Check $(Join-Path $InstallPath 'data\netpulse.log') and the NetPulse-Web task." -ForegroundColor Yellow }
if ($cfg.web.bindAll) { Write-Host "    From other PCs: http://$($env:COMPUTERNAME):$Port/   (set a dashboard password under Settings > Security)" -ForegroundColor Gray }
Write-Host "    Files: $InstallPath" -ForegroundColor Gray
Write-Host ''
if (-not $NoBrowser -and $up) { Start-Process $url }
