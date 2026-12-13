#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Forwards listening TCP ports from NAT-mode WSL2 to the Windows LAN IP.

.DESCRIPTION
    Detects the Windows LAN IPv4 address and the WSL2 IP address, finds the TCP
    ports listening inside WSL (ports 80, 443 and any port above 1023), and
    creates netsh portproxy rules plus Windows Firewall inbound rules
    (WSL-Forward-<port>) so other devices on the LAN can reach those services.

    The script is idempotent: it reads the current portproxy rules and the
    WSL-Forward-* firewall rules once per run, and only adds or replaces a rule
    when it is missing or stale. When nothing has changed, no netsh portproxy
    or firewall changes are made. This avoids repeated delete/re-add churn that
    can crash the Windows IP Helper service (iphlpsvc).

.PARAMETER Distro
    Optional name of the WSL distribution to use, as shown by "wsl -l -v"
    (for example "Ubuntu-24.04"). When omitted, the default WSL distribution
    is used.

.EXAMPLE
    .\wsl-portproxy.ps1

    Uses the default WSL distribution.

.EXAMPLE
    .\wsl-portproxy.ps1 -Distro Ubuntu-24.04

    Uses the WSL distribution named Ubuntu-24.04.

.NOTES
    Run from an elevated (Administrator) PowerShell session.
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$Distro
)

# ================================================
# WSL Auto Port Forward Script
# Binds Windows LAN IP -> WSL host-side interface for WSL services
# Run as Administrator
#
# 2026-12-12: made idempotent. Rules are only added/replaced when missing
# or pointing somewhere else. Unchanged runs make NO netsh portproxy or
# firewall changes (repeated delete/re-add of portproxy rules was crashing
# the IP Helper service, iphlpsvc).
# ================================================

$ErrorActionPreference = "Stop"

Write-Host "=== WSL Port Forwarding Script ===" -ForegroundColor Cyan

# 1. Get Windows main LAN IP (Ethernet or Wi-Fi)
$winIP = (Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object {
        ($_.InterfaceAlias -like "*Ethernet*" -or $_.InterfaceAlias -like "*Wi-Fi*" -or $_.InterfaceAlias -like "*Wireless*") -and $_.InterfaceAlias -notlike "vEthernet*"
    } |
    Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -notlike "127.*" } |
    Select-Object -First 1).IPAddress

if (-not $winIP) {
    $winIP = (Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.PrefixOrigin -eq "Dhcp" -and $_.IPAddress -notlike "169.254.*" -and $_.InterfaceAlias -notlike "vEthernet*" } |
        Select-Object -First 1).IPAddress
}

if (-not $winIP) {
    Write-Host "[ERROR] Could not determine Windows LAN IP." -ForegroundColor Red
    exit 1
}

Write-Host "Windows LAN IP : $winIP" -ForegroundColor Green

# 2. Get WSL distro IP address
# Build the optional "-d <distro>" arguments once; empty when -Distro is omitted
$wslDistroArgs = @()
if ($Distro) { $wslDistroArgs = @('-d', $Distro) }

$wslIP = wsl @wslDistroArgs hostname -I | ForEach-Object { $_.Trim().Split()[0] }

if (-not $wslIP) {
    Write-Host "[ERROR] Could not determine WSL IP. Is WSL running?" -ForegroundColor Red
    exit 1
}

Write-Host "WSL distro IP : $wslIP" -ForegroundColor Green

# 3. Get listening ports inside WSL
Write-Host ([string][char]10 + "Scanning listening ports in WSL...") -ForegroundColor Cyan

# Run ss inside WSL and parse output in PowerShell to avoid complex quoting
$ssOutput = wsl @wslDistroArgs -- bash -lc "ss -tlnp 2>/dev/null"
$ports = @()
foreach ($line in $ssOutput -split ([string][char]10)) {
    if ($line -match 'LISTEN.*\s(\S+):(\d+)\s') {
        $p = [int]$matches[2]
        if ( $p -eq 80 -or $p -eq 443 -or ($p -gt 1023 -and $p -ne 22) ) { $ports += $p }
    }
}
$ports = $ports | Sort-Object -Unique

if (-not $ports -or $ports.Count -eq 0) {
    Write-Host "No high ports found listening in WSL." -ForegroundColor Yellow
    exit 0
}

Write-Host "Found ports: $($ports -join ', ')" -ForegroundColor Green

# --- Helpers: read current state once per run ---
function Get-PortProxyRules {
    $rules = @()
    foreach ($line in (netsh interface portproxy show v4tov4)) {
        if ($line -match '^\s*(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s*$') {
            $rules += [pscustomobject]@{
                ListenAddress  = $matches[1]
                ListenPort     = [int]$matches[2]
                ConnectAddress = $matches[3]
                ConnectPort    = [int]$matches[4]
            }
        }
    }
    return $rules
}

