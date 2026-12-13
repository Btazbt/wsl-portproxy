#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Creates, updates, or removes the scheduled task that runs wsl-portproxy.ps1.

.DESCRIPTION
    Registers one Windows scheduled task that starts at boot and repeats on a
    fixed interval. Re-running this script updates that same task. It calls
    Register-ScheduledTask -Force and does not add a second trigger.

    The task runs as the Windows user who owns the WSL distribution, not as
    SYSTEM. wsl.exe only sees distributions registered for a user account.
    Logon type is S4U: the task can run whether or not that user is logged on,
    with highest privileges, and no password is stored.

    Windows PowerShell 5.1 cannot pass -RepetitionInterval to an -AtStartup
    trigger. The script copies .Repetition from a temporary -Once trigger that
    is never registered, so the task has exactly one trigger. Omitting
    -RepetitionDuration on that temporary trigger makes the repetition continue
    indefinitely. If a run is still in progress, further starts are ignored.

.PARAMETER ScriptPath
    Full or relative path to wsl-portproxy.ps1. The default is wsl-portproxy.ps1
    in the same directory as this installer. The path is resolved and must
    exist, except when -Uninstall is set.

.PARAMETER TaskName
    Name of the scheduled task. The default is WSL-PortProxy.

.PARAMETER Distro
    Optional WSL distribution name, as shown by "wsl -l -v". When set, the
    scheduled action appends -Distro "<value>" so wsl-portproxy.ps1 uses that
    distribution instead of the default.

.PARAMETER IntervalMinutes
    How often the task repeats after startup, in minutes. Allowed range is
    1 through 1440. The default is 15.

.PARAMETER User
    Windows account that owns the WSL distribution, in DOMAIN\User form.
    The default is the account running this installer. Do not pass SYSTEM.
    wsl.exe distributions are per-user.

.PARAMETER Uninstall
    Removes the scheduled task if it is present. Does not require ScriptPath
    to exist.

.EXAMPLE
    .\install-scheduled-task.ps1

    Registers WSL-PortProxy for the default WSL distribution. The task starts
    at startup and repeats every 15 minutes.

.EXAMPLE
    .\install-scheduled-task.ps1 -Distro Ubuntu-24.04

    Same task, and the scheduled PowerShell arguments include
    -Distro "Ubuntu-24.04".

.EXAMPLE
    .\install-scheduled-task.ps1 -IntervalMinutes 5

    Repeats every 5 minutes instead of every 15 minutes.

.EXAMPLE
    .\install-scheduled-task.ps1 -Uninstall

    Unregisters WSL-PortProxy when that task exists.

.NOTES
    Run from an elevated (Administrator) PowerShell session.
    The account in -User needs the "Log on as a batch job" right. Members of
    Administrators have that right by default.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'wsl-portproxy.ps1'),

    [Parameter(Mandatory = $false)]
    [string]$TaskName = 'WSL-PortProxy',

    [Parameter(Mandatory = $false)]
    [string]$Distro,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 1440)]
    [int]$IntervalMinutes = 15,

    [Parameter(Mandatory = $false)]
    [string]$User = "$env:USERDOMAIN\$env:USERNAME",

    [Parameter(Mandatory = $false)]
    [switch]$Uninstall
)

# ================================================
# Install or remove the WSL-PortProxy scheduled task
# One At Startup trigger, repeating indefinitely
# Run as Administrator, as the user who owns the distro
# ================================================

$ErrorActionPreference = "Stop"

function Test-IsServiceAccount {
    param([string]$Account)
    $leaf = ($Account -replace '^.*\\', '').Trim().ToUpperInvariant() -replace '\s', ''
    return $leaf -in @('SYSTEM', 'LOCALSERVICE', 'NETWORKSERVICE', 'LOCALSYSTEM')
}

if ([string]::IsNullOrWhiteSpace($TaskName)) {
    Write-Host "[ERROR] -TaskName cannot be empty." -ForegroundColor Red
    exit 1
}

Write-Host "=== WSL PortProxy scheduled task ===" -ForegroundColor Cyan

if ($Uninstall) {
    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Host "Scheduled task '$TaskName' is not installed." -ForegroundColor Yellow
        exit 0
    }
    Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
    Write-Host "Removed scheduled task '$TaskName'." -ForegroundColor Green
    exit 0
}

if ([string]::IsNullOrWhiteSpace($User) -or $User.Trim() -eq '\') {
    Write-Host "[ERROR] -User must be the Windows account that owns the WSL distribution." -ForegroundColor Red
    exit 1
}
$User = $User.Trim()
if (Test-IsServiceAccount $User) {
    Write-Host "[ERROR] -User cannot be $User. wsl.exe distributions are per-user, so the task must run as the account that owns the distro, not a service account." -ForegroundColor Red
    exit 1
}

if ($Distro) { $Distro = $Distro.Trim() }

if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
    Write-Host "[ERROR] Could not find port-forward script: $ScriptPath" -ForegroundColor Red
    exit 1
}
$resolvedScript = (Resolve-Path -LiteralPath $ScriptPath).ProviderPath

if ($resolvedScript.Contains('"') -or ($Distro -and $Distro.Contains('"'))) {
    Write-Host "[ERROR] The script path and -Distro cannot contain double quotes." -ForegroundColor Red
    exit 1
}

# Action: powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "<path>" [-Distro "<name>"]
$arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$resolvedScript`""
if ($Distro) {
    $arguments += " -Distro `"$Distro`""
}
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments

# Windows PowerShell 5.1: -AtStartup does not accept -RepetitionInterval.
# Copy .Repetition from a temporary -Once trigger (never registered) so there
# is only ONE trigger. Omitting -RepetitionDuration repeats indefinitely.
# If this build requires a duration, [TimeSpan]::MaxValue is the same thing.
$trigger = New-ScheduledTaskTrigger -AtStartup
$interval = New-TimeSpan -Minutes $IntervalMinutes
try {
    $repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval $interval).Repetition
} catch {
    $repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval $interval -RepetitionDuration ([TimeSpan]::MaxValue)).Repetition
}
$repetition.StopAtDurationEnd = $false
$trigger.Repetition = $repetition

$principal = New-ScheduledTaskPrincipal -UserId $User -LogonType S4U -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

$minuteWord = 'minutes'
if ($IntervalMinutes -eq 1) { $minuteWord = 'minute' }
$description = "Forward NAT-mode WSL2 listening TCP ports to the Windows LAN IP. Starts at startup and repeats every $IntervalMinutes $minuteWord."
if ($Distro) { $description += " WSL distribution: $Distro." }

try {
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description $description `
        -Force | Out-Null
} catch {
    Write-Host "[ERROR] Could not register scheduled task '$TaskName': $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$quotedTaskName = $TaskName.Replace("'", "''")
Write-Host "Registered scheduled task '$TaskName'." -ForegroundColor Green
Write-Host "Run as        : $User" -ForegroundColor Green
Write-Host "Repeat every  : $IntervalMinutes $minuteWord, starting at startup (one trigger)" -ForegroundColor Green
Write-Host "Action        : powershell.exe $arguments" -ForegroundColor Green
Write-Host ([string][char]10 + "To run it once now:") -ForegroundColor Cyan
Write-Host "  Start-ScheduledTask -TaskName '$quotedTaskName'" -ForegroundColor Cyan
exit 0
