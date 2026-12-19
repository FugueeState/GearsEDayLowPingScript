<#
.SYNOPSIS
Blocks UDP traffic from Gears of War: E-Day to selected Azure regions that are slower than a latency limit.

.DESCRIPTION
Measures TCP connect latency to each region in $regions (storage endpoint, falling back to the
Azure AI gateway) and blocks those at or above $maxPingMs (firewall group "Gears Local Region Steering").
Region IP ranges come from the newest Azure Service Tags JSON, downloaded to a temp folder when
the rules are built. Rules are created disabled, enabled just before launch, and disabled again
when the game exits. They are rebuilt only when the set of blocked regions, the rule settings or
the game location change. The game's install folder is found automatically (running process,
.GamingRoot files, name scan). If not started as administrator, the script relaunches itself
elevated (UAC prompt). It also checks the GitHub repo for a newer version.

.PARAMETER Rebuild
Deletes and recreates all rules.

.PARAMETER Off
Disables the rules and exits without launching the game.

.PARAMETER TestOnly
Measures the regions and prints the table, then exits without changing anything.

.PARAMETER SkipUpdateCheck
Don't look for a newer version of this script.

.PARAMETER AutoUpdate
Install a newer version without asking.

.EXAMPLE
.\gears.ps1 -TestOnly
Shows each region's latency and whether it would be blocked.

.EXAMPLE
.\gears.ps1
Measures, rebuilds rules if the blocked set changed, then launches the game.
#>
param(
  [switch]$Rebuild,
  [switch]$Off,
  [switch]$TestOnly,
  [switch]$SkipUpdateCheck,
  [switch]$AutoUpdate
)

$ScriptVersion = [version]'1.0.6'     # bump this on every commit you want users to receive
$UpdateUrl     = 'https://raw.githubusercontent.com/FugueeState/GearsEDayLowPingScript/refs/heads/main/gears.ps1'

# --- Self-elevate if not running as administrator (not needed for -TestOnly) ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $TestOnly) {
  if (-not $PSCommandPath) { throw "Save this as a .ps1 file and run it from there so it can restart itself as admin." }
  $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File',"`"$PSCommandPath`"")
  if ($Rebuild)         { $argList += '-Rebuild' }
  if ($Off)             { $argList += '-Off' }
  if ($SkipUpdateCheck) { $argList += '-SkipUpdateCheck' }
  if ($AutoUpdate)      { $argList += '-AutoUpdate' }
  $hostExe = (Get-Process -Id $PID).Path
  try { Start-Process -FilePath $hostExe -ArgumentList $argList -Verb RunAs -ErrorAction Stop }
  catch { Write-Warning "Elevation was cancelled or failed: $($_.Exception.Message)" }
  return
}

# --- Update check (compares $ScriptVersion with the one in the repo) ---
if (-not $SkipUpdateCheck -and $PSCommandPath -and $UpdateUrl) {
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $remote = (Invoke-WebRequest -UseBasicParsing -Uri $UpdateUrl -TimeoutSec 5).Content
    $m = [regex]::Match($remote, "\`$ScriptVersion\s*=\s*\[version\]'([\d.]+)'")
    if ($m.Success -and [version]$m.Groups[1].Value -gt $ScriptVersion) {
      $newVer = [version]$m.Groups[1].Value
      Write-Host "A new version is available: v$newVer (you have v$ScriptVersion)." -ForegroundColor Yellow

      # refuse to install anything that doesn't even parse
      $errs = $null
      [void][Management.Automation.Language.Parser]::ParseInput($remote, [ref]$null, [ref]$errs)
      if ($errs) { throw "Downloaded script has syntax errors, not updating." }

      if ($AutoUpdate -or ((Read-Host "Update now? [Y/n]") -match '^(y|yes|)$')) {
        Copy-Item $PSCommandPath "$PSCommandPath.bak" -Force
        [IO.File]::WriteAllText($PSCommandPath, $remote, (New-Object Text.UTF8Encoding $true))
        Write-Host "Updated. Previous version saved as $PSCommandPath.bak. Restarting..." -ForegroundColor Green
        $fwd = foreach ($k in $PSBoundParameters.Keys) { "-$k" }
        & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @fwd -SkipUpdateCheck
        return
      }
    }
  } catch {
    Write-Warning "Update check skipped: $($_.Exception.Message)"
  }
}

