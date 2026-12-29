# build-stick.ps1 - self-contained bootstrap builder for an nv-uefi-unlocker
# Secure Boot Route B (MokManager hash-enrollment) boot stick.
#
# HOW TO USE (on the TARGET pc):
#   1. Format a USB stick FAT32 and copy ONLY this file onto it.
#   2. On that pc run:   powershell -ExecutionPolicy Bypass -File F:\build-stick.ps1
#      (F:\ = wherever this file lives; it builds the stick it sits on.)
#   3. It downloads everything pinned (nothing vendored), verifies sha256, builds
#      the stick root for THIS pc's GPU (-Family localhost auto-detects), stages
#      the shim + MokManager, then prints the next-boot enrollment steps.
#
# Pinned downloads (all sha256-verified before use):
#   - nv-uefi-unlocker v2.3.0-rc6 release zip  (loader + make-usbroot + assets)
#   - pe-sbat.exe from the v2.3.0-rc1 release page (.sbat patch tool)
#   - make-secureboot-cert.ps1 pinned to commit 3a2144d (verified revision)
#   - Ubuntu shim-signed 1.59+15.8-0ubuntu2 deb (MS-signed shim + MokManager)
#   - ssdiag-x86_64-windows-0.9.13.exe from the pinned tag's release page
#     (best-effort: only fetched for the TPC map snapshot in step 6.6)
#
# Optional: -TpcUnlock all-off | GPC0.TPC0 | GPC1.TPC4,GPC2.TPC0 ...
#   (omit it and the builder asks interactively after the 6.6 snapshot:
#   it lists the map's OFF/REC cells and writes \tx.ini on your pick)
#   writes \tx.ini to arm the TPC fuse-shadow unlock. tu10x: all-off OK;
#   ga102: explicit positions ONLY (all-off refused); Ada: tpc_unlock is not
#   supported from EFI (AD107 does explicit tpc_lock only; Ada TPC unlock is
#   the Windows ssdiag --ovr-race route). Writes are volatile shadows; a power
#   cycle reverts. tx.ini never affects the MOK hash (loader binary unchanged).
#
# Optional: -AdaOvr   Ada only: runs the documented in-OS TPC step directly
#   (ssdiag --ovr-race --sync-wpr --select <devid>, device id read from this
#   pc's GPU, relaunches elevated when needed). The race only takes effect
#   when the boot already has the stick unlock applied - a plain Ada build
#   offers this at the end (one y + one UAC), and this flag also runs it
#   standalone. Volatile: replay after every cold boot.
#
# Optional: -AdaOvrStartup   Ada only, one-time setup: installs the race as a
#   SYSTEM logon task (%ProgramData%\NV-Unlock\ssdiag.exe + ada-ovr.bat +
#   task "NV-Unlock AdaOvr" + a "NV-Unlock AdaOvr.bat" status entry in the
#   user's Startup folder), so every logon replays the volatile override
#   with no UAC prompt. Needs admin; verify via ada-ovr.log. A plain Ada
#   build offers this install at the end (one y + one UAC).
#
# Optional: -AutoRun   write \i_know_what_i_am_doing.txt to the stick so the
#   loader auto-runs the GPU transaction at every boot (5s countdown, any key
#   aborts) instead of waiting up to 30s for Space/Enter. A plain console build
#   offers this (default no); -AutoRun skips the question. Cosmetic to the MOK
#   hash; remove by deleting the file from the stick. Does NOT unlock anything
#   new - same transaction, just no keypress needed.
#
# Optional: -PayloadVariant NAME   swap the release GPU payload for a
#   sha-pinned experimental asset from the v2.3.0-rc-ampere-diag release,
#   staged under the loader's fixed name v67-<family>-four-plm.bin. A plain
#   build ASKS instead - a numbered offer per the detected family (ga102:
#   six/doors59, tu10x: doors328, ad102: feat-reconf; Enter = release
#   default), so no flag is needed; -PayloadVariant skips the ask. A rebuild
#   without choosing a variant restores the release payload - the maker
#   re-stages it every run. ga102: six | doors59 (59-write all-gates fallback - the remedy
#   when the loader logs "TPC-EDIT: CHECK FAILED preflight"); tu10x: doors328
#   (aggressive all-gates, TU102/TU104/TU106 only - never combine with
#   \tx-wdata-probe.txt); ad102: feat-reconf (dual-gate + empty
#   \tx-ada-feat-only.txt marker - the #369 Ada TPC route). Custom payloads
#   are not in the loader's pin list: expect a PROVENANCE MISMATCH warning at
#   boot (the expected fnv1a32 is printed when documented) - the loader
#   continues.
#
# Optional: -Label text   rename the built FAT32 volume (default NV-UNLOCK;
#   '' skips the rename). Cosmetic only - the volume label is not part of any
#   MOK hash; non-FAT32 roots are never touched.
#
# Optional: -Ssdiag PATH   override the ssdiag binary for the TPC map snapshot.
#   By default the builder downloads ssdiag-x86_64-windows-0.9.13.exe from the
#   pinned tag's release page (sha256-verified, cached in %TEMP%\nvuu-builder
#   like the other tools) - never a local copy. After the build it saves the
#   TPC/GPC map section of ssdiag's read-only deep scan to \tpc-map.txt on the
#   stick. The deep scan needs admin (it installs the pinned pmxdrv probe
#   driver for the duration): when the builder itself is not elevated it
#   launches a hidden elevated copy of this script with -TpcMapOnly (one UAC
#   prompt, no second window to read or close), waits for the scan, and prints
#   the map here; declining the prompt just skips the snapshot. A failed ssdiag
#   download just skips the step; the build always stays complete. -TpcMapOnly alone runs just the snapshot:
#   powershell -File build-stick.ps1 -TpcMapOnly
#
# Version channels (GitHub API, checked at run time):
#   -Check               print pinned vs latest stable/prerelease tags, then exit
#   -Channel stable      newest non-prerelease release
#   -Channel prerelease  newest of all releases
#   -Tag vX.Y.Z          exact tag
#   Non-pinned tags are verified against the release's own SHA256SUMS asset
#   (not hardcoded); only v2.3.0-rc6 is fully tested with this builder, and
#   anything older than 2.3.0-rcX predates the Route B toolchain - it warns.