function Test-FirewallRuleOk([string]$name, [int]$port) {
    # OK = exactly one enabled inbound Allow rule for TCP <port>, any profile/addresses (what the old script created)
    $fw = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
    if ($fw.Count -ne 1) { return $false }
    $r = $fw[0]
    if ("$($r.Enabled)" -ne 'True' -or "$($r.Direction)" -ne 'Inbound' -or "$($r.Action)" -ne 'Allow' -or "$($r.Profile)" -ne 'Any') { return $false }
    $pf = $r | Get-NetFirewallPortFilter
    if ("$($pf.Protocol)" -ne 'TCP' -or "$($pf.LocalPort)" -ne "$port" -or "$($pf.RemotePort)" -ne 'Any') { return $false }
    $af = $r | Get-NetFirewallAddressFilter
    if ("$($af.LocalAddress)" -ne 'Any' -or "$($af.RemoteAddress)" -ne 'Any') { return $false }
    $ap = $r | Get-NetFirewallApplicationFilter
    if ("$($ap.Program)" -ne 'Any') { return $false }
    return $true
}

$proxyRules = @(Get-PortProxyRules)
$changed = 0
$unchanged = 0

# 4. Create/refresh portproxy + firewall rules, only where needed
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
foreach ($port in $ports) {
    $portChanged = $false

    $existing = @($proxyRules | Where-Object { $_.ListenAddress -eq $winIP -and $_.ListenPort -eq $port })
    $proxyOk = ($existing.Count -eq 1 -and $existing[0].ConnectAddress -eq $wslIP -and $existing[0].ConnectPort -eq $port)

    if (-not $proxyOk) {
        if ($existing.Count -gt 0) {
            # Exists but stale (wrong WSL IP/port) or duplicated: replace it
            netsh interface portproxy delete v4tov4 listenaddress=$winIP listenport=$port 2>$null | Out-Null
        }
        $ppOut = netsh interface portproxy add v4tov4 listenaddress=$winIP listenport=$port connectaddress=$wslIP connectport=$port 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[ERROR] Failed to forward ${winIP}:$port -> ${wslIP}:$port : $ppOut" -ForegroundColor Red
            exit 1
        }
        $portChanged = $true
        Write-Host "Portproxy updated: ${winIP}:$port -> ${wslIP}:$port" -ForegroundColor Yellow
    }

    if (-not (Test-FirewallRuleOk "WSL-Forward-$port" $port)) {
        netsh advfirewall firewall delete rule name="WSL-Forward-$port" 2>$null | Out-Null
        $fwOut = netsh advfirewall firewall add rule name="WSL-Forward-$port" dir=in action=allow protocol=TCP localport=$port 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[ERROR] Failed to add firewall rule for port $port : $fwOut" -ForegroundColor Red
            exit 1
        }
        $portChanged = $true
        Write-Host "Firewall rule updated: WSL-Forward-$port" -ForegroundColor Yellow
    }

    if ($portChanged) { $changed++ } else {
        $unchanged++
        Write-Host "Unchanged: ${winIP}:$port -> ${wslIP}:$port" -ForegroundColor Green
    }
}

# 5. Stale WSL-IP cleanup: any other rule listening on this LAN IP that still points
#    at a different WSL IP gets repointed. Rules on 0.0.0.0 or other addresses are never touched.
foreach ($rule in $proxyRules) {
    if ($rule.ListenAddress -ne $winIP) { continue }
    if ($ports -contains $rule.ListenPort) { continue }
    if ($rule.ConnectAddress -eq $wslIP) { continue }
    $lp = $rule.ListenPort
    $cp = $rule.ConnectPort
    netsh interface portproxy delete v4tov4 listenaddress=$winIP listenport=$lp 2>$null | Out-Null
    $ppOut = netsh interface portproxy add v4tov4 listenaddress=$winIP listenport=$lp connectaddress=$wslIP connectport=$cp 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[ERROR] Failed to repoint ${winIP}:$lp -> ${wslIP}:$cp : $ppOut" -ForegroundColor Red
        exit 1
    }
    $changed++
    Write-Host "Portproxy repointed (stale WSL IP): ${winIP}:$lp -> ${wslIP}:$cp" -ForegroundColor Yellow
}
$ErrorActionPreference = $prevEAP

Write-Host ([string][char]10 + "[OK] All done! Changed: $changed  Unchanged: $unchanged") -ForegroundColor Yellow
Write-Host "You can now access WSL services via: http://${winIP}:<port>" -ForegroundColor Cyan
exit 0