# --- Settings ---
$regions = 'southcentralus','centralus','northcentralus','westus','westus2','eastus','eastus2','southeastasia','westeurope','northeurope'
$maxPingMs        = 50          # regions at or above this are blocked
$sampleCount      = 3           # timed rounds per region (after one warm-up round)
$timeoutMs        = 1500        # per-round connect timeout
$blockUnreachable = $true       # block regions that never answered
$alwaysAllow      = @()         # e.g. 'westeurope','northeurope' (never blocked, whatever the ping)
$alwaysBlock      = @()         # e.g. 'eastus2' (always blocked)
$scopeToProgram   = $false      # $true = rules only apply to GoWEDay.exe (did not block reliably); $false = all apps while enabled
$ruleProtocol     = 'UDP'       # 'Any' to also block TCP
$size             = 500         # max prefixes per firewall rule
$group            = 'Gears Local Region Steering'
$tempDir          = Join-Path $env:TEMP 'gears-azure-tags'
$exeRel           = 'FairlightConcept\Binaries\WinGDK\GoWEDay.exe'

if ($Off) { Disable-NetFirewallRule -Group $group -ErrorAction SilentlyContinue; "Rules disabled"; return }

# --- Azure Service Tags JSON (cached copy for the region list, fresh copy when building rules) ---
function Get-TagFile([bool]$Fresh) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
  $cached = Get-ChildItem $tempDir -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
  if ($cached -and -not $Fresh) { return $cached }
  try {
    $page = Invoke-WebRequest -UseBasicParsing -Uri 'https://www.microsoft.com/en-us/download/details.aspx?id=56519'
    $m = [regex]::Match($page.Content, 'https://download\.microsoft\.com/download/[^"''\s]+?ServiceTags_Public_\d+\.json')
    if (-not $m.Success) { throw "Could not find the JSON link on the download page." }
    $dest = Join-Path $tempDir ([IO.Path]::GetFileName($m.Value))
    Invoke-WebRequest -UseBasicParsing -Uri $m.Value -OutFile $dest
    $new = Get-Item $dest
    Write-Host "Downloaded: $($new.Name)" -ForegroundColor Cyan
    Get-ChildItem $tempDir -Filter '*.json' | Where-Object FullName -ne $new.FullName | Remove-Item -Force -ErrorAction SilentlyContinue
    return $new
  } catch {
    Write-Warning "Download failed: $($_.Exception.Message)"
    if ($cached) { Write-Warning "Using previously downloaded file: $($cached.Name)" }
    return $cached
  }
}

# --- Latency measurement: TCP connect time to port 443, all targets in parallel ---
function Measure-TcpLatency {
  param([string[]]$Targets, [int]$Port = 443)
  $items = foreach ($t in $Targets) {
    $c  = New-Object Net.Sockets.TcpClient
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try   { $task = $c.ConnectAsync($t, $Port); $ms = $null }
    catch { $task = $null; $ms = -1 }
    [pscustomobject]@{ Target = $t; Client = $c; Sw = $sw; Task = $task; Ms = $ms }
  }
  $clock = [Diagnostics.Stopwatch]::StartNew()
  do {
    $pending = 0
    foreach ($it in $items) {
      if ($null -ne $it.Ms) { continue }
      if ($it.Task.IsCompleted) {
        $it.Ms = if ($it.Task.Status -eq 'RanToCompletion') { $it.Sw.Elapsed.TotalMilliseconds } else { -1 }
      } else { $pending++ }
    }
    if ($pending) { [Threading.Thread]::Sleep(0) }
  } while ($pending -and $clock.ElapsedMilliseconds -lt $timeoutMs)
  $out = @{}
  foreach ($it in $items) {
    $out[$it.Target] = if ($null -ne $it.Ms) { $it.Ms } else { -1 }
    $it.Client.Dispose()
  }
  $out
}

function Measure-Hosts {
  param([hashtable]$Map)   # region -> host
  $targets = @($Map.Values)
  $null = Measure-TcpLatency -Targets $targets            # warm-up (DNS, routes)
  $acc = @{}
  for ($n = 0; $n -lt $sampleCount; $n++) {
    $round = Measure-TcpLatency -Targets $targets
    foreach ($k in $round.Keys) {
      if ($round[$k] -ge 0) { if (-not $acc.ContainsKey($k)) { $acc[$k] = @() }; $acc[$k] += $round[$k] }
    }
  }
  $res = @{}
  foreach ($region in $Map.Keys) {
    $v = $acc[$Map[$region]]
    if ($v) { $s = @($v | Sort-Object); $res[$region] = [math]::Round($s[[int][math]::Floor(($s.Count - 1) / 2)]) }
  }
  $res
}

# --- Region list: only the regions configured above that exist in the JSON ---
$file = Get-TagFile $false
if (-not $file) { throw "No Service Tags JSON available." }
$j = Get-Content $file.FullName -Raw | ConvertFrom-Json
$jsonRegions = @($j.values.name | Where-Object { $_ -match '^AzureCloud\.[a-z0-9]+$' } |
                 ForEach-Object { $_ -replace '^AzureCloud\.', '' })
