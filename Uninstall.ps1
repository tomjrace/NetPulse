<#
.SYNOPSIS
    Removes the NetPulse scheduled tasks and firewall rule. Add -RemoveFiles to delete the install folder too
    (that deletes your devices, settings and history).
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$InstallPath = (Join-Path $env:ProgramData 'NetPulse'),
    [switch]$RemoveFiles
)

foreach ($t in 'NetPulse-Web', 'NetPulse-Monitor') {
    if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $t -Confirm:$false
        Write-Host "Removed scheduled task $t" -ForegroundColor Green
    }
}
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'NetPulse' -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Get-NetFirewallRule -DisplayName 'NetPulse Dashboard' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Write-Host 'Removed firewall rule (if it existed)' -ForegroundColor Green

if ($RemoveFiles) {
    if (Test-Path $InstallPath) { Remove-Item $InstallPath -Recurse -Force; Write-Host "Deleted $InstallPath" -ForegroundColor Green }
} else {
    Write-Host "Files kept in $InstallPath (devices, settings, history). Use -RemoveFiles to delete them." -ForegroundColor Gray
}
