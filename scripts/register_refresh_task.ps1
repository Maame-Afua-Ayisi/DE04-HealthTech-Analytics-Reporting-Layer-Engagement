<#
.SYNOPSIS
  Registers the documented refresh schedule in Windows Task Scheduler:
    02:00 every night  - refresh the reporting layer (extract, validate, load)
    06:30 every day    - health check; a non-zero exit code marks the task as failed
.EXAMPLE
  .\scripts\register_refresh_task.ps1 -Factor 4
  .\scripts\register_refresh_task.ps1 -Unregister
#>
param([int]$Factor = 4, [switch]$Unregister)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$names = @('HealthTech reporting refresh', 'HealthTech reporting health check')

if ($Unregister) {
    foreach ($n in $names) { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue }
    Write-Host 'Scheduled tasks removed.'
    exit 0
}

# Both tasks run healthtech.ps1 (next to this script) with a different command.
$entry = Join-Path $PSScriptRoot 'healthtech.ps1'
$refresh = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $root `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$entry`" refresh --factor $Factor --triggered-by scheduled"
$health = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $root `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$entry`" health --factor $Factor"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)

Register-ScheduledTask -TaskName $names[0] -Action $refresh -Settings $settings `
    -Trigger (New-ScheduledTaskTrigger -Daily -At 2:00am) -Description 'Nightly refresh of the HealthTech reporting layer' -Force | Out-Null
Register-ScheduledTask -TaskName $names[1] -Action $health -Settings $settings `
    -Trigger (New-ScheduledTaskTrigger -Daily -At 6:30am) -Description 'Morning health check; task shows as failed if numbers cannot be trusted' -Force | Out-Null
Write-Host "Registered: $($names -join ', ') (factor $Factor). Logs: $root\logs"