$allRegions  = @($regions | Select-Object -Unique)
$unknown     = @($allRegions | Where-Object { $jsonRegions -notcontains $_ })
if ($unknown) {
  Write-Warning "Not found in the Azure JSON, ignored: $($unknown -join ', ')"
  $allRegions = @($allRegions | Where-Object { $unknown -notcontains $_ })
}
if (-not $allRegions) { throw "None of the configured regions exist in the Azure JSON." }

Write-Host "Measuring $($allRegions.Count) regions (limit: $maxPingMs ms)..." -ForegroundColor Cyan
$blobMap = @{}; foreach ($r in $allRegions) { $blobMap[$r] = "s8$r.blob.core.windows.net" }
$lat = Measure-Hosts $blobMap
$missing = @($allRegions | Where-Object { -not $lat.ContainsKey($_) })
if ($missing) {
  $cogMap = @{}; foreach ($r in $missing) { $cogMap[$r] = "$r.api.cognitive.microsoft.com" }
  $lat2 = Measure-Hosts $cogMap
  foreach ($k in $lat2.Keys) { $lat[$k] = $lat2[$k] }
}

$report = foreach ($r in $allRegions) {
  $ms = if ($lat.ContainsKey($r)) { $lat[$r] } else { $null }
  $action =
    if     ($alwaysAllow -contains $r) { 'ALLOW (FORCED)' }
    elseif ($alwaysBlock -contains $r) { 'BLOCK (FORCED)' }
    elseif ($null -eq $ms)             { if ($blockUnreachable) { 'BLOCK (no reply)' } else { 'allow (no reply)' } }
    elseif ($ms -ge $maxPingMs)        { 'BLOCK' }
    else                               { 'ALLOW' }
  [pscustomobject]@{ Region = $r; Ms = $ms; Action = $action }
}
$report | Sort-Object @{ e = { if ($null -eq $_.Ms) { 99999 } else { $_.Ms } } } | Format-Table -AutoSize
$blocked = @($report | Where-Object Action -like 'BLOCK*' | ForEach-Object Region)
Write-Host "Allowed: $($allRegions.Count - $blocked.Count)" -ForegroundColor Green -NoNewline
Write-Host "   Blocked: $($blocked.Count)" -ForegroundColor Red

if ($TestOnly) { return }
if (-not $blocked) { throw "Nothing would be blocked. Lower `$maxPingMs or check the table above." }

# --- Locate the game's install folder ---
# Xbox install folders, read from the hidden .GamingRoot file on each drive
function Get-GamingRootFolders {
  foreach ($d in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Z]:\\$' })) {
    $f = Join-Path $d.Root '.GamingRoot'
    if (-not [IO.File]::Exists($f)) { continue }
    $bytes = [IO.File]::ReadAllBytes($f)
    foreach ($off in 4, 8, 12) {                       # header size isn't verified, so try a few
      if ($bytes.Length -le $off) { continue }
      $str = [Text.Encoding]::Unicode.GetString($bytes, $off, $bytes.Length - $off)
      $rel = ($str -split "`0" | Where-Object { $_.Trim() } | Select-Object -First 1)
      if ($rel) {
        $p = Join-Path $d.Root $rel.Trim()
        if (Test-Path -LiteralPath $p) { $p }
      }
    }
    Join-Path $d.Root 'XboxGames'                      # default folder as a fallback
  }
}

function Find-EDayContentDir {
  # Game currently running: its own path is always the real one
  $p = Get-Process GoWEDay -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($p -and $p.Path) { return (Resolve-Path (Join-Path (Split-Path $p.Path) '..\..\..')).Path }

  # Xbox games folders from .GamingRoot: find the folder that contains GoWEDay.exe
  foreach ($root in (Get-GamingRootFolders | Select-Object -Unique)) {
    foreach ($dir in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
      $c = Join-Path $dir.FullName 'Content'
      if (Test-Path (Join-Path $c $exeRel)) { return $c }
    }
  }

  # Last resort: "Gears of War*" at a drive root or one level below it
  foreach ($d in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Z]:\\$' })) {
    $hits = @(Get-ChildItem $d.Root -Directory -ErrorAction SilentlyContinue |
              ForEach-Object { Get-ChildItem $_.FullName -Directory -Filter 'Gears of War*' -ErrorAction SilentlyContinue })
    $hits += Get-ChildItem $d.Root -Directory -Filter 'Gears of War*' -ErrorAction SilentlyContinue
    foreach ($h in $hits) {
      $c = Join-Path $h.FullName 'Content'
      if (Test-Path (Join-Path $c $exeRel)) { return $c }
    }
  }
}

$contentDir = Find-EDayContentDir
if (-not $contentDir) { throw "Couldn't find the game. Make sure it is installed through the Xbox app, or start it and run this script again." }