param(
  [string]$Family    = 'localhost',
  [string]$TpcUnlock = '',
  [ValidateSet('pinned', 'stable', 'prerelease')]
  [string]$Channel   = 'pinned',
  [string]$Tag       = '',
  [switch]$Check,
  [string]$Label     = 'NV-UNLOCK',
  [string]$Ssdiag    = '',
  [ValidateSet('', 'six', 'doors59', 'doors328', 'feat-reconf')]
  [string]$PayloadVariant = '',
  [switch]$TpcMapOnly,
  [switch]$AdaOvr,
  [switch]$AdaOvrStartup,
  [switch]$AutoRun,
  [string]$Root      = $PSScriptRoot,
  [string]$Work      = (Join-Path $env:TEMP 'nvuu-builder')
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Step($m) { Write-Host ''; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Fail($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }

function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal $id
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch {
    return $false
  }
}

# ---- colour handling for the ssdiag map ------------------------------------
# ssdiag paints the map with ANSI VT codes on a real console but degrades to
# plain text when its output is piped; SSDIAG_COLOR=force (per its --help)
# pins the codes on even into a pipe, so tpc-map.txt carries the same colours
# the live scan shows. Printing: the codes render natively in Windows
# Terminal and in classic consoles once VT processing is enabled below; where
# VT cannot be enabled the codes are stripped so conhost never shows junk.
function ConvertFrom-Ansi($text) {
  return ($text -replace "$([char]27)\[[0-9;]*[A-Za-z]", '')
}
$script:VtReady = $null
function Test-VtConsole {
  if ($null -ne $script:VtReady) { return $script:VtReady }
  $script:VtReady = $false
  if ($env:WT_SESSION) { $script:VtReady = $true; return $true }
  try {
    if (-not ('NVUUVt' -as [type])) {
      Add-Type -Namespace NVUUVt -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern IntPtr GetStdHandle(int nHandle);
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern bool GetConsoleMode(IntPtr hConsole, out uint mode);
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern bool SetConsoleMode(IntPtr hConsole, uint mode);
'@
    }
    $h = [NVUUVt.Native]::GetStdHandle(-11)
    $m = [uint32]0
    if ([NVUUVt.Native]::GetConsoleMode($h, [ref]$m)) {
      $script:VtReady = [NVUUVt.Native]::SetConsoleMode($h, $m -bor 0x0004)
    }
  } catch { $script:VtReady = $false }
  return $script:VtReady
}
function Write-MapText($text) {
  if (Test-VtConsole) { Write-Host $text } else { Write-Host (ConvertFrom-Ansi $text) }
}

function Get-ResolvedFamily {
  # with -Family localhost the maker resolved the real family into
  # nvuu-stick.json; gate on that, not on the literal word 'localhost'
  $fam = $Family.ToLower()
  if ($fam -eq 'localhost' -and (Test-Path (Join-Path $Root 'nvuu-stick.json'))) {
    try { $fam = ([string](Get-Content (Join-Path $Root 'nvuu-stick.json') -Raw | ConvertFrom-Json).families).ToLower() } catch { }
  }
  return $fam
}

function Get-AdaDevId {
  # PCI device ids (e.g. 28e1) of every NVIDIA GPU visible to this pc, for the
  # in-OS ssdiag --select flag. The stick's nvuu-stick.json carries the family
  # only, so WMI is the source. Returns an array (possibly empty).
  $ids = @()
  try {
    $gpus = @(Get-CimInstance Win32_VideoController -ErrorAction Stop |
      Where-Object { $_.PNPDeviceID -match 'VEN_10DE' })
    foreach ($g in $gpus) {
      if ($g.PNPDeviceID -match 'DEV_([0-9A-Fa-f]{4})') {
        $id = $Matches[1].ToLower()
        if ($ids -notcontains $id) { $ids += $id }
      }
    }
  } catch { }
  return $ids
}

function Write-AdaOvrBat($path, $devid) {
  # the logon-race launcher installed by -AdaOvrStartup: waits for the driver
  # to settle, then runs the volatile override, logging everything next to
  # itself. Plain ASCII + CRLF (cmd.exe bats must not carry a BOM).
  $batLines = @(
    '@echo off'
    'rem NV-Unlock Ada TPC race - installed by build-stick.ps1 -AdaOvrStartup.'
    'rem Volatile GPU override: replayed at every logon. Log: ada-ovr.log'
    'rem Remove: schtasks /Delete /TN "NV-Unlock AdaOvr" /F (then delete this folder)'
    'ping -n 16 127.0.0.1 >nul'
    'echo ==== %DATE% %TIME% ==== >>"%~dp0ada-ovr.log"'
    ('"%~dp0ssdiag.exe" --ovr-race --sync-wpr --select ' + $devid + ' >>"%~dp0ada-ovr.log" 2>&1')
    'echo exit code %ERRORLEVEL% >>"%~dp0ada-ovr.log"'
  )
  [System.IO.File]::WriteAllText($path, ($batLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Write-AdaOvrStartupBat($path, $instDir) {
  # The visible Startup-folder entry installed by -AdaOvrStartup. The race
  # itself is fired by the SYSTEM logon task (no UAC); this bat is the status
  # check + pointer: it runs at every logon (instant, silent while the task is
  # present), can be run manually for an immediate race, and spells out the
  # file locations and removal right where the user can see them. The exe is
  # NOT kept here - Startup executes everything in it, and ssdiag.exe needs
  # the --ovr-race arguments that only the ProgramData bat carries.
  $stLines = @(
    '@echo off'
    'rem NV-Unlock Ada TPC race - installed by build-stick.ps1 -AdaOvrStartup.'
    'rem The race runs automatically at EVERY LOGON as the SYSTEM scheduled task'
    'rem "NV-Unlock AdaOvr" (at logon, highest, no UAC prompt). This file is the'
    'rem visible startup entry + status check; the race logs to ada-ovr.log.'
    ('rem files   : ' + $instDir + '\ssdiag.exe, ada-ovr.bat, ada-ovr.log')
    ('rem log     : ' + $instDir + '\ada-ovr.log (one entry per logon)')
    'rem run now : schtasks /Run /TN "NV-Unlock AdaOvr"'
    'rem remove  : schtasks /Delete /TN "NV-Unlock AdaOvr" /F, then delete the'
    'rem           files folder above and this file'
    'schtasks /Query /TN "NV-Unlock AdaOvr" >nul 2>&1'
    'if errorlevel 1 echo [NV-Unlock] scheduled task missing - re-run: build-stick.ps1 -AdaOvrStartup'
  )
  [System.IO.File]::WriteAllText($path, ($stLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

# OFF/REC cells of a TPC map are the unlock candidates: fuse/OFF and RECONF
# cuts with no DEF/CP marker. GPC-disabled rows and DEF/?? cells are not
# offered. Input may carry ANSI codes (SSDIAG_COLOR=force) - strip first.
function Get-TpcCandidates($mapLines) {
  $cands = @()
  # column width comes from the map's own header row (TPC0 TPC1 ... TPCn):
  # TPCs-per-GPC differs per chip (GA102 is 6; Turing/Ada rows can be wider or
  # narrower), so never hard-code a width - fall back to all cells if no header
  $cols = 0
  foreach ($ln in $mapLines) {
    $t = ConvertFrom-Ansi $ln
    if ($t -match '^\s*TPC0\s+TPC1') { $cols = ([regex]::Matches($t, 'TPC\d+')).Count; break }
  }
  foreach ($ln in $mapLines) {
    $t = ConvertFrom-Ansi $ln
    if ($t -notmatch '^\s*GPC\d') { continue }
    if ($t -match 'GPC disabled') { continue }
    $gpc = [regex]::Match($t, '^\s*(GPC\d)').Groups[1].Value
    $cells = [regex]::Matches($t, '\[(OFF| ON|REC|DEF|\?\? ?)\]')
    $limit = if ($cols -gt 0 -and $cells.Count -gt $cols) { $cols } else { $cells.Count }
    for ($c = 0; $c -lt $limit; $c++) {
      $kind = $cells[$c].Groups[1].Value.Trim()
      if ($kind -eq 'OFF' -or $kind -eq 'REC') {
        $cands += [pscustomobject]@{ Spec = "$gpc.TPC$c"; Kind = $kind }
      }
    }
  }
  return $cands
}

# Ada map check (no input needed): EFI-side tpc_unlock is refused on Ada, so
# the only question is whether there are RECONFIG cuts left to recover at all.
# Nothing recoverable = the chip is already fully unlocked (or simply has no
# cut TPCs): report that and skip. Otherwise list them and point at the route.
function Show-AdaTpcCheck($mapLines) {
  $cands = @(Get-TpcCandidates $mapLines)
  $rec = @($cands | Where-Object { $_.Kind -eq 'REC' })
  $off = @($cands | Where-Object { $_.Kind -eq 'OFF' })
  # stash the REC count for the end-of-build installer offer (the check itself
  # only prints; callers never need the value on the pipeline)
  $script:AdaTpcRecCount = $rec.Count
  if ($rec.Count -eq 0) {
    ''
    'Ada map check: no RECONFIG (REC) TPC cells on this map - nothing to unlock'
    '(the chip is already fully unlocked, or this card has no cut TPCs).'
  } else {
    ''
    "Ada map check: $($rec.Count) RECONFIG TPC cell(s) recoverable in-OS:"
    '  ' + (($rec | ForEach-Object { $_.Spec }) -join ', ')
    if ($off.Count -gt 0) { "  ($($off.Count) fuse/OFF cell(s) are NOT recoverable by the in-OS route)" }
    'Ada TPC unlock is not an EFI-side tx.ini: the y/N questions at the end of'
    'this build handle it (install the logon race, or run it once now with'
    '-AdaOvr). Full recipe + payload caveat: README "Ada TPC route" section.'
  }
}

# Interactive arming (console runs only, no -TpcUnlock given): number the
# candidates, take a pick ('a' = all), write \tx.ini byte-identical to what
# step 4 writes. Anything odd (no pick, bad numbers) just skips; Ada just
# runs the map check above (no tx.ini is ever written on Ada).
function Invoke-TpcUnlockAsk($mapLines) {
  $fam = Get-ResolvedFamily
  if ($fam -like 'ad*') { Show-AdaTpcCheck $mapLines; return }
  $cands = @(Get-TpcCandidates $mapLines)
  if ($cands.Count -eq 0) {
    'No OFF/REC unlock candidates on this map - tx.ini left unwritten.'
    return
  }
  ''
  'Unlock candidates on this map (OFF = fuse/OFF, REC = RECONF):'
  $i = 0
  foreach ($c in $cands) { $i++; Write-Host ("  [{0}] {1}  {2}" -f $i, $c.Spec, $c.Kind) }
  try { $ans = Read-Host 'Numbers to unlock (comma-separated), a for all, Enter to skip' } catch { $ans = $null }
  if (-not $ans -or -not $ans.Trim()) {
    'Skipped - tx.ini left unwritten (stick stays on the safe default).'
    return
  }
  $sel = @()
  if ($ans.Trim().ToLower() -eq 'a') {
    $sel = $cands
  } else {
    foreach ($p in ($ans -split ',')) {
      $n = 0
      if (-not [int]::TryParse($p.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt $cands.Count) {
        Write-Host "WARNING: ignoring '$($p.Trim())' - not a candidate number" -ForegroundColor Yellow
        continue
      }
      $sel += $cands[$n - 1]
    }
  }
  $seen = @{}; $uniq = @()
  foreach ($s in $sel) { if (-not $seen[$s.Spec]) { $seen[$s.Spec] = $true; $uniq += $s } }
  if ($uniq.Count -eq 0) {
    Write-Host 'No valid numbers given - tx.ini left unwritten.' -ForegroundColor Yellow
    return
  }
  $spec = ($uniq | ForEach-Object { $_.Spec }) -join ','
  $txPath = Join-Path $Root 'tx.ini'
  if (Test-Path $txPath) { 'note: existing tx.ini replaced' }
  Set-Content -Path $txPath -Value "tpc_unlock = $spec`n" -Encoding ascii -NoNewline
  "tx.ini armed    : tpc_unlock = $spec (family: $fam)"
  'Takes effect on the next stick boot (loader transaction); power cycle'
  'reverts the shadows. Re-run -TpcMapOnly any time to re-check the map.'
}

# Run ssdiag's read-only deep scan once, extract the TPC/GPC map section
# (table header -> experimentability verdict, + the trailing OFF = note when
# present) and save it to \tpc-map.txt on $root. Best effort: no map / no
# admin just warn; never throws past this function.
function Save-TpcMap($ss, $root) {
  Write-Host "ssdiag        : $ss"
  $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  $prevCol = $env:SSDIAG_COLOR
  try {
    # pin ssdiag's own colour codes on even into the pipe (its --help:
    # SSDIAG_COLOR=force) so the saved map keeps the live-scan colours
    $env:SSDIAG_COLOR = 'force'
    try { $ssOut = & $ss 2>&1 | Out-String } catch { $ssOut = '' }
  } finally {
    $ErrorActionPreference = $prevEAP
    if ($null -eq $prevCol) { Remove-Item Env:SSDIAG_COLOR -ErrorAction SilentlyContinue } else { $env:SSDIAG_COLOR = $prevCol }
  }
  $lines = $ssOut -split "`r?`n"
  $sIdx = -1
  for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*TPC0\s+TPC1') { $sIdx = $i; break } }
  $eIdx = -1
  if ($sIdx -ge 0) {
    for ($i = $sIdx; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -match '^\s*experimentability:') { $eIdx = $i; break }
    }
    if ($eIdx -lt 0) {
      for ($i = $sIdx; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[PASS\] TPC scan') { $eIdx = $i; break }
      }
    }
  }
  if ($sIdx -ge 0 -and $eIdx -gt $sIdx) {
    if (($eIdx + 1) -lt $lines.Count -and $lines[$eIdx + 1] -match '^\s+OFF =') { $eIdx++ }
    $section = @("tpc-map snapshot  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "ssdiag: $ss", '') + $lines[$sIdx..$eIdx]
    $mapPath = Join-Path $root 'tpc-map.txt'
    [System.IO.File]::WriteAllLines($mapPath, $section, (New-Object System.Text.UTF8Encoding($false)))
    foreach ($l in $section) { Write-MapText $l }
    Write-Host "saved         : $mapPath"
    return $section
  } elseif ($ssOut -match 'admin required') {
    Write-Host 'WARNING: ssdiag deep scan needs an elevated prompt - TPC map snapshot skipped' -ForegroundColor Yellow
  } else {
    Write-Host 'WARNING: ssdiag produced no TPC map section (no in-scope GPU?) - snapshot skipped' -ForegroundColor Yellow
  }
}

if (-not $Root) { Fail 'no -Root given and script was not run from a file (-File); pass -Root X:\' }
$AdaTpcMsg = ('Ada EFI-side tpc_unlock is not supported (loader gate: auto modes are Turing-only;' +
  ' AD107 supports explicit tpc_lock only; GA102 experimental explicit tpc_unlock/tpc_lock only).' +
  ' Ada TPC recovery is the in-OS ssdiag --ovr-race route - the "Ada TPC route"' +
  ' section of the stick README carries the full recipe (repo issue #369).')

# ---- pinned tool prerequisites (the release zip is resolved per channel) -----
$Repo = 'physicsdolphin/nv-uefi-unlocker'
$PinnedTag = 'v2.3.0-rc6'
$Pins = @(
  @{ Name = 'pe-sbat.exe'
     Url = "https://github.com/$Repo/releases/download/v2.3.0-rc1/pe-sbat-x86_64-windows-0.1.0.exe"
     Sha = 'E3699596EE0F68FE079226CA3D220E8B64D6BF2DE686723F0367123B006B981A' },
  @{ Name = 'make-secureboot-cert.ps1'
     Url = "https://raw.githubusercontent.com/$Repo/3a2144d24ebd7118f0087cd62a22d58d1f9511b3/tools/make-secureboot-cert.ps1"
     Sha = '9EA00686797EA76F894AE6DB918F59489FE2F7A378661AAA7EE429F3F01CCCB0' },
  @{ Name = 'shim-signed_1.59+15.8-0ubuntu2_amd64.deb'
     Url = 'https://archive.ubuntu.com/ubuntu/pool/main/s/shim-signed/shim-signed_1.59+15.8-0ubuntu2_amd64.deb'
     Sha = 'F8ED71CE2D91A304B6D5EB84997F846F331B554578BC02DBFE78E13AD8AC81A9' }
)

# ssdiag for the step 6.6 TPC map snapshot: fetched like the other pinned
# tools (same dl\ cache + sha256 verification) from the pinned tag's release
# page, but best-effort - a failed fetch skips the snapshot, never the build.
$SsdiagPin = @{
  Name = 'ssdiag-x86_64-windows-0.9.13.exe'
  Url = "https://github.com/$Repo/releases/download/$PinnedTag/ssdiag-x86_64-windows-0.9.13.exe"
  Sha = '12BA7DAC7BBE6BA4884CDCB309C8C839687C47EE6B59AB131CB57F1F86B4DDEA'
}

function Get-Pinned($p, $dir) {
  $dest = Join-Path $dir $p.Name
  if ((Test-Path $dest) -and ((Get-FileHash $dest -Algorithm SHA256).Hash -eq $p.Sha)) {
    Write-Host "cached   : $($p.Name)"
    return $dest
  }
  Write-Host "downloading: $($p.Name)"
  Invoke-WebRequest -Uri $p.Url -OutFile $dest -UseBasicParsing
  $h = (Get-FileHash $dest -Algorithm SHA256).Hash
  if ($h -ne $p.Sha) { Remove-Item $dest -Force; Fail "sha256 mismatch for $($p.Name)`n  got  $h`n  want $($p.Sha)" }
  $dest
}

# Best-effort fetch of the pinned ssdiag: same cache dir + sha256 check as
# Get-Pinned, but ANY problem returns $null (with a warning) instead of
# exiting, so the snapshot step can skip without killing the build.
function Get-SsdiagBestEffort($dir) {
  $dest = Join-Path $dir $SsdiagPin.Name
  try {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path $dest) -and ((Get-FileHash $dest -Algorithm SHA256).Hash -eq $SsdiagPin.Sha)) {
      Write-Host "cached   : $($SsdiagPin.Name)"
      return $dest
    }
    Write-Host "downloading: $($SsdiagPin.Name)"
    Invoke-WebRequest -Uri $SsdiagPin.Url -OutFile $dest -UseBasicParsing
    $h = (Get-FileHash $dest -Algorithm SHA256).Hash
    if ($h -ne $SsdiagPin.Sha) {
      Remove-Item $dest -Force
      Write-Host "WARNING: sha256 mismatch for $($SsdiagPin.Name) - TPC map snapshot skipped" -ForegroundColor Yellow
      return $null
    }
    return $dest
  } catch {
    Write-Host "WARNING: could not obtain $($SsdiagPin.Name) ($($_.Exception.Message)) - TPC map snapshot skipped" -ForegroundColor Yellow
    return $null
  }
}

# ---- payload variants (-PayloadVariant): sha-pinned experimental assets -------
# The release payload is the default for every build. These swap in assets from
# the v2.3.0-rc-ampere-diag diagnostic release (same repo, pinned tag), each
# sha256-verified and cached like every other tool. The loader reads the fixed
# name v67-<family>-four-plm.bin, so variants are staged under that name; a
# rebuild without the flag restores the release payload.
$PayloadVariantBase = 'https://github.com/physicsdolphin/nv-uefi-unlocker/releases/download/v2.3.0-rc-ampere-diag'
$PayloadVariants = @{
  ga102 = @{
    'six' = @{
      CacheName = 'v67-ga102-four-plm.six-diag.bin'
      Url       = "$PayloadVariantBase/v67-ga102-four-plm.bin"
      Sha       = 'D2A536B090BB07E1BE2E2825DD12E45DDC8DF88E8E557D7D3E0384D6C249FAB8'
      Fnv       = ''
      Marker    = ''
      Short     = 'ampere-diag six-write - first-attempt gate opener'
      Note      = 'ampere-diag six-write: opens FEAT/D0/D8/E0, probes 0x821058 + GPC0.TPC0 (field-proven on GA106; the GA102 operand chain is simulation-validated only)'
    }
    'doors59' = @{
      CacheName = 'v67-ga102-pivot-doors59.bin'
      Url       = "$PayloadVariantBase/v67-ga102-pivot-doors59.bin"
      Sha       = 'EDE94C3573D9E951708A11208355052FE1ED94626C5717FB6D51E725AF5378BC'
      Fnv       = '0x16c1113d'
      Marker    = ''
      Short     = '59-write brute-force all-gates fallback (the TPC-EDIT preflight-failure remedy)'
      Note      = '59-write all-gates fallback - the documented remedy when the loader logs TPC-EDIT CHECK FAILED preflight (GA102 chain simulation-validated; grammar field-proven on GA106)'
    }
  }
  tu10x = @{
    'doors328' = @{
      CacheName = 'v67-tu10x-pivot-doors328.bin'
      Url       = "$PayloadVariantBase/v67-tu10x-pivot-doors328.bin"
      Sha       = 'BAE6CC2D9493620A3D424D23691090B8DAC920EDD2775A3F70FD8195AA6C9540'
      Fnv       = '0xd9e4cca8'
      Marker    = ''
      Short     = '328-write aggressive all-gates (TU102/TU104/TU106 only)'
      Note      = '328-write aggressive all-gates (TU102/TU104/TU106 only, not TU11x; never combine with \tx-wdata-probe.txt)'
    }
  }
  ad102 = @{
    'feat-reconf' = @{
      CacheName = 'v67-ad102-feat-reconf-open.bin'
      Url       = "$PayloadVariantBase/v67-ad102-feat-reconf-open.bin"
      Sha       = '70CCC1CEE0AB39667B08C031C1AE72F3847B74039DE277D13FCFB7BBF6241560'
      Fnv       = ''
      Marker    = 'tx-ada-feat-only.txt'
      MarkerNote = 'keeps the gate open through handoff; pair with -AdaOvr/-AdaOvrStartup'
      Short     = 'dual-gate payload + marker - the #369 Ada TPC route'
      Note      = 'dual-gate SS+OVR payload - the #369 Ada TPC route (empty marker keeps RECONFIG open through handoff; pair with -AdaOvr/-AdaOvrStartup)'
    }
  }
}
# Display order for the build prompt (hashtables are unordered)
$PayloadVariantOrder = @{
  ga102 = @('six', 'doors59')
  tu10x = @('doors328')
  ad102 = @('feat-reconf')
}

function Get-PayloadVariantKey($famRaw) {
  # family alias -> variant-table key ('ga102'/'tu10x'/'ad102'); $null when
  # the family does not map (e.g. 'all', or 'localhost' before the stick json
  # resolved). Shared by the -PayloadVariant flag path and the build prompt.
  switch -Regex (([string]$famRaw).ToLower()) {
    '^(ga102|ga10x|ampere|30)$' { return 'ga102' }
    '^(tu10x|tu1x|turing|20)$'  { return 'tu10x' }
    '^(ad102|ad10x|ada|40)$'    { return 'ad102' }
  }
  return $null
}

function Get-PayloadVariantSpec($famRaw, $variant) {
  # Normalizes a family alias to a variant-table key and validates the variant
  # name. Returns the spec hashtable (with Key + Name + StickName added), or
  # $null when no variant is requested. Fails clearly on unmappable families
  # ('all', 'localhost' before the maker resolved) or on a variant not valid
  # for the resolved family.
  if (-not $variant) { return $null }
  $key = Get-PayloadVariantKey $famRaw
  if (-not $key) {
    Fail "-PayloadVariant: family '$famRaw' does not map to a payload variant - pass -Family ga102 / tu10x / ad102 (or the aliases 30 / 40 / 20), or -Family localhost once the stick json is resolved"
  }
  $tbl = $PayloadVariants[$key]
  $vname = $variant.ToLower()
  if (-not $tbl.ContainsKey($vname)) {
    Fail "-PayloadVariant '$variant' does not exist for $key. Valid: $($tbl.Keys -join ', ') (or omit it for the default release payload)"
  }
  $spec = $tbl[$vname]
  $spec['Key'] = $key
  $spec['Name'] = $vname
  $spec['StickName'] = "v67-$key-four-plm.bin"
  return $spec
}

function Invoke-PayloadVariantAsk($famRaw) {
  # The plain-build offer (step 3.5): a numbered list of this family's
  # variants; Enter (or unparsable input) keeps the release payload - same
  # forgiving style as the TPC pick. All display goes through Write-Host so
  # the return value is the spec hashtable (or $null) ONLY. Console runs
  # only; the caller gates on that. Unmappable families ('all', unresolved
  # 'localhost') get a one-line note and no offer.
  $key = Get-PayloadVariantKey $famRaw
  if (-not $key) {
    Write-Host "no payload options for family '$famRaw' - keeping the release payload"
    return $null
  }
  $order = $PayloadVariantOrder[$key]
  Write-Host ''
  Write-Host "$key payload options (detected family; Enter = keep the release default):"
  for ($i = 0; $i -lt $order.Count; $i++) {
    Write-Host ("  {0}) {1,-12} - {2}" -f ($i + 1), $order[$i], $PayloadVariants[$key][$order[$i]].Short)
  }
  $ans = $null
  try { $ans = Read-Host 'Payload variant [number, Enter = release default]' } catch { $ans = $null }
  if (-not $ans -or -not $ans.Trim()) { return $null }
  $ans = $ans.Trim().ToLower()
  if ($ans -match '^([0-9]+)$') {
    $n = [int]$ans
    if ($n -ge 1 -and $n -le $order.Count) {
      $vname = $order[$n - 1]
      $spec = $PayloadVariants[$key][$vname]
      $spec['Key'] = $key
      $spec['Name'] = $vname
      $spec['StickName'] = "v67-$key-four-plm.bin"
      return $spec
    }
  }
  Write-Host "ignoring '$ans' - keeping the release default payload" -ForegroundColor Yellow
  return $null
}

# ---- -TpcMapOnly: run just the ssdiag TPC/GPC snapshot, then exit -------------
# This is what the elevated window launched from step 6.6 re-runs; it can also
# be called directly: build-stick.ps1 -TpcMapOnly [-Ssdiag PATH] [-Root X:\]
if ($TpcMapOnly) {
  $ss = $Ssdiag
  if (-not $ss) { $ss = Get-SsdiagBestEffort (Join-Path $Work 'dl') }
  if (-not $ss) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  Save-TpcMap $ss $Root
  return
}

# ---- -AdaOvr: Ada in-OS TPC override shortcut --------------------------------
# Runs the documented in-OS step - ssdiag --ovr-race --sync-wpr --select <devid> -
# without a full build. This cannot be folded into the build itself: the builder
# runs BEFORE the stick boot, and the race needs the RECONFIG-open state the
# loader applies at boot. Flow: build the stick, boot it into Windows, then run
# this once per boot. Relaunches elevated when needed (one UAC prompt).
if ($AdaOvr) {
  $famOvr = Get-ResolvedFamily
  if ($famOvr -notlike 'ad*') {
    Fail ("-AdaOvr is for Ada families only (resolved family: $famOvr) - pass -Family" +
          ' explicitly (e.g. -Family ad102), or run with the stick plugged in so' +
          ' nvuu-stick.json resolves it.')
  }
  $ssOvr = $Ssdiag
  if (-not $ssOvr) { $ssOvr = Get-SsdiagBestEffort (Join-Path $Work 'dl') }
  if (-not $ssOvr) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  $ids = @(Get-AdaDevId)
  if ($ids.Count -eq 0) { Fail 'no NVIDIA GPU visible to this pc - cannot pick a --select device id' }
  if ($ids.Count -gt 1) { Fail ("multiple NVIDIA GPUs detected ($($ids -join ', ')) - run ssdiag manually with the right --select id") }
  $devid = $ids[0]
  "Ada in-OS TPC override : ssdiag --ovr-race --sync-wpr --select $devid"
  'the override is volatile GPU state and must run AFTER booting the stick into'
  'Windows (the loader has to apply the RECONFIG-open state first).'
  if (-not (Test-Admin)) {
    'not elevated - relaunching in an elevated window; accept the UAC prompt and'
    'watch that window for the race result...'
    $ovrArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
      '-AdaOvr', '-Family', $famOvr, '-Ssdiag', "`"$ssOvr`"")
    Start-Process powershell -Verb RunAs -ArgumentList $ovrArgs
    return
  }
  try { & $ssOvr --ovr-race --sync-wpr --select $devid 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  "ssdiag exit code: $LASTEXITCODE"
  'replay after every cold boot (same command, or build-stick.ps1 -AdaOvr).'
  'the base unlock (Tensor/PLM/SS) is unaffected by any of this.'
  if (-not [Console]::IsInputRedirected) { Read-Host 'press Enter to close' | Out-Null }
  return
}

# ---- -AdaOvrStartup: install the logon race so Ada TPC recovery is automatic --
# One-time setup on the Ada pc (after the first stick build; works with or
# without the stick plugged in): copies the sha-verified ssdiag + a logging bat
# to %ProgramData%\NV-Unlock, registers a SYSTEM logon task (the no-UAC engine)
# and drops a visible "NV-Unlock AdaOvr.bat" status/pointer entry into the
# user's Startup folder. Every logon replays the volatile --ovr-race override.
# A plain Startup-folder bat running the race directly would be NON-elevated
# (ssdiag needs admin), which is why the task does the executing.
if ($AdaOvrStartup) {
  $famS = Get-ResolvedFamily
  if ($famS -notlike 'ad*') {
    Fail ("-AdaOvrStartup is for Ada families only (resolved family: $famS) - pass -Family" +
          ' explicitly (e.g. -Family ad102), or run with the stick plugged in so' +
          ' nvuu-stick.json resolves it.')
  }
  $ssS = $Ssdiag
  if (-not $ssS) { $ssS = Get-SsdiagBestEffort (Join-Path $Work 'dl') }
  if (-not $ssS) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  $idsS = @(Get-AdaDevId)
  if ($idsS.Count -eq 0) { Fail 'no NVIDIA GPU visible to this pc - cannot pick a --select device id' }
  if ($idsS.Count -gt 1) { Fail ("multiple NVIDIA GPUs detected ($($idsS -join ', ')) - install manually with the right --select id") }
  $devidS = $idsS[0]
  if (-not (Test-Admin)) {
    'not elevated - relaunching in an elevated window; accept the UAC prompt and'
    'watch that window for the install result...'
    $stArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
      '-AdaOvrStartup', '-Family', $famS, '-Ssdiag', "`"$ssS`"")
    Start-Process powershell -Verb RunAs -ArgumentList $stArgs
    return
  }
  $inst = Join-Path $env:ProgramData 'NV-Unlock'
  New-Item -ItemType Directory -Path $inst -Force | Out-Null
  $ssDst = Join-Path $inst 'ssdiag.exe'
  Copy-Item $ssS $ssDst -Force
  if ((Get-FileHash $ssDst -Algorithm SHA256).Hash -ne $SsdiagPin.Sha) { Fail 'the ssdiag copy failed its sha256 re-check' }
  $bat = Join-Path $inst 'ada-ovr.bat'
  Write-AdaOvrBat $bat $devidS
  try {
    $act = New-ScheduledTaskAction -Execute $bat
    $trg = New-ScheduledTaskTrigger -AtLogOn
    $prn = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -RunLevel Highest
    Register-ScheduledTask -TaskName 'NV-Unlock AdaOvr' -Action $act -Trigger $trg -Principal $prn -Force | Out-Null
  } catch {
    Fail "could not register the logon task (is the Scheduler module available?): $($_.Exception.Message)"
  }
  $startupDir = [Environment]::GetFolderPath('Startup')
  if (-not $startupDir) { Fail 'could not resolve the user Startup folder' }
  $startupBat = Join-Path $startupDir 'NV-Unlock AdaOvr.bat'
  Write-AdaOvrStartupBat $startupBat $inst
  "installed    : $ssDst"
  "bat          : $bat"
  'task         : NV-Unlock AdaOvr (SYSTEM, at logon, highest - no UAC prompt)'
  "startup bat  : $startupBat"
  "log          : $(Join-Path $inst 'ada-ovr.log')"
  "device id    : $devidS"
  ''
  'running the race once now (a no-op if this boot has not applied the loader'
  'unlock yet - the override is volatile and replays at every logon):'
  try { & $ssS --ovr-race --sync-wpr --select $devidS 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  "ssdiag exit code: $LASTEXITCODE"
  ''
  'verify after the next stick boot: one ada-ovr.log entry per logon, plus'
  'ssdiag''s own TPC count. To remove (all three pieces):'
  '  1. schtasks /Delete /TN "NV-Unlock AdaOvr" /F'
  "  2. delete the folder $inst"
  "  3. delete the startup entry $startupBat"
  ''
  'note: this installer does not build the stick - if the normal build has not'
  'run yet, do that first; until a stick boot applies the loader unlock the'
  'logon race is a harmless no-op.'
  if (-not [Console]::IsInputRedirected) { Read-Host 'press Enter to close' | Out-Null }
  return
}

# ---- 0. pre-flight -----------------------------------------------------------
Step "0/6  pre-flight"
"stick root : $Root"
"family     : $Family"
"tpc unlock : $(if ($TpcUnlock) { $TpcUnlock } else { 'off' })"
"work dir   : $Work"
if ($Root -match '^([A-Za-z]):') {
  $vol = Get-Volume -DriveLetter $Matches[1] -ErrorAction SilentlyContinue
} else { $vol = $null }
if ($vol -and $vol.FileSystem -and $vol.FileSystem -ne 'FAT32') {
  Write-Host "WARNING: $Root is $($vol.FileSystem), not FAT32 - firmware may not boot it." -ForegroundColor Yellow
}
if (-not (Get-Command tar -ErrorAction SilentlyContinue)) {
  Fail 'tar.exe not found. Windows 10 1803+ ships it; without it the shim deb cannot be unpacked.'
}
if ($TpcUnlock -and $Family.ToLower() -like 'ad*') {
  # warn, don't Fail: the stick is still needed on Ada (base unlock + the
  # RECONFIG-open state the in-OS TPC route rides on); the end-of-build note
  # carries the full recipe
  Write-Host "WARNING: $AdaTpcMsg" -ForegroundColor Yellow
}
foreach ($d in @($Work, (Join-Path $Work 'dl'), (Join-Path $Work 'rel'), (Join-Path $Work 'shim'), (Join-Path $Work 'out'))) {
  New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# ---- 0.5 version check / channel resolution ----------------------------------
Step "0.5 version check"
$stable = $null; $pre = $null
try {
  $releases = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases?per_page=20" -UseBasicParsing -Headers @{'User-Agent' = 'nvuu-builder' }
  $stable = $releases | Where-Object { -not $_.prerelease } | Select-Object -First 1
  $pre    = $releases | Select-Object -First 1
} catch {
  Write-Host "WARNING: release API unreachable ($($_.Exception.Message))" -ForegroundColor Yellow
}
"pinned build tag : $PinnedTag  (the set fully verified with this builder)"
if ($stable) { "latest stable    : $($stable.tag_name)" }
if ($pre)    { "latest prerelease: $($pre.tag_name)" }
if ($Check) {
  ''
  'channels: -Channel pinned (default) | stable | prerelease | -Tag vX.Y.Z'
  "pinned tags use hardcoded sha256; other tags are verified against the release's own SHA256SUMS asset. Only $PinnedTag is fully tested here."
  exit 0
}
$buildTag = $PinnedTag
if ($Tag) { $buildTag = $Tag }
elseif ($Channel -eq 'stable') {
  if (-not $stable) { Fail 'cannot resolve stable release (API unreachable); use -Channel pinned' }
  $buildTag = $stable.tag_name
} elseif ($Channel -eq 'prerelease') {
  if (-not $pre) { Fail 'cannot resolve prerelease release (API unreachable); use -Channel pinned' }
  $buildTag = $pre.tag_name
}
if ($buildTag -ne $PinnedTag) {
  Write-Host "NOTE: building from $buildTag - only $PinnedTag is fully verified with this builder." -ForegroundColor Yellow
  Write-Host "      The zip is verified against the release's own SHA256SUMS asset." -ForegroundColor Yellow
}
$rel = $releases | Where-Object { $_.tag_name -eq $buildTag } | Select-Object -First 1
if (-not $rel -and ($buildTag -eq $PinnedTag -or $Tag)) {
  # pinned/explicit tags resolve by direct lookup: the build must not depend on
  # the tag still being among the 20 newest releases (or on the listing call)
  try {
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$([uri]::EscapeDataString($buildTag))" -UseBasicParsing -Headers @{'User-Agent' = 'nvuu-builder' }
  } catch { $rel = $null }
}
if (-not $rel) {
  if (-not $releases) { Fail "release API unreachable - cannot resolve tag $buildTag (check network/proxy; the release listing call failed too)" }
  Fail "tag $buildTag not found on the repo (run -Check to list recent tags)"
}
$zipAsset = $rel.assets | Where-Object { $_.name -match '^nv-uefi-unlocker-.*\.zip$' } | Select-Object -First 1
if (-not $zipAsset) { Fail "release $buildTag has no nv-uefi-unlocker-*.zip asset" }
$sumAsset = $rel.assets | Where-Object { $_.name -match '^SHA256SUMS' } | Select-Object -First 1
if (-not $sumAsset) { Fail "release $buildTag has no SHA256SUMS asset - cannot verify the zip" }
$sumPath = (Join-Path (Join-Path $Work 'dl') "SHA256SUMS.$buildTag.txt")
Invoke-WebRequest -Uri $sumAsset.browser_download_url -OutFile $sumPath -UseBasicParsing
function Get-SumLine($name) {
  $m = Select-String -Path $sumPath -Pattern ([regex]::Escape($name)) | Select-Object -First 1
  if (-not $m) { return $null }
  $h = ($m.Line -split '\s+')[0].ToUpper()
  if ($h -match '^[0-9A-F]{64}$') { $h } else { $null }
}
$zipSha = Get-SumLine $zipAsset.name
if (-not $zipSha) { Fail "SHA256SUMS for $buildTag does not list $($zipAsset.name) with a valid hash" }
$zipPin = @{ Name = $zipAsset.name; Url = $zipAsset.browser_download_url; Sha = $zipSha }
# pe-sbat: prefer the selected release's own asset when it ships one
$pePin = $Pins[0]
$peAsset = $rel.assets | Where-Object { $_.name -match 'pe-sbat.*windows.*\.exe$' } | Select-Object -First 1
if ($peAsset) {
  $peSha = Get-SumLine $peAsset.name
  if ($peSha) {
    $pePin = @{ Name = $peAsset.name; Url = $peAsset.browser_download_url; Sha = $peSha }
    "pe-sbat      : using $($peAsset.name) from $buildTag"
  }
}

# ---- 1. downloads (pinned + sha256-verified) ---------------------------------
Step "1/6  download prerequisites ($buildTag)"
$zipPath = Get-Pinned $zipPin (Join-Path $Work 'dl')
$pePath  = Get-Pinned $pePin  (Join-Path $Work 'dl')
$certSrc = Get-Pinned $Pins[1] (Join-Path $Work 'dl')
$debPath = Get-Pinned $Pins[2] (Join-Path $Work 'dl')

# ---- 2. extract --------------------------------------------------------------
Step "2/6  extract release zip + shim deb"
Expand-Archive -LiteralPath $zipPath -DestinationPath (Join-Path $Work 'rel') -Force
$maker = Join-Path $Work 'rel\make-usbroot.ps1'
if (-not (Test-Path $maker)) { Fail "release zip did not contain make-usbroot.ps1" }
# Upstream guard (PS 5.1 root-path quirk): on some systems New-Item -ItemType
# Directory rejects bare drive roots ("E:\" AND "E:" both -> "The path is not
# of a legal form"), which kills the maker's pre-create of $Out (upstream issue
# #195 trimmed the backslash but New-Item on the bare root can still fail).
# Patch that one line in the extracted copy to skip directories that already
# exist. Applied after the sha256 gate; re-applied on every run (extract is
# -Force). BOM-preserving UTF-8 rewrite.
$mkBad = 'New-Item -ItemType Directory -Force -Path $mkdirWork, $mkdirOut | Out-Null'
$mkGood = 'foreach ($d in @($mkdirWork, $mkdirOut)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }'
$mkText = [System.IO.File]::ReadAllText($maker)
if ($mkText.Contains($mkBad)) {
  [System.IO.File]::WriteAllText($maker, $mkText.Replace($mkBad, $mkGood), (New-Object System.Text.UTF8Encoding($true)))
  'patched maker: New-Item on existing drive roots skipped (PS 5.1 root-path quirk)'
} elseif (-not $mkText.Contains($mkGood)) {
  Write-Host 'WARNING: maker pre-create line not found as expected - running unpatched' -ForegroundColor Yellow
}
$debDir = Join-Path $Work 'deb'
New-Item -ItemType Directory -Path $debDir -Force | Out-Null
tar -xf $debPath -C $debDir
$data = Get-ChildItem $debDir -Filter 'data.tar.*' | Select-Object -First 1
if (-not $data) { Fail 'deb did not contain data.tar.*' }
# only the shim members matter; other members (apport hooks etc.) can upset bsdtar
$prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
tar -xf $data.FullName -C (Join-Path $Work 'shim') '*usr/lib/shim/*' 2>$null
$ErrorActionPreference = $prevEAP
$shimDir = Join-Path $Work 'shim\usr\lib\shim'
$shimLatest = Join-Path $shimDir 'shimx64.efi.signed.latest'
$mmx64 = Join-Path $shimDir 'mmx64.efi'
if (-not ((Test-Path $shimLatest) -and (Test-Path $mmx64))) { Fail "shim files missing under $shimDir" }
$sig = Get-AuthenticodeSignature $shimLatest
$subj = if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '' }
if (-not $subj -or $subj -notmatch 'Microsoft') { Fail "shim is not Microsoft-signed (subject: '$subj') - do not use it" }
# Status is informational, NOT a gate: the shim carries a UEFI driver-publisher
# cert that Windows does not anchor for Authenticode, so Get-AuthenticodeSignature
# typically returns UnknownError even on a pristine MS-signed shim (verified on a
# known-good build). The sha256 pin on the deb + the subject match are the gates.
"shim signer : $subj  (status $($sig.Status))"
"shim sha256 : $((Get-FileHash $shimLatest -Algorithm SHA256).Hash)"

# ---- 3. build stick root (interactive menu: Enter = safe defaults) -----------
Step "3/6  make-usbroot (loader + $Family assets -> $Root)"
& $maker -Family $Family -Out $Root -NoInstallPrompt -Work (Join-Path $Work 'inputs')
$loader = Join-Path $Root 'EFI\BOOT\BOOTX64.EFI'
if (-not (Test-Path $loader)) { Fail "maker did not produce $loader" }

# ---- 3.5 payload variant: -PayloadVariant flag, or a plain-build prompt --------
# Runs AFTER the maker (which re-stages the release payload every build) and
# before tx.ini/Route B, so the variant always wins. Staged under the loader's
# fixed payload name; rebuilding without choosing one restores the release
# payload. -PayloadVariant skips the prompt; console runs get the prompt,
# scripted runs (redirected stdin) stay silent and keep the default.
$pvFam = Get-ResolvedFamily
$pvSpec = $null
if ($PayloadVariant) {
  $pvSpec = Get-PayloadVariantSpec $pvFam $PayloadVariant
} elseif (-not [Console]::IsInputRedirected) {
  $pvSpec = Invoke-PayloadVariantAsk $pvFam
}
if ($pvSpec) {
  Step "3.5/6 payload variant: $($pvSpec.Name) ($($pvSpec.Key))"
  $pvLocal = Get-Pinned @{ Name = $pvSpec.CacheName; Url = $pvSpec.Url; Sha = $pvSpec.Sha } (Join-Path $Work 'dl')
  $pvTarget = Join-Path $Root $pvSpec.StickName
  if (-not (Test-Path $pvTarget)) { Fail "maker did not place $pvTarget - family/variant mismatch" }
  Copy-Item $pvLocal $pvTarget -Force
  $pvHash = (Get-FileHash $pvTarget -Algorithm SHA256).Hash
  if ($pvHash -ne $pvSpec.Sha) { Fail "staged payload sha256 mismatch: $pvHash" }
  "staged         : $($pvSpec.StickName)  sha256 $($pvHash.Substring(0, 16))..."
  "variant        : $($pvSpec.Note)"
  if ($pvSpec.Marker) {
    [System.IO.File]::WriteAllText((Join-Path $Root $pvSpec.Marker), '', (New-Object System.Text.UTF8Encoding($false)))
    "marker         : created empty $($pvSpec.Marker) ($($pvSpec.MarkerNote))"
  }
  if ($pvSpec.Fnv) { "boot warning     : expect 'PROVENANCE MISMATCH fnv1a32=$($pvSpec.Fnv)' - expected, the loader continues" }
  else { 'boot warning     : expect a PROVENANCE MISMATCH warning (custom payload) - the loader continues' }
  'note           : rebuilding without a variant restores the release payload.'
}

# ---- 4. optional TPC unlock (tx.ini; AFTER the maker, which clears it) -------
Step "4/6  TPC unlock config"
if (-not $TpcUnlock) {
  'off for now - after the TPC map snapshot (6.6) the builder offers an'
  'interactive pick from the map''s OFF/REC cells in console runs.'
} else {
  # with -Family localhost the maker resolved the real family into nvuu-stick.json;
  # gate on that, not on the literal word 'localhost'
  $fam = Get-ResolvedFamily; $spec = $TpcUnlock.Trim()
  if ($spec -match '^(all\+def|all-off\+def|all)$') { $spec = 'all-off-def' }
  if ($fam -like '*ga102*' -and $spec -match '^(all-off|all-off-def)$') {
    Fail 'ga102 refuses auto TPC modes (zero writes). Use an explicit position, e.g. -TpcUnlock GPC0.TPC0'
  }
  if ($fam -like 'ad*') {
    # the loader refuses EFI-side tpc_unlock on Ada (zero writes), so a tx.ini
    # here would be dead weight - warn instead, write nothing, and let the
    # end-of-build note carry the working in-OS route
    Write-Host "WARNING: $AdaTpcMsg" -ForegroundColor Yellow
    Write-Host '         tx.ini NOT written - Ada TPC recovery runs in-OS after stick boot (see note at end).' -ForegroundColor Yellow
  } else {
    $txPath = Join-Path $Root 'tx.ini'
    if (Test-Path $txPath) { 'note: existing tx.ini replaced' }
    Set-Content -Path $txPath -Value "tpc_unlock = $spec`n" -Encoding ascii -NoNewline
    "tx.ini armed: tpc_unlock = $spec (family: $fam)"
  }
}

# ---- 5. Route B staging (patch .sbat, shim + MokManager, hash enrollment) ----
Step "5/6  Route B staging (hash enrollment)"
& $certSrc -Route B -SignPath $loader -OutDir (Join-Path $Work 'out') -UsbRoot $Root `
  -PeSbatPath $pePath -ShimPath $shimLatest -Mmx64Path $mmx64 -HashEnroll -Force

# ---- 6. enroll marker + summary ----------------------------------------------
Step "6/6  enroll marker + summary"
$marker = Join-Path $Root 'MOK_ENROLL_THIS_FILE_FROM_HASH.efi'
$booted = Join-Path $Root 'EFI\BOOT\grubx64.efi'
if (-not (Test-Path $booted)) { Fail "staging did not produce $booted" }
# drop the unsigned-shim backups the stager leaves behind (firmware never boots
# them, but a fresh stick should not carry a second 1.9MB shim around)
Get-ChildItem (Join-Path $Root 'EFI\BOOT') -Filter '*.bak-*' -ErrorAction SilentlyContinue | Remove-Item -Force
Copy-Item $booted $marker -Force
$h1 = (Get-FileHash $booted -Algorithm SHA256).Hash
if ($h1 -ne (Get-FileHash $marker -Algorithm SHA256).Hash) { Fail 'marker byte-mismatch' }
"loader/marker sha256 : $h1"
"shim  BOOTX64.EFI    : $((Get-FileHash (Join-Path $Root 'EFI\BOOT\BOOTX64.EFI') -Algorithm SHA256).Hash)"
"mmx64.efi            : $((Get-FileHash (Join-Path $Root 'EFI\BOOT\mmx64.efi') -Algorithm SHA256).Hash)"

# ---- 6.5 volume label (cosmetic; FAT32 roots only) ---------------------------
# Name the stick NV-UNLOCK so it is recognisable in Explorer and in firmware
# boot menus. The volume label is NOT part of any MOK hash, so this can never
# affect enrollment. Only FAT32 roots are renamed (11-char limit; an NTFS temp
# root used for testing must not be touched). Failure = warning, never fatal.
if ($Label) {
  if ($Label.Length -gt 11) { $Label = $Label.Substring(0, 11) }  # FAT32 label limit
  $drv = $null
  try { $drv = (Get-Item -LiteralPath $Root).PSDrive.Name } catch { }
  if ($drv -and $drv.Length -eq 1) {
    $vol = Get-Volume -DriveLetter $drv -ErrorAction SilentlyContinue
    if ($vol -and $vol.FileSystem -eq 'FAT32') {
      if ($vol.FileSystemLabel -eq $Label) {
        "volume label     : $drv\ already '$Label'"
      } else {
        $done = $false
        try {
          $sh = New-Object -ComObject Shell.Application
          $self = $sh.Namespace("$($drv):\").Self
          if ($self) { $self.Name = $Label; $done = $true }
        } catch { }
        $chk = Get-Volume -DriveLetter $drv -ErrorAction SilentlyContinue
        if ($chk -and $chk.FileSystemLabel -eq $Label) { $done = $true }
        if ($done) { "volume label     : $drv\ -> '$Label'" }
        else { Write-Host "WARNING: could not rename $drv\ to '$Label' (cosmetic only - build is complete)" -ForegroundColor Yellow }
      }
    }
  }
}

# ---- 6.6 TPC map snapshot (ssdiag deep scan; best effort, never fatal) --------
# Saves the TPC/GPC map section (table header -> experimentability verdict) to
# \tpc-map.txt on the stick, recording the pre-unlock state next to the build.
# The deep scan needs admin (it installs the pinned pmxdrv probe driver for the
# duration and removes it afterwards): already elevated -> run it right here;
# not elevated -> launch a hidden elevated copy with -TpcMapOnly (one UAC
# prompt, no lingering window), wait for \tpc-map.txt and print the map here.
# Declining the prompt, no ssdiag, or no in-scope GPU all just warn - the
# build stays complete.
Step "6.6 TPC map snapshot (ssdiag, best effort)"
$mapLines = $null
$ss = $Ssdiag
if (-not $ss) { $ss = Get-SsdiagBestEffort (Join-Path $Work 'dl') }
if (-not $ss) {
  'ssdiag unavailable (pinned download failed) - snapshot skipped (pass -Ssdiag PATH to override; build is complete)'
} elseif (Test-Admin) {
  $mapLines = Save-TpcMap $ss $Root
} else {
  if (-not $PSCommandPath) {
    Write-Host 'WARNING: cannot relaunch elevated (script path unknown) - run from an elevated prompt with -File to snapshot' -ForegroundColor Yellow
  } else {
    try {
      # trailing backslash before a closing quote would escape it on the
      # command line (E:\ -> E:"), so double it for the child's argument parse
      $rootQ = $Root
      if ($rootQ.EndsWith('\')) { $rootQ += '\' }
      $mapFile = Join-Path $Root 'tpc-map.txt'
      $t0 = Get-Date
      # Hidden child, no -NoExit: it runs the scan, saves \tpc-map.txt and
      # exits by itself, so no blue console is left open. -WindowStyle Hidden
      # is best-effort - where the shell ignores it the window flashes by and
      # closes on exit. We wait for a FRESH write of the map (a stale file
      # from an earlier run must not satisfy the wait) and print it here.
      $snapArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
        '-TpcMapOnly', '-Ssdiag', "`"$ss`"", '-Root', "`"$rootQ`"")
      Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList $snapArgs
      'elevated snapshot launched (accept the UAC prompt) - waiting for the'
      'ssdiag deep scan to finish (up to 120s)...'
      $fresh = $null
      for ($w = 0; $w -lt 120; $w++) {
        Start-Sleep -Seconds 1
        if ((Test-Path $mapFile) -and ((Get-Item $mapFile).LastWriteTime -ge $t0)) { $fresh = $mapFile; break }
      }
      if ($fresh) {
        ''
        'TPC map (from the elevated scan; also saved to \tpc-map.txt):'
        $mapLines = @(Get-Content $fresh)
        foreach ($ml in $mapLines) { Write-MapText $ml }
      } else {
        Write-Host 'WARNING: no fresh \tpc-map.txt within 120s - the elevated scan may have failed; re-run from an elevated prompt: powershell -File build-stick.ps1 -TpcMapOnly' -ForegroundColor Yellow
      }
    } catch {
      Write-Host 'WARNING: elevation was declined - TPC map snapshot skipped (build is complete; re-run any time with: powershell -File build-stick.ps1 -TpcMapOnly)' -ForegroundColor Yellow
    }
  }
}
# Ada: not an arming ask (EFI-side tpc_unlock is refused) - just check the map
# for recoverable RECONFIG cuts and report; runs even with -TpcUnlock given,
# since that path is refused on Ada anyway. Other families: interactive arming.
if ((Get-ResolvedFamily) -like 'ad*') {
  if ($mapLines) { Show-AdaTpcCheck $mapLines }
} elseif (-not $TpcUnlock -and $mapLines -and -not [Console]::IsInputRedirected) {
  Invoke-TpcUnlockAsk $mapLines
} elseif (-not $TpcUnlock -and $mapLines) {
  'TPC unlock selection needs a real console - re-run interactively or pass -TpcUnlock SPEC'
}
# Ada end-of-build note: state-aware and compact on purpose. The full #369
# recipe (payload swap, marker, ssdiag command, install/removal) lives in the
# stick README's "Ada TPC route" section - the console only prints what is
# still actionable here: nothing when the map found no REC cells (already
# reported by the map check), otherwise a short pointer ahead of the
# y/N menu below. No repeating of what the install/menu just handled.
if ((Get-ResolvedFamily) -like 'ad*' -and ($null -eq $script:AdaTpcRecCount -or $script:AdaTpcRecCount -gt 0)) {
  ''
  'Ada TPC recovery is in-OS, not an EFI-side tx.ini: it rides on the stick'
  'boot + the ssdiag logon race (auto-replayed at every logon once installed'
  'below). Chips whose default payload rejects the recipe need the dual-gate'
  'payload - the build prompt offers it (pick feat-reconf when it appears);'
  '-PayloadVariant feat-reconf or the manual swap in the README "Ada TPC'
  'route" section also work (repo issue #369).'
}
# Ada: ask before anything in-OS runs - two independent y/N questions at the
# end of a plain build: (1) install the automatic logon race (Ada startup ovr;
# skipped when already installed), (2) run the race once now. Both launch the
# matching short-circuit mode elevated (one UAC); nothing executes without a y.
# Skips entirely when the map check said there is nothing to unlock. Console
# runs only, like the other asks.
if ((Get-ResolvedFamily) -like 'ad*' -and -not [Console]::IsInputRedirected) {
  $already = Test-Path (Join-Path $env:ProgramData 'NV-Unlock\ada-ovr.bat')
  if ($null -eq $script:AdaTpcRecCount -or $script:AdaTpcRecCount -gt 0) {
    ''
    if (-not $already) {
      try { $insAns = Read-Host 'Install the automatic logon race (Ada startup ovr)? (SYSTEM task + ProgramData files + Startup entry; needs admin) [y/N]' } catch { $insAns = $null }
      if ($insAns -match '^[yY]') {
        $chArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-AdaOvrStartup', '-Family', (Get-ResolvedFamily))
        if ($ss) { $chArgs += @('-Ssdiag', "`"$ss`"") }
        Start-Process powershell -Verb RunAs -ArgumentList $chArgs
        'launched the installer in an elevated window - accept the UAC prompt and'
        'watch that window. Declining UAC just skips this; install any time later'
        'with: build-stick.ps1 -AdaOvrStartup'
      } else {
        'skipped - install any time later with: build-stick.ps1 -AdaOvrStartup'
      }
    }
    try { $nowAns = Read-Host 'Run the race once now (in-OS override)? (only takes effect if this boot already has the stick unlock applied; needs admin) [y/N]' } catch { $nowAns = $null }
    if ($nowAns -match '^[yY]') {
      $rnArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-AdaOvr', '-Family', (Get-ResolvedFamily))
      if ($ss) { $rnArgs += @('-Ssdiag', "`"$ss`"") }
      Start-Process powershell -Verb RunAs -ArgumentList $rnArgs
      'launched the race in an elevated window - accept the UAC prompt and watch'
      'that window for the result.'
    } else {
      'skipped - run any time after a stick boot with: build-stick.ps1 -AdaOvr'
    }
  }
}
# Auto-run marker: skip the 30s boot confirmation so the loader auto-runs the
# transaction at every boot (any key still aborts). -AutoRun writes it without
# asking; a plain console build offers it (default no); scripted runs stay
# silent. The marker is an empty stick-root file the loader reads at boot -
# cosmetic to the MOK hash (not part of any enrollment). Remove by deleting
# \i_know_what_i_am_doing.txt from the stick.
$autoRunMarker = Join-Path $Root 'i_know_what_i_am_doing.txt'
$autoRunWant = $AutoRun
if (-not $AutoRun -and -not [Console]::IsInputRedirected) {
  ''
  try { $arAns = Read-Host 'Skip the 30s boot confirmation? The stick will auto-run the unlock at every boot (any key still aborts). [y/N]' } catch { $arAns = $null }
  if ($arAns -match '^[yY]') { $autoRunWant = $true }
}
if ($autoRunWant) {
  [System.IO.File]::WriteAllText($autoRunMarker, '', (New-Object System.Text.UTF8Encoding($false)))
  'auto-run         : \i_know_what_i_am_doing.txt written - loader auto-runs at'
  '                   every boot (5s, any key aborts). Remove: delete that file.'
} elseif (Test-Path $autoRunMarker) {
  'auto-run         : \i_know_what_i_am_doing.txt already on the stick (kept).'
}

''
'Next boot on THIS pc:'
'  1. Suspend BitLocker first if enabled: Suspend-BitLocker -MountPoint C: -RebootCount 2'
'  2. Boot from the stick -> shim says "Verification failed: (0x1A)" -> press any key'
'     in the 10s window -> MokManager.'
'  3. Enroll hash from disk -> MOK_ENROLL_THIS_FILE_FROM_HASH.efi (stick root).'
'  4. Set one-time password -> reboot -> Enroll MOK -> password.'
'  5. Loader: Space/Enter within 30s to run the transaction.'
'NOTE: hash enrollment is per-build; re-running this builder needs a fresh enrollment.'
