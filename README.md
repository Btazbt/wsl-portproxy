# wsl-portproxy

Forward listening TCP ports from NAT-mode WSL2 to the Windows LAN IP, so other devices on your network can reach services running inside WSL or Docker in WSL.

The script finds your Windows LAN IPv4 address and the current WSL2 IP, lists the TCP ports listening inside WSL, and creates the matching `netsh interface portproxy` rules and Windows Firewall inbound rules (`WSL-Forward-<port>`).

## Why it is idempotent

The WSL2 IP can change after a reboot, so this script is often scheduled to run every few minutes. A naive version deletes and re-adds every `portproxy` rule on each run, even when nothing changed. Repeatedly deleting and re-adding `netsh portproxy` rules can crash the Windows **IP Helper** service (`iphlpsvc`), and while that service is stopped, none of the forwarded ports (for example 80 and 443) are reachable from the LAN.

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
- Administrator rights for Task Scheduler if you schedule it.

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

WSL2 gets a new IP after restarts, so schedule the script to run at startup and periodically:

1. Open **Task Scheduler** and choose **Create Task**.
2. **General** tab: give it a name, select **Run whether user is logged on or not**, and check **Run with highest privileges**.
3. **Triggers** tab: add **At startup**, and optionally **At log on**. If you add a repeating trigger (for example every 15 minutes), add it only **once**. Two overlapping repeating triggers make the script run twice as often for no benefit.
4. **Actions** tab: start a program
   - Program: `powershell.exe`
   - Arguments: `-NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\wsl-portproxy.ps1"`
   - Add `-Distro <name>` if you want a distribution other than the default.
5. Save the task and enter an administrator account when prompted.

Because unchanged runs make no changes, running it every 15 minutes is cheap and does not churn `portproxy` rules.

## Security and behavior notes

- **Ports that are forwarded:** TCP `80`, `443`, and every TCP port above `1023` that is listening inside WSL. This includes services that only listen on `127.0.0.1` inside WSL, such as databases or admin panels.
- **Firewall profile:** The `WSL-Forward-<port>` rules are created for **all** profiles (`Any`), including Public networks. That is reasonable on a trusted home LAN or a dedicated home server. On a laptop that joins untrusted or public Wi-Fi, restrict the rules afterwards (for example set them to the Private profile, or limit remote addresses to your LAN subnet), or remove rules for ports you do not want exposed.
- **Stale-rule cleanup (step 5):** After handling the ports found in WSL, the script looks at every other `portproxy` rule that listens on the Windows LAN IP. If such a rule points at an IP other than the current WSL IP, the script repoints it to the current WSL IP, keeping its connect port. This also affects manual rules you created yourself on that LAN IP for something other than WSL. Rules listening on `0.0.0.0` or other addresses are left alone.
- **Stopped services:** The script does not remove rules for ports that are no longer listening in WSL.
- **LAN IP detection:** The script picks the first IPv4 address on an adapter whose name contains `Ethernet`, `Wi-Fi`, or `Wireless` (excluding `vEthernet`). If none match, for example on a non-English Windows, it falls back to the first DHCP-assigned IPv4 address.
- **Alternative on Windows 11:** If you do not need NAT mode, WSL2 mirrored networking (`networkingMode=mirrored` under `[wsl2]` in `%UserProfile%\.wslconfig`) lets LAN clients reach WSL services without `netsh portproxy` at all. Restart WSL after changing it and check that your services and firewall rules still behave as expected.
