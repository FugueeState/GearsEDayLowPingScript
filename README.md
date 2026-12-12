# gears.ps1 – steer Gears of War: E-Day away from far-away Azure regions

Gears E-Day has no region picker or ping display. This script measures latency to a list of Azure
regions and blocks the slow ones, for the game's own process only, using Windows Firewall.
Fast (nearby) regions stay open, so matchmaking will only put you on servers that are within 50ms of your location.
This works for Social, Ranked and Horde matchmaking! The game might take a few seconds longer to get to the start menu, this is normal.
Anyone in your squad will also benefit from this. (Since you're the host.)

## Requirements

- Windows 10/11, PowerShell 7 (tested on 7.6.11)
- E-Day installed through the Xbox PC App
- Administrator rights (the script asks for them itself via a UAC prompt)

## Usage

Save the script as `gears.ps1` and run it from PowerShell:

```powershell
.\gears.ps1 -TestOnly   # measure regions and print the table; changes nothing
.\gears.ps1             # measure, (re)build rules if needed, launch the game
.\gears.ps1 -Rebuild    # force-recreate the rules with the latest Azure IP ranges
.\gears.ps1 -Off        # disable the rules (e.g. after an interrupted run)
```

Keep the elevated window open while you play. When the game exits, the rules are switched
off again.

## How it works

1. Reads the list of Azure regions in `$regions` and checks they exist in Microsoft's
   Azure Service Tags JSON (downloaded to `%TEMP%\gears-azure-tags`).
2. Measures TCP connect time to each region's public endpoint (ICMP ping is mostly blocked
   on Azure). Regions at or above `$maxPingMs` are blocked, the rest are allowed.
3. Creates outbound UDP block rules (group `Gears EU Steering`), scoped to `GoWEDay.exe`.
   They start disabled, are enabled just before launch and disabled after the game closes.
4. Rules are rebuilt only when the set of blocked regions or the game location changes.
5. The game's real install folder is found automatically: running process, path learned from
   an earlier launch, the hidden `.GamingRoot` files, then a folder-name scan.

## Settings (top of the script)

| Setting | Purpose |
| --- | --- |
| `$regions` | Azure regions to consider |
| `$maxPingMs` | Block regions at or above this latency (default 50) |
| `$alwaysAllow` / `$alwaysBlock` | Override the latency result for specific regions |
| `$blockUnreachable` | Block regions whose test endpoint never answers |
| `$contentOverride` | Manual path to the game's `Content` folder if auto-detection fails |

## Troubleshooting

- **Can't find matches / stuck searching:** you may have blocked every region the matchmaker
  offers. Raise `$maxPingMs`, or add the region you want to `$alwaysAllow`.
- **A nearby region shows `BLOCK (no reply)`:** its test endpoint didn't answer. Add it to
  `$alwaysAllow`.
- **Still landing on far servers:** check the rules' program path in `wf.msc` matches
  `(Get-Process GoWEDay).Path` while the game runs, then run with `-Rebuild`.
- **`New-NetFirewallRule` fails with "cannot find the file specified":** the firewall rule
  store is damaged. `netsh advfirewall reset` followed by a reboot fixed it before. This
  deletes custom firewall rules.

## Notes

- Latency is measured to a storage/gateway endpoint in each region, not to a game server, and
  from wherever your traffic exits (a VPN changes the results).
- Only UDP is blocked, and only for the game's executable.
- Remove everything with:
  `Get-NetFirewallRule -Group 'Gears EU Steering' | Remove-NetFirewallRule`
- This script was mostly vibe coded by Claude. I write PowerShell for a living so I did check the actual contents of this script for inaccuracies.