$launcher = Join-Path $contentDir 'start_protected_game.exe'
$gameExe  = Join-Path $contentDir $exeRel
if (-not (Test-Path $gameExe)) {
  $gameExe = (Get-ChildItem $contentDir -Recurse -Filter 'GoWEDay.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
}
if (-not $gameExe)              { throw "GoWEDay.exe not found under $contentDir" }
if (-not (Test-Path $launcher)) { throw "Launcher not found: $launcher" }
Write-Host "Game found in: $contentDir" -ForegroundColor Yellow

# --- Rebuild if: no rules, -Rebuild, game moved (when scoped), or the blocked set / rule settings changed ---
$sha  = [Security.Cryptography.SHA256]::Create()
$hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((($blocked | Sort-Object) -join ',') + "|$scopeToProgram|$ruleProtocol"))) -replace '-', '').Substring(0, 16)
$sig  = "gears-sig:$hash"

$existing  = Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue
$needBuild = $Rebuild -or -not $existing
if (-not $needBuild) {
  $oldProgram = $existing | Get-NetFirewallApplicationFilter | Select-Object -First 1 -ExpandProperty Program
  $oldSig     = $existing | Select-Object -First 1 -ExpandProperty Description
  if     ($scopeToProgram -and $oldProgram -ne $gameExe) { "Game location changed. Rebuilding."; $needBuild = $true }
  elseif ($oldSig -ne $sig)                              { "Blocked regions or rule settings changed. Rebuilding."; $needBuild = $true }
}

if ($needBuild) {
  $file = Get-TagFile $true            # always fetch the latest ranges when building
  if (-not $file) { throw "No Service Tags JSON available." }
  $j = Get-Content $file.FullName -Raw | ConvertFrom-Json

  Get-NetFirewallRule -DisplayName 'Block * UDP*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule

  ## Remove old rules if they still exist.
  Get-NetFirewallRule -Group 'Gears EU Steering' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Remove-NetFirewallRule

  foreach ($r in $blocked) {
    $ips = ($j.values | Where-Object name -eq "AzureCloud.$r").properties.addressPrefixes | Sort-Object -Unique
    if (-not $ips) { Write-Warning "$r : no prefixes found, skipping"; continue }
    for ($i = 0; $i -lt $ips.Count; $i += $size) {
      $chunk = $ips[$i..([Math]::Min($i + $size, $ips.Count) - 1)]
      $name  = "Block $r UDP $([int]($i/$size)+1)"
      try {
        $ruleArgs = @{
          DisplayName = $name; Group = $group; Direction = 'Outbound'; Action = 'Block'
          Protocol = $ruleProtocol; RemoteAddress = $chunk; Description = $sig
          Enabled = 'False'; ErrorAction = 'Stop'
        }
        if ($scopeToProgram) { $ruleArgs.Program = $gameExe }
        New-NetFirewallRule @ruleArgs | Out-Null
      } catch {
        Write-Warning "Failed on '$name': $($_.Exception.Message)"
        Write-Warning "If this says 'cannot find the file', run 'netsh advfirewall reset' and reboot."
        Write-Warning "This will reset your firewall rules, so be sure to back them up first!"
        return
      }
    }
  }
  Write-Host "Rules built: $((Get-NetFirewallRule -Group $group).Count) for $($blocked.Count) regions" -ForegroundColor Green
}

if (-not (Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue)) {
  throw "No rules in group '$group' after build. Nothing to enable."
}

# --- Launch the game with the rules on, turn them off afterwards ---
try {
  Enable-NetFirewallRule -Group $group
  $on  = @(Get-NetFirewallRule -Group $group | Where-Object Enabled -eq 'True').Count
  $all = @(Get-NetFirewallRule -Group $group).Count
  Write-Host "Firewall rules have been enabled ($on of $all). Launching game..." -ForegroundColor Green
  Start-Process -FilePath $launcher -WorkingDirectory (Split-Path $launcher)

  # The launcher exits early, so wait for the real game process
  $p = $null
  for ($i = 0; $i -lt 180 -and -not $p; $i++) {
    Start-Sleep -Seconds 1
    $p = Get-Process GoWEDay -ErrorAction SilentlyContinue
  }
  if ($p) {
    if ($scopeToProgram -and $p.Path -and $p.Path -ne $gameExe) {
      Write-Warning "The running game is at '$($p.Path)', but the rules were built for '$gameExe'."
      Write-Warning "Close the game and run this script again to rebuild the rules."
    }
    $p | Wait-Process
  } else { Write-Warning "Game process not seen within 3 minutes." }
}
finally {
  Disable-NetFirewallRule -Group $group
  Write-Host "Firewall rules have been disabled." -ForegroundColor Green
  Start-Sleep -Seconds 3
}