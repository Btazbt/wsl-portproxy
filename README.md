# wsl-portproxy

Forward listening TCP ports from NAT-mode WSL2 to the Windows LAN IP, so other devices on your network can reach services running inside WSL or Docker in WSL.

The script finds your Windows LAN IPv4 address and the current WSL2 IP, lists the TCP ports listening inside WSL, and creates the matching `netsh interface portproxy` rules and Windows Firewall inbound rules (`WSL-Forward-<port>`).

## Why it is idempotent

The WSL2 IP can change after a reboot, so `install-scheduled-task.ps1` runs this script at startup and every few minutes. A naive version deletes and re-adds every `portproxy` rule on each run, even when nothing changed. Repeatedly deleting and re-adding `netsh portproxy` rules can crash the Windows **IP Helper** service (`iphlpsvc`), and while that service is stopped, none of the forwarded ports (for example 80 and 443) are reachable from the LAN.

This version:

- Reads the existing `portproxy` table (`netsh interface portproxy show v4tov4`) once per run.
- Checks each existing `WSL-Forward-<port>` firewall rule and leaves it alone if it is already correct.
- Only adds or replaces a rule when it is missing or points somewhere else.
- Makes **no** `netsh portproxy` or firewall changes when everything already matches, and prints `Changed: 0  Unchanged: N`.
- Repoints other stale rules that listen on the Windows LAN IP but still point at an old WSL IP. Rules on `0.0.0.0` or any other listen address are never touched.

## Requirements

- Windows 10 or Windows 11 with WSL2 in the default NAT networking mode.
- Windows PowerShell 5.1 or PowerShell 7, **run as Administrator** (the script has `#Requires -RunAsAdministrator`).
- `ss` inside the WSL distribution (from the `iproute2` package, installed by default on Ubuntu).
- Administrator rights to install or remove the scheduled task (`install-scheduled-task.ps1`, which also has `#Requires -RunAsAdministrator`).

## Usage

Use the default WSL distribution:

```powershell
.\wsl-portproxy.ps1
```

Use a specific distribution (see names with `wsl -l -v`):

```powershell
.\wsl-portproxy.ps1 -Distro Ubuntu-24.04
```

Show the built-in help:

```powershell
Get-Help .\wsl-portproxy.ps1 -Full
```

Example output when nothing needs to change:

```text
Windows LAN IP : 192.168.x.x
WSL distro IP : 172.x.x.x
Unchanged: 192.168.x.x:443 -> 172.x.x.x:443
[OK] All done! Changed: 0  Unchanged: 5
```

## Run it automatically with Task Scheduler

WSL2 gets a new IP after a restart, so the forwarder needs to run at startup and again every few minutes. `install-scheduled-task.ps1` registers that task. Run it from an elevated PowerShell session. Re-running it updates the same task (`Register-ScheduledTask -Force`) instead of creating a second one.

Default install. The task is named `WSL-PortProxy`, uses the default WSL distribution, and repeats every 15 minutes:

```powershell
.\install-scheduled-task.ps1
```

Use a specific distribution (see names with `wsl -l -v`):

```powershell
.\install-scheduled-task.ps1 -Distro Ubuntu-24.04
```

Choose a different interval, from 1 to 1440 minutes:

```powershell
.\install-scheduled-task.ps1 -IntervalMinutes 5
```

Remove the task:

```powershell
.\install-scheduled-task.ps1 -Uninstall
```

After a successful install, run the task once immediately with the command the script prints:

```powershell
Start-ScheduledTask -TaskName 'WSL-PortProxy'
```

`-ScriptPath` defaults to `wsl-portproxy.ps1` beside the installer. `-User` defaults to the account running the installer (`USERDOMAIN\USERNAME`).

The task runs as that user, not as `SYSTEM`. `wsl.exe` only sees distributions registered for a Windows user, so a `SYSTEM` task cannot find the distro. Logon type is `S4U`: run whether or not that user is logged on, with highest privileges, and without storing a password. The account needs the **Log on as a batch job** right, which local Administrators have by default.

There is a single **At startup** trigger. Its repetition interval is `-IntervalMinutes`, and the repetition has no end time, so it keeps running indefinitely. Windows PowerShell 5.1 cannot set that repetition directly on an `-AtStartup` trigger; the installer copies `.Repetition` from a temporary `-Once` trigger that is never registered. That keeps the task to one trigger. Two overlapping repeating triggers would run the script twice as often for no benefit. If a run is still in progress, another start is ignored (`MultipleInstances IgnoreNew`). Each run is limited to 5 minutes. Unchanged runs do not rewrite `portproxy` rules, so a 15-minute interval does not churn the IP Helper service.

```powershell
Get-Help .\install-scheduled-task.ps1 -Full
```

### Manual setup

You can create the same task by hand. Use one **At startup** trigger that repeats indefinitely at the interval you want. Start `powershell.exe` with `-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "<path-to>\wsl-portproxy.ps1"`, and append `-Distro "<name>"` when you need a distribution other than the default. Run it as the user who owns the WSL distro (not `SYSTEM`), with highest privileges. Set **If the task is already running** to **Do not start a new instance**. Do not add a second repeating trigger.

## Security and behavior notes

- **Ports that are forwarded:** TCP `80`, `443`, and every TCP port above `1023` that is listening inside WSL. This includes services that only listen on `127.0.0.1` inside WSL, such as databases or admin panels.
- **Firewall profile:** The `WSL-Forward-<port>` rules are created for **all** profiles (`Any`), including Public networks. That is reasonable on a trusted home LAN or a dedicated home server. On a laptop that joins untrusted or public Wi-Fi, restrict the rules afterwards (for example set them to the Private profile, or limit remote addresses to your LAN subnet), or remove rules for ports you do not want exposed.
- **Stale-rule cleanup (step 5):** After handling the ports found in WSL, the script looks at every other `portproxy` rule that listens on the Windows LAN IP. If such a rule points at an IP other than the current WSL IP, the script repoints it to the current WSL IP, keeping its connect port. This also affects manual rules you created yourself on that LAN IP for something other than WSL. Rules listening on `0.0.0.0` or other addresses are left alone.
- **Stopped services:** The script does not remove rules for ports that are no longer listening in WSL.
- **LAN IP detection:** The script picks the first IPv4 address on an adapter whose name contains `Ethernet`, `Wi-Fi`, or `Wireless` (excluding `vEthernet`). If none match, for example on a non-English Windows, it falls back to the first DHCP-assigned IPv4 address.
- **Alternative on Windows 11:** If you do not need NAT mode, WSL2 mirrored networking (`networkingMode=mirrored` under `[wsl2]` in `%UserProfile%\.wslconfig`) lets LAN clients reach WSL services without `netsh portproxy` at all. Restart WSL after changing it and check that your services and firewall rules still behave as expected.
