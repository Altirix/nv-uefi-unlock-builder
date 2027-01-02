# build-stick.ps1 - a self-contained builder for an nv-uefi-unlocker
# Secure Boot Route B (MokManager hash-enrollment) boot stick.
#
# HOW TO USE (on the target pc):
#   1. Format a USB stick FAT32. Copy this one file onto it.
#   2. On that pc, run:  powershell -ExecutionPolicy Bypass -File F:\build-stick.ps1
#      Default target: the stick this script sits on if that is a FAT32
#      USB stick, else the single FAT32 USB stick attached, else this
#      script's own folder. -Root X:\ always overrides.
#   3. The builder downloads everything it needs (nothing is vendored),
#      checks sha256, builds the stick root for this pc's GPU
#      (-Family localhost auto-detects), stages the shim + MokManager,
#      then prints the next-boot enrollment steps.
#
# Supported GPUs (upstream routing - one payload per family; the loader
# reads the real die id at boot and adapts, so every die of a family
# works):
#   tu10x  RTX 20     TU102/104/106, TITAN/Quadro RTX, CMP 40/50HX
#   tu11x  GTX 16     TU116/117, CMP 30HX (mainline since v2.3.0-rc6)
#   ga102  RTX 30     GA102/104/106 (family asset label - not GA102-only)
#   ad102  RTX 40     AD102/103/104/106/107 (same: family label)
# Pascal (GTX 10): the stick does nothing (no payload family; no FEAT
#   clamp; no ReBAR), so the builder does not build on a Pascal target:
#   it runs the in-OS unlock (ssdiag --pascal-unlock, upstream main
#   branch 2027-01-02), states that no stick is needed, and offers the
#   logon startup script (like the Ada logon race). Evidence-allowlist
#   device ids only (GP102 1b06 / GP104 1b81 / GP106 1c02). The pinned
#   ssdiag 0.9.16 asset predates the flag; the builder then offers to
#   pull the source from main and build it locally (needs cargo) - see
#   the README "Pascal TPC route" section.
# Volta / Maxwell 2: theoretical only upstream (read-only scans; no
#   unlock transactions).
# Not supported upstream: Maxwell 1 / Kepler and earlier, GA100 (A100),
# Hopper, RTX 50 / Blackwell. Full per-card matrix + device-id ranges:
# upstream docs/compatibility.md.
#
# Ampere TPC note: tested GA10x samples (issue #404) show that cut TPCs
# are fused off (SECURE_FUSE_RESENSE_DISABLE = 1). TPC recovery did not
# work on a tested card. The base unlock (SS/Quadro/ReBAR) still works.
# The Ampere asks offer a clear skip: answer 0 (or Enter) for no TPC
# unlock. GPC unlock is Turing-only (see -GpcUnlock).
#
# Pinned downloads (all sha256-verified before use):
#   - nv-uefi-unlocker v2.3.0-rc8 release zip  (loader + make-usbroot + assets)
#   - pe-sbat.exe from the v2.3.0-rc1 release page (.sbat patch tool)
#   - make-secureboot-cert.ps1 pinned to commit 3a2144d (verified revision)
#   - Ubuntu shim-signed 1.59+15.8-0ubuntu2 deb (MS-signed shim + MokManager)
#   - ssdiag-x86_64-windows-0.9.16.exe from the pinned tag's release page
#     (best effort: only for the TPC map snapshot in step 6.6)
#
# Optional: -TpcUnlock all-off | GPC0.TPC0 | GPC1.TPC4,GPC2.TPC0 ...
#   Omit it and the builder asks after the 6.6 snapshot: it lists the
#   map's OFF/REC cells and writes \tx.ini from your pick. DEFECTIVE
#   cells are listed separately as a gated test-only option (off by
#   default; force-enabling them gives Code 43). It writes
#   \tx.ini to arm the TPC fuse-shadow unlock.
#   tu10x: all-off is fine. tu11x (GTX 16): standard picks (all-off
#   optional, card-dependent). ga102: explicit positions only (all-off
#   is refused). The ask offers 0 = no TPC unlock (base unlock only) on
#   every family. Ada: EFI-side tpc_unlock is not supported (AD107 does
#   explicit tpc_lock only; Ada TPC unlock uses the Windows ssdiag
#   --ovr-race route). Writes are volatile shadows; a power cycle
#   reverts them. tx.ini never changes the MOK hash (the loader binary
#   is unchanged).
#   The Quadro override is ON by default for 20/30/40 series (reverse
#   gate, since rc6). Opt out with quadro = false in tx.ini, or a
#   \tx-no-quadro.txt marker.
#
# Optional: -GpcUnlock SPEC    Turing only (rc7, issue #415): revive
#   whole-row-disabled GPCs with the two-pass PCIe FLR path. SPEC =
#   all-off (auto-selects every whole-row-disabled GPC with recoverable
#   TPCs) or an explicit list (GPC0,GPC2). Without -TpcUnlock the
#   builder writes the standard rc7 pairing (gpc_unlock + tpc_unlock =
#   all-off); with -TpcUnlock it writes both keys together. Factory
#   [DEF] TPCs stay off (forcing them crashes the driver). It requires
#   PCIe FLR (DEVCAP bit28); non-FLR cards (e.g. T10) fail closed in
#   the loader. The interactive TPC ask offers this automatically when
#   the map shows a whole-row-disabled GPC; -GpcUnlock is the scripted
#   path. GA10x/Ada refuse it (Turing-only).
#
# Optional: -TxKey KEY=VALUE[;KEY=VALUE...]   rc8 passthrough: adds
#   extra keys to the tx.ini the builder writes. Examples: -TxKey
#   'rebar_route=auto;rebar_realloc=auto;acpi_widen=auto'. The keys are
#   appended after the TPC/GPC lines. They are written even when
#   TPC/GPC arming is skipped or refused (the tx.ini then carries only
#   these keys). The builder refuses tpc_unlock/gpc_unlock here (it
#   writes those itself). Values are passed through verbatim; the loader
#   validates them and fails closed. Console builds also ask about the
#   rc8 feature keys interactively (step 4/6); keys given here are
#   skipped by that ask (a duplicate key = INI-REFUSED at boot).
#
# Optional: -AdaOvr   Ada only: run the documented in-OS TPC step
#   directly (ssdiag --ovr-race --sync-wpr --select <devid>; device id
#   read from this pc's GPU; relaunches elevated when needed). The race
#   only works when the boot already has the stick unlock applied. A
#   plain Ada build offers this at the end (one y + one UAC); this flag
#   also runs it standalone. Volatile: replay after every cold boot.
#
# Optional: -AdaOvrStartup   Ada only, one-time setup: install the race
#   as a SYSTEM logon task (%ProgramData%\NV-Unlock\ssdiag.exe +
#   ada-ovr.bat + task "NV-Unlock AdaOvr" + a "NV-Unlock AdaOvr.bat"
#   status entry in the user's Startup folder). Every logon then
#   replays the volatile override with no UAC prompt. Needs admin;
#   check ada-ovr.log. A plain Ada build offers this install at the end
#   (one y + one UAC).
#
# Optional: -AutoRun   write \i_know_what_i_am_doing.txt to the stick,
#   so the loader auto-runs the GPU transaction at every boot (5s
#   countdown, any key aborts) instead of waiting up to 30s for
#   Space/Enter. The maker script asks about this at build time; the
#   builder no longer re-asks. -AutoRun writes the marker directly.
#   It does not change the MOK hash. Remove it by deleting the file
#   from the stick.
#
# Optional: -PayloadVariant NAME   swap the release GPU payload for an
#   experimental payload, staged under the loader's fixed name
#   v67-<family>-four-plm.bin. A plain build asks instead - a numbered
#   offer per the detected family (Enter = release default), so no flag
#   is needed; -PayloadVariant skips the ask. Options: ga102 (RTX 30):
#   aon42 (rc8 42-write all-AON golden; opens the ecc/rebar_cap/sriov
#   gates - generated by the release's own asset tool and sha-verified)
#   | six | doors59 (59-write all-gates fallback - the remedy when the
#   loader logs "TPC-EDIT: CHECK FAILED preflight"); tu10x (RTX 20):
#   doors328 (aggressive all-gates, TU102/TU104/TU106 only - never
#   combine with \tx-wdata-probe.txt). No experimental variants exist
#   for tu11x (GTX 16) or ad102 (Ada): the release payload is already
#   the mainline golden for both (the old Ada feat-reconf payload +
#   marker are retired upstream). The ask offers 0 = no TPC payload
#   (release default) on every family; the Ampere note marks six/doors59
#   as diagnostic. A rebuild without choosing a variant restores
#   the release payload - the maker re-stages it every run. Custom
#   payloads are not in the loader's pin list: expect a PROVENANCE
#   MISMATCH warning at boot (the expected fnv1a32 is printed when
#   documented) - the loader continues.
#
# Optional: -Label text   rename the built FAT32 volume (default
#   NV-UNLOCK; '' skips the rename). Cosmetic only - the volume label
#   is not part of any MOK hash; non-FAT32 roots are never touched.
#
# Optional: -Ssdiag PATH   override the ssdiag binary for the TPC map
#   snapshot. By default the builder downloads
#   ssdiag-x86_64-windows-0.9.16.exe from the pinned tag's release page
#   (sha256-verified, cached in %TEMP%\nvuu-builder like the other
#   tools) - never a local copy. After the build it saves the TPC/GPC
#   map section of ssdiag's read-only deep scan to \tpc-map.txt on the
#   stick. The deep scan needs admin (it installs the pinned pmxdrv
#   probe driver for the duration). When the builder itself is not
#   elevated, it launches a hidden elevated copy of this script with
#   -TpcMapOnly (one UAC prompt, no second window to read or close),
#   waits for the scan, and prints the map here. Declining the prompt
#   just skips the snapshot. A failed ssdiag download just skips the
#   step; the build always stays complete. -TpcMapOnly alone runs just
#   the snapshot: powershell -File build-stick.ps1 -TpcMapOnly
#
# Version channels (GitHub API, checked at run time):
#   -Check               print pinned vs latest stable/prerelease tags, then exit
#   -Channel stable      newest non-prerelease release
#   -Channel prerelease  newest of all releases
#   -Tag vX.Y.Z          exact tag
#   Non-pinned tags are verified against the release's own SHA256SUMS
#   asset (not hardcoded). Only v2.3.0-rc8 is fully tested with this
#   builder; anything older than 2.3.0-rcX predates the Route B
#   toolchain - it warns.
#
# FLOW (the console step banners match these):
#   0/6    pre-flight - stick gate (must be a FAT32 USB stick), tar, work dirs
#   0.5          - version check / channel resolution (-Check exits here)
#   1/6          - downloads: pinned tools + release zip, sha256-verified
#   2/6          - extract release zip + shim deb (+ PS 5.1 maker patch)
#   3/6          - make-usbroot (upstream maker) -> loader + assets on stick
#                  (+ Turing GSP firmware mode EnableGpuFirmware=1 applied
#                  on this pc - hidden elevated copy via UAC when needed;
#                  + GSP helper staged on the stick)
#   3.5/6        - payload variant (flag or ask; AFTER the maker so it wins)
#   4/6          - tx.ini TPC/GPC arming (flag path; the TPC pick ask
#                  happens later, after the 6.6 map) + the rc8 feature
#                  keys (rebar_route, rebar_realloc, acpi_widen, msix,
#                  devid_swap, ecc, rebar_cap, sriov). Upstream asks
#                  about none of these keys, so the builder asks here
#                  (console runs; -TxKey covers scripted runs).
#   5/6          - Route B staging (shim + MokManager + hash enrollment)
#   6/6          - enroll marker + byte-match + hashes
#   6.5          - volume label (cosmetic, FAT32 only)
#   6.6          - TPC map snapshot (ssdiag; relaunches elevated if needed)
#   then         - TPC pick ask / Ada map check + asks, auto-run marker
#                  report, next-boot summary, reboot offer
# Short-circuit modes (-TpcMapOnly / -AdaOvr / -AdaOvrStartup /
# -PascalStartup) exit before step 0/6 and never pass the stick gate.
# A Pascal target (-Family gp10x, or WMI sees only Pascal allowlist
# devices) also exits before the stick gate: no stick is needed. The
# builder runs the in-OS unlock and offers the logon startup script.

param(
  [string]$Family    = 'localhost',
  [string]$TpcUnlock = '',
  [string]$GpcUnlock = '',
  # rc8 passthrough: extra tx.ini keys, ";"-separated in one string,
  # e.g. -TxKey 'rebar_route=auto;acpi_widen=auto'. See the -TxKey note
  # in the header (rebar_route, rebar_realloc, acpi_widen, devid_swap,
  # ecc, ...). A single string (not [string[]]) so -File and -Command
  # invocations behave identically: -File refuses a repeated parameter.
  [string]$TxKey    = '',
  [ValidateSet('pinned', 'stable', 'prerelease')]
  [string]$Channel   = 'pinned',
  [string]$Tag       = '',
  [switch]$Check,
  [string]$Label     = 'NV-UNLOCK',
  [string]$Ssdiag    = '',
  [ValidateSet('', 'aon42', 'six', 'doors59', 'doors328')]
  [string]$PayloadVariant = '',
  [switch]$TpcMapOnly,
  [switch]$AdaOvr,
  [switch]$AdaOvrStartup,
  [switch]$PascalStartup,
  [switch]$TuringGsp,
  [switch]$AutoRun,
  # Target stick root. Default ('') = auto-resolved before step 0: the
  # stick this script sits on if that is a FAT32 USB stick, else the
  # single FAT32 USB stick attached, else (no stick attached) this
  # script's own folder. An explicit -Root always wins.
  [string]$Root      = '',
  [string]$Work      = (Join-Path $env:TEMP 'nvuu-builder')
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Step($m) { Write-Host ''; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Fail($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }

# Output convention for this script:
#   - Helpers that RETURN a value (verdict, spec, choice) print everything
#     with Write-Host and return only the value.
#   - Display/ask helpers emit plain strings; the top-level script prints
#     them. Write-TxIni follows this (its note flows to the console).
#   - Write-Host is otherwise reserved for warnings and colours.

# Argument list for relaunching this builder as a child process (elevated
# or hidden): always -NoProfile -ExecutionPolicy Bypass -File <self>, then
# the mode args. Used by the TPC map snapshot and both Ada short-circuits,
# so "the builder launches itself again" reads the same at every site.
function New-SelfArgs {
  param([string[]]$ModeArgs)
  return @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") + $ModeArgs
}

function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal $id
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch {
    return $false
  }
}

# ---- stick target gate ---------------------------------------------------------
# UEFI firmware only boots FAT32 volumes, and the boot stick must be a USB
# drive. Get-StickVerdict classifies -Root; the pre-flight call site turns the
# non-ok verdicts into a hard stop with format instructions. Verdicts:
#   ok | notfat | unformatted | notusb | novol | nodrive | usbunknown
function Get-StickVerdict {
  param([string]$Root)
  $v = [pscustomobject]@{ Verdict = 'ok'; Drive = ''; Fs = ''; BusType = '' }
  if ($Root -notmatch '^([A-Za-z]):') { $v.Verdict = 'nodrive'; return $v }
  $v.Drive = $Matches[1]
  $vol = Get-Volume -DriveLetter $v.Drive -ErrorAction SilentlyContinue
  if (-not $vol) { $v.Verdict = 'novol'; return $v }
  $v.Fs = [string]$vol.FileSystem
  if (-not $vol.FileSystem) { $v.Verdict = 'unformatted'; return $v }
  if ($vol.FileSystem -ne 'FAT32') { $v.Verdict = 'notfat'; return $v }
  # Best-effort USB check: Get-Disk needs admin, so when it is unavailable
  # fall back to the volume's DriveType (Removable on flash sticks).
  try {
    $pn = (Get-Partition -DriveLetter $v.Drive -ErrorAction Stop).DiskNumber
    if ($null -ne $pn) {
      $bt = [string](Get-Disk -Number $pn -ErrorAction Stop).BusType
      $v.BusType = $bt
      if ($bt) { if ($bt -ne 'USB') { $v.Verdict = 'notusb' }; return $v }
    }
  } catch { }
  if ($vol.DriveType -eq 'Removable') { return $v }
  $v.Verdict = 'usbunknown'; return $v
}

# The default -Root target: roots of the FAT32 USB sticks attached right
# now, one "X:\" string per stick. Reuses Get-StickVerdict so detection
# can never disagree with the gate: only verdict 'ok' is offered (a
# volume the gate would merely warn about - usbunknown - is never
# auto-picked; the user confirms that case with an explicit -Root).
function Get-StickRootCandidates {
  $roots = @()
  foreach ($vol in (Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.FileSystem -eq 'FAT32' -and $_.DriveLetter })) {
    if ((Get-StickVerdict "$($vol.DriveLetter):\").Verdict -eq 'ok') { $roots += "$($vol.DriveLetter):\" }
  }
  return $roots
}

# ---- colour handling for the ssdiag map ------------------------------------
# ssdiag paints the map with ANSI VT codes on a real console, but it
# falls back to plain text when its output goes to a pipe. SSDIAG_COLOR=
# force (per its --help) keeps the codes on even in a pipe, so
# tpc-map.txt carries the same colours as the live scan. Printing: the
# codes render natively in Windows Terminal and in classic consoles once
# VT processing is on (set below). Where VT cannot turn on, the codes
# are stripped so conhost never shows junk.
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
  # With -Family localhost, the maker resolved the real family into
  # nvuu-stick.json. Gate on that file, not on the literal word
  # 'localhost'.
  $fam = $Family.ToLower()
  if ($fam -eq 'localhost' -and (Test-Path (Join-Path $Root 'nvuu-stick.json'))) {
    try { $fam = ([string](Get-Content (Join-Path $Root 'nvuu-stick.json') -Raw | ConvertFrom-Json).families).ToLower() } catch { }
  }
  return $fam
}

function Get-AdaDevId {
  # PCI device ids (e.g. 28e1) of every NVIDIA GPU this pc can see, for
  # the in-OS ssdiag --select flag. The stick's nvuu-stick.json carries
  # the family only, so WMI is the source. Returns an array (may be empty).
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
  } catch {
    # Surface the real reason (WMI broken/disabled) instead of failing
    # silently into the caller's "no NVIDIA GPU visible" message.
    Write-Host "WARNING: could not query Win32_VideoController ($($_.Exception.Message)) - treating as no NVIDIA GPU" -ForegroundColor Yellow
  }
  return $ids
}

# ---- Pascal detection (the no-stick route) ------------------------------------
# Upstream added the Pascal TPC unlock on 2027-01-02 (main branch): an
# in-OS step, ssdiag --pascal-unlock. No EFI loader, no stick, no payload
# family - the stick loader does nothing on Pascal. The unlock allowlist
# (docs/pascal-gp106-unlock.md): the device id and the die must match
# together - GP102 1b06 (GTX 1080 Ti), GP104 1b81 (GTX 1070), GP106 1c02
# (GTX 1060 3GB).
$PascalDevIds = @('1b06', '1b81', '1c02')

function Test-PascalFamily($famRaw) {
  # -Family alias check: gp10x/gp102/gp104/gp106/gp107/gp108/pascal/10.
  return ([string]$famRaw).ToLower() -match '^(gp10x|gp10[24678]x?|pascal|10)$'
}

function Get-PascalRouteVerdict {
  # $true when this pc should take the no-stick Pascal route: an explicit
  # -Family gp10x/pascal, or WMI sees only Pascal allowlist devices (no
  # other NVIDIA GPU - a mixed machine keeps the normal build flow).
  if (Test-PascalFamily $Family) { return $true }
  if ($Family.ToLower() -ne 'localhost') { return $false }
  $ids = @(Get-AdaDevId)
  if ($ids.Count -eq 0) { return $false }
  return (@($ids | Where-Object { $PascalDevIds -notcontains $_ }).Count -eq 0)
}

# Shared prerequisites of the two Ada short-circuit modes (-AdaOvr runs
# the race once; -AdaOvrStartup installs it at every logon): the Ada
# family gate, the sha-pinned ssdiag, and exactly one visible NVIDIA GPU
# (the --select device id). Fails with the one actionable message when a
# prerequisite is missing; otherwise returns Family/Ssdiag/DeviceId.
# $modeName feeds the family-gate message; $multiGpuHint completes the
# multi-GPU message ("run ssdiag manually" / "install manually").
function Resolve-AdaRaceContext {
  param([string]$modeName, [string]$multiGpuHint)
  $fam = Get-ResolvedFamily
  if ($fam -notlike 'ad*') {
    Fail "-$modeName is for Ada families only (resolved family: $fam) - pass -Family explicitly (e.g. -Family ad102), or run with the stick plugged in so nvuu-stick.json resolves it."
  }
  $ss = $Ssdiag
  if (-not $ss) { $ss = Get-PinnedBestEffort $SsdiagPin (Join-Path $Work 'dl') 'the Ada TPC race needs ssdiag' }
  if (-not $ss) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  $ids = @(Get-AdaDevId)
  if ($ids.Count -eq 0) { Fail 'no NVIDIA GPU visible to this pc - cannot pick a --select device id' }
  if ($ids.Count -gt 1) { Fail "multiple NVIDIA GPUs detected ($($ids -join ', ')) - $multiGpuHint with the right --select id" }
  return [pscustomobject]@{ Family = $fam; Ssdiag = $ss; DeviceId = $ids[0] }
}

function Write-AdaOvrBat($path, $devid) {
  # The logon-race launcher that -AdaOvrStartup installs: it waits for
  # the driver to settle, then runs the volatile override and logs
  # everything next to itself. Plain ASCII + CRLF (cmd.exe bats must
  # not carry a BOM).
  $batLines = @(
    '@echo off'
    'rem NV-Unlock Ada TPC race - installed by build-stick.ps1 -AdaOvrStartup.'
    'rem Volatile GPU override: replays at every logon. Log: ada-ovr.log'
    'rem Remove: schtasks /Delete /TN "NV-Unlock AdaOvr" /F (then delete this folder)'
    'ping -n 16 127.0.0.1 >nul'
    'echo ==== %DATE% %TIME% ==== >>"%~dp0ada-ovr.log"'
    ('"%~dp0ssdiag.exe" --ovr-race --sync-wpr --select ' + $devid + ' >>"%~dp0ada-ovr.log" 2>&1')
    'echo exit code %ERRORLEVEL% >>"%~dp0ada-ovr.log"'
  )
  [System.IO.File]::WriteAllText($path, ($batLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Write-AdaOvrStartupBat($path, $instDir) {
  # The visible Startup-folder entry that -AdaOvrStartup installs. The
  # race itself runs in the SYSTEM logon task (no UAC); this bat is the
  # status check and pointer. It runs at every logon (instant, and
  # silent while the task is present), can run manually for an
  # immediate race, and shows the file locations and removal right where
  # the user can see them. The exe is NOT kept here - Startup executes
  # everything in it, and ssdiag.exe needs the --ovr-race arguments that
  # only the ProgramData bat carries.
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

function Write-PascalOvrBat($path) {
  # The logon-unlock launcher that -PascalStartup installs: waits for the
  # driver to settle, then runs the volatile Pascal TPC unlock and logs
  # everything next to itself. Plain ASCII + CRLF (cmd.exe bats must not
  # carry a BOM). Mirror of Write-AdaOvrBat (no --select: the upstream
  # allowlist matches device id + die itself).
  $batLines = @(
    '@echo off'
    'rem NV-Unlock Pascal TPC unlock - installed by build-stick.ps1 -PascalStartup.'
    'rem Volatile GPU override: replays at every logon. Log: pascal-unlock.log'
    'rem Remove: schtasks /Delete /TN "NV-Unlock PascalOvr" /F (then delete this folder)'
    'ping -n 16 127.0.0.1 >nul'
    'echo ==== %DATE% %TIME% ==== >>"%~dp0pascal-unlock.log"'
    ('"%~dp0ssdiag.exe" --pascal-unlock >>"%~dp0pascal-unlock.log" 2>&1')
    'echo exit code %ERRORLEVEL% >>"%~dp0pascal-unlock.log"'
  )
  [System.IO.File]::WriteAllText($path, ($batLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Write-PascalStartupBat($path, $instDir) {
  # The visible Startup-folder entry that -PascalStartup installs. The
  # unlock itself runs in the SYSTEM logon task (no UAC); this bat is the
  # status check and pointer. Mirror of Write-AdaOvrStartupBat.
  $stLines = @(
    '@echo off'
    'rem NV-Unlock Pascal TPC unlock - installed by build-stick.ps1 -PascalStartup.'
    'rem The unlock runs automatically at EVERY LOGON as the SYSTEM scheduled task'
    'rem "NV-Unlock PascalOvr" (at logon, highest, no UAC prompt). This file is the'
    'rem visible startup entry + status check; the unlock logs to pascal-unlock.log.'
    ('rem files   : ' + $instDir + '\ssdiag.exe, pascal-unlock.bat, pascal-unlock.log')
    ('rem log     : ' + $instDir + '\pascal-unlock.log (one entry per logon)')
    'rem run now : schtasks /Run /TN "NV-Unlock PascalOvr"'
    'rem remove  : schtasks /Delete /TN "NV-Unlock PascalOvr" /F, then delete the'
    'rem           files folder above and this file'
    'schtasks /Query /TN "NV-Unlock PascalOvr" >nul 2>&1'
    'if errorlevel 1 echo [NV-Unlock] scheduled task missing - re-run: build-stick.ps1 -PascalStartup'
  )
  [System.IO.File]::WriteAllText($path, ($stLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

# The OFF/REC cells of a TPC map are the unlock candidates: fuse/OFF and
# RECONF cuts with no DEF/CP marker. GPC-disabled rows and DEF/?? cells
# are not offered. Input may carry ANSI codes (SSDIAG_COLOR=force) -
# strip them first.
function Get-TpcCandidates($mapLines) {
  $cands = @()
  # The column width comes from the map's own header row (TPC0 TPC1 ...
  # TPCn). TPCs-per-GPC differs per chip (GA102 is 6; Turing/Ada rows can
  # be wider or narrower), so never hard-code a width - if there is no
  # header, fall back to all cells.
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

# DEFECTIVE cells (factory-test failures), listed SEPARATELY from the
# OFF/REC candidates on purpose. Forcing them is a gated test-only
# option: the EFI side verifies clean but Windows rejects the card
# (Code 43). Same row filtering as
# Get-TpcCandidates (GPC-disabled rows skipped; ?? cells are unknown,
# not known-defective, and stay out of both lists).
function Get-DefCells($mapLines) {
  $cells = @()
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
    $m = [regex]::Matches($t, '\[(OFF| ON|REC|DEF|\?\? ?)\]')
    $limit = if ($cols -gt 0 -and $m.Count -gt $cols) { $cols } else { $m.Count }
    for ($c = 0; $c -lt $limit; $c++) {
      if ($m[$c].Groups[1].Value.Trim() -eq 'DEF') { $cells += "$gpc.TPC$c" }
    }
  }
  return $cells
}

function Get-DisabledGpcs($mapLines) {
  # Whole-row-disabled GPCs: ssdiag marks them "GPC disabled" (0 TPC /
  # 0 SM). These are the rc7 gpc_unlock candidates - Turing-only, revived
  # with the two-pass PCIe FLR path (issue #415). Get-TpcCandidates
  # skips these rows on purpose (their TPC cells are not tpc_unlock
  # candidates on their own).
  $gpcs = @()
  foreach ($ln in $mapLines) {
    $t = ConvertFrom-Ansi $ln
    if ($t -match '^\s*GPC\d' -and $t -match 'GPC disabled') {
      $gpcs += [regex]::Match($t, 'GPC\d').Value
    }
  }
  return $gpcs
}

# Ada map check (no input needed). EFI-side tpc_unlock is refused on Ada,
# so the only question is whether any RECONFIG cuts are left to recover.
# Nothing recoverable means the chip is already fully unlocked (or has no
# cut TPCs): report that and skip. Otherwise list them and point at the
# route.
function Show-AdaTpcCheck($mapLines) {
  $cands = @(Get-TpcCandidates $mapLines)
  $rec = @($cands | Where-Object { $_.Kind -eq 'REC' })
  $off = @($cands | Where-Object { $_.Kind -eq 'OFF' })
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

# The ONLY writer of \tx.ini. Every arming path (the interactive ask, the
# -TpcUnlock flag, the -GpcUnlock pairing) goes through here, so the file
# format - ascii, LF line endings, exactly one trailing newline, no BOM -
# lives in one place. A wrong key or format here has burned this project
# before (a boot-refusing typo); reviewers can audit the format once.
# -TxKey lines ($script:TxKeyLines, resolved once in step 4) are appended
# after the TPC/GPC lines here; $script:TxIniWritten records that a write
# happened, so step 4 can still write a keys-only tx.ini when TPC/GPC
# arming is skipped or refused.
$script:TxIniWritten = $false
$script:TxKeyLines   = @()
function Write-TxIni($kvLines) {
  $txPath = Join-Path $Root 'tx.ini'
  if (Test-Path $txPath) { 'note: existing tx.ini replaced' }
  $lines = @($kvLines) + @($script:TxKeyLines)
  Set-Content -Path $txPath -Value (($lines -join "`n") + "`n") -Encoding ascii -NoNewline
  $script:TxIniWritten = $true
}

# -TxKey parsing: "key=value" entries (";"-separated in one string) ->
# "key = value" (the tx.ini line format). Syntax check only - the loader
# validates the values and fails closed. tpc_unlock/gpc_unlock are
# refused: the builder writes those itself, and duplicate keys in one
# tx.ini have no defined loader behaviour.
function Resolve-TxKeys($keys) {
  $out = @(); $seen = @{}
  foreach ($k in ((@($keys) -join ';') -split ';')) {
    $k = $k.Trim()
    if (-not $k) { continue }
    if ($k -notmatch '^([A-Za-z0-9_]+)\s*=\s*(\S.*)$') {
      Fail "-TxKey: '$k' not understood - use key=value (e.g. rebar_route=auto)"
    }
    $name = $Matches[1]; $val = $Matches[2].Trim()
    if ($name -in @('tpc_unlock', 'gpc_unlock')) {
      Fail "-TxKey: '$name' is written by the builder's TPC/GPC arming - drop it from -TxKey"
    }
    if ($seen[$name]) { Fail "-TxKey: duplicate key '$name'" }
    $seen[$name] = $true
    $out += "$name = $val"
  }
  $out
}

# Read-Host wrapper for the two gates that can ACT on an empty answer
# (the GPC pairing defaults to yes, the DEF gate to no). An empty line
# that arrives in under 150 ms cannot be a human answer - stale console
# buffer or closed stdin - so the prompt is shown once more with an
# explicit notice instead of silently falling to the default. A second
# instant-empty read is final and returns $null.
function Read-GateAnswer($prompt) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try { $a = Read-Host $prompt } catch { $a = $null }
  $sw.Stop()
  if ([string]::IsNullOrWhiteSpace($a) -and $sw.ElapsedMilliseconds -lt 150) {
    Write-Host 'no answer received - the empty line arrived before any key could be pressed.'
    Write-Host 'Answering once more; Enter takes the default.'
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    try { $a = Read-Host 'answer now, or Enter for the default:' } catch { $a = $null }
    $sw2.Stop()
    if ([string]::IsNullOrWhiteSpace($a) -and $sw2.ElapsedMilliseconds -lt 150) { return $null }
    return $a
  }
  return $a
}

# Interactive arming (console runs only, no -TpcUnlock given): number the
# candidates, take a pick ('a' = all), write \tx.ini byte-identical to
# what step 4 writes. Anything odd (no pick, bad numbers) just skips. On
# Ada it only runs the map check above (no tx.ini is ever written on Ada).
# The ask offers 0 = no TPC unlock (base unlock only) on every family;
# the Ampere note explains why 0 is the safe default there.
function Invoke-TpcUnlockAsk($mapLines) {
  $fam = Get-ResolvedFamily
  if ($fam -like 'ad*') { Show-AdaTpcCheck $mapLines; return }
  # rc7 Turing whole-GPC offer: when the map shows whole-row-disabled
  # GPC(s), the standard pairing (gpc_unlock = all-off + tpc_unlock =
  # all-off) is the headline unlock. Enter/y accepts; n falls through to
  # TPC-level picks only.
  if ($fam -like 'tu*') {
    $dgpcs = @(Get-DisabledGpcs $mapLines)
    if ($dgpcs.Count -gt 0) {
      ''
      "Whole-row-disabled GPC(s) on this map: $($dgpcs -join ', ')"
      'rc7 gpc_unlock revives them (Turing two-pass PCIe FLR, issue #415:'
      'the loader re-latches topology after FLR, then Pass 2 restores'
      'FEAT/SS/Quadro; factory [DEF] TPCs stay off; cards without PCIe FLR'
      'fail closed in the loader).'
      $ans = Read-GateAnswer 'Revive with gpc_unlock = all-off + tpc_unlock = all-off (standard pairing)? [Y/n]'
      if (-not $ans -or -not $ans.Trim() -or $ans.Trim().ToLower() -match '^y') {
        Write-TxIni @('gpc_unlock = all-off', 'tpc_unlock = all-off')
        "tx.ini armed    : gpc_unlock = all-off + tpc_unlock = all-off (family: $fam)"
        'Standard rc7 pairing: every healthy cut TPC recovers, [DEF] stays off.'
        'Takes effect on the next stick boot; a power cycle reverts. For'
        'selective picks answer n here, or edit tx.ini by hand afterwards.'
        return
      }
      'Skipping gpc_unlock - continuing with TPC-level picks only.'
    }
  }
  $cands = @(Get-TpcCandidates $mapLines)
  # Gated DEFECTIVE option, kept SEPARATE from the OFF/REC list on
  # purpose: force-enabling factory-DEFECTIVE TPCs gives Code 43 in
  # Windows even though the EFI side verifies clean. Off by default;
  # y arms them for testing only.
  $defCells = @(Get-DefCells $mapLines)
  $defSpecs = @()
  if ($defCells.Count -gt 0) {
    ''
    "DEFECTIVE cell(s) on this map (factory-test failures): $($defCells -join ', ')"
    'Test only: force-enabling DEFECTIVE TPCs makes the Windows driver'
    'reject the card (Code 43). The EFI side'
    'verifies clean, but the OS will not initialize it. Recovery: pull'
    'the stick and cold power cycle (volatile; the card returns to'
    'stock).'
    $ansD = Read-GateAnswer 'Include them (test only)? [y/N]'
    if ($ansD -and $ansD.Trim().ToLower() -match '^y') { $defSpecs = $defCells }
    else { 'DEFECTIVE cells left alone (safe default).' }
  }
  # DEF-only arm path (main pick skipped/empty/invalid): shared by the
  # three skip branches below. Returns $true when something was armed.
  $armDefOnly = {
    if ($defSpecs.Count -gt 0) {
      $specD = $defSpecs -join ','
      Write-TxIni @("tpc_unlock = $specD")
      "tx.ini armed    : tpc_unlock = $specD (family: $fam) - TEST ONLY: DEFECTIVE cells included - expect Code 43; recovery: cold power cycle"
      return $true
    }
    return $false
  }
  if ($cands.Count -eq 0) {
    if (& $armDefOnly) { return }
    if ($defCells.Count -eq 0) {
      # The map reads live state: on a card that is unlocked right now
      # (volatile shadows) every cut cell reads [ON], so there is nothing
      # to arm. Say so instead of passing silently.
      'Every cell reads enabled: the card is unlocked right now (volatile'
      'shadows). The fuse map only reads back after a cold power cycle.'
      'tx.ini left untouched - cold-boot and re-run to re-arm.'
    } else {
      'No OFF/REC unlock candidates on this map - tx.ini left unwritten.'
    }
    return
  }
  ''
  if ($fam -like '*ga102*') {
    'Ampere note: tested GA10x samples (issue #404) show cut TPCs are fused'
    'off (SECURE_FUSE_RESENSE_DISABLE = 1). TPC recovery did not work on a'
    'tested card. The base unlock (SS/Quadro/ReBAR) still works. Answer 0'
    'to skip TPC unlock (base unlock only).'
  }
  'Unlock candidates on this map (OFF = fuse/OFF, REC = RECONF):'
  $i = 0
  foreach ($c in $cands) { $i++; Write-Host ("  [{0}] {1}  {2}" -f $i, $c.Spec, $c.Kind) }
  $prompt = 'Numbers to unlock (comma-separated), a = all, 0 = no TPC unlock (base unlock only), Enter = skip'

  try { $ans = Read-Host $prompt } catch { $ans = $null }
  if (-not $ans -or -not $ans.Trim()) {
    if (& $armDefOnly) { return }
    'Skipped - tx.ini left unwritten (stick stays on the safe default).'
    return
  }
  if ($ans.Trim() -eq '0') {
    if (& $armDefOnly) { return }
    'Skipped TPC unlock - tx.ini left unwritten (base unlock only).'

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
    if (& $armDefOnly) { return }
    Write-Host 'No valid numbers given - tx.ini left unwritten.' -ForegroundColor Yellow
    return
  }
  $spec = ((@($uniq | ForEach-Object { $_.Spec }) + $defSpecs) | Select-Object -Unique) -join ','
  Write-TxIni @("tpc_unlock = $spec")
  "tx.ini armed    : tpc_unlock = $spec (family: $fam)"
  if ($defSpecs.Count -gt 0) {
    'NOTE: DEFECTIVE cells included in the pick - expect Code 43 in'
    'Windows; recovery: pull the stick and cold power cycle.'
  }
  'Takes effect on the next stick boot (loader transaction); power cycle'
  'reverts the shadows. Re-run -TpcMapOnly any time to re-check the map.'
}

# Run ssdiag's read-only deep scan once, take the TPC/GPC map section
# (table header -> experimentability verdict on Ampere/Ada/Hopper, or ->
# the family VERDICT line on Turing/Blackwell; plus the trailing OFF =
# note when present), and save it to \tpc-map.txt on $root. Best effort:
# no map / no admin just warns; it never throws past this function.
function Save-TpcMap($ss, $root) {
  Write-Host "ssdiag        : $ss"
  $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  $prevCol = $env:SSDIAG_COLOR
  try {
    # Keep ssdiag's own colour codes on even in the pipe (its --help:
    # SSDIAG_COLOR=force) so the saved map keeps the live-scan colours.
    $env:SSDIAG_COLOR = 'force'
    try { $ssOut = & $ss 2>&1 | Out-String } catch { $ssOut = '' }
  } finally {
    $ErrorActionPreference = $prevEAP
    if ($null -eq $prevCol) { Remove-Item Env:SSDIAG_COLOR -ErrorAction SilentlyContinue } else { $env:SSDIAG_COLOR = $prevCol }
  }
  $lines = $ssOut -split "`r?`n"
  # Anchor matching runs on an ANSI-stripped copy: SSDIAG_COLOR=force keeps
  # colour codes on even in a pipe, and the stripped copy makes the match
  # colour-proof either way. The saved section still uses $lines, so
  # tpc-map.txt keeps the live-scan colours.
  $plain = @($lines | ForEach-Object { ConvertFrom-Ansi $_ })
  $sIdx = -1
  for ($i = 0; $i -lt $plain.Count; $i++) { if ($plain[$i] -match '^\s*TPC0\s+TPC1') { $sIdx = $i; break } }
  $eIdx = -1
  if ($sIdx -ge 0) {
    # Ampere/Ada/Hopper: the section ends at the experimentability verdict.
    for ($i = $sIdx; $i -lt $plain.Count; $i++) {
      if ($plain[$i] -match '^\s*experimentability:') { $eIdx = $i; break }
    }
    if ($eIdx -lt 0) {
      for ($i = $sIdx; $i -lt $plain.Count; $i++) {
        if ($plain[$i] -match '^\s*\[(PASS|FAIL)\] TPC scan') { $eIdx = $i; break }
      }
    }
    # Turing (and Blackwell): no experimentability line - the map section
    # ends at the family verdict line after the matrix.
    if ($eIdx -lt 0) {
      for ($i = $sIdx; $i -lt $plain.Count; $i++) {
        if ($plain[$i] -match '^\s*VERDICT \[') { $eIdx = $i; break }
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
    Write-Host 'WARNING: ssdiag produced no TPC map section - snapshot skipped' -ForegroundColor Yellow
    # Best-effort diagnostics: echo ssdiag's last non-empty lines (ANSI
    # stripped) and keep the full output beside the stick, so the real
    # reason is visible - a driver/permission error, an unknown die,
    # "BAR0 LOST", or simply no NVIDIA card - not a blind guess.
    $plainLines = @($lines | ForEach-Object { ConvertFrom-Ansi $_ })
    $tail = @($plainLines | Where-Object { $_.Trim() } | Select-Object -Last 15)
    foreach ($t in $tail) { Write-Host "  $t" }
    try {
      $diagPath = Join-Path $root 'ssdiag-last-output.txt'
      [System.IO.File]::WriteAllText($diagPath, $ssOut, (New-Object System.Text.UTF8Encoding($false)))
      Write-Host "full ssdiag output kept: $diagPath"
    } catch { }
  }
}

# Where the stick files go. -Root wins when given. Otherwise: the stick
# this script sits on when that is a FAT32 USB stick (the documented
# "builds the stick it sits on" behaviour, and immune to a second stick
# confusing detection) - a subfolder of that stick is promoted to the
# volume root, since firmware only boots \EFI\ from there; else the
# single FAT32 USB stick attached; else this script's own folder when
# no stick is attached (the gate below then fails closed with format
# instructions - nothing unbootable is written silently). Multiple
# attached sticks with the script elsewhere is ambiguous: fail and make
# the caller choose.
if (-not $Root) {
  $scriptVerdict = $null
  if ($PSScriptRoot) { $scriptVerdict = Get-StickVerdict $PSScriptRoot }
  if ($scriptVerdict -and $scriptVerdict.Verdict -eq 'ok') {
    $Root = "$($scriptVerdict.Drive):\"
    if ("$($scriptVerdict.Drive):" -ne $PSScriptRoot.TrimEnd('\')) {
      "note         : script folder is a subfolder of the stick - targeting the volume root $Root (firmware only boots \EFI\ at the root)"
    }
  } else {
    $cands = @(Get-StickRootCandidates)
    if ($cands.Count -eq 1) {
      $Root = $cands[0]
    } elseif ($cands.Count -gt 1) {
      Fail "multiple FAT32 USB sticks are attached ($($cands -join ', ')) - pass -Root X:\ to choose one"
    } elseif ($PSScriptRoot) {
      $Root = $PSScriptRoot
    } else {
      Fail 'no -Root given, no FAT32 USB stick attached, and the script was not run from a file (-File) - plug the stick in or pass -Root X:\'
    }
  }
}
$AdaTpcMsg = ('Ada EFI-side tpc_unlock is not supported (loader gate: auto modes are Turing-only;' +
  ' AD107 supports explicit tpc_lock only; GA102 experimental explicit tpc_unlock/tpc_lock only).' +
  ' Ada TPC recovery is the in-OS ssdiag --ovr-race route - the "Ada TPC route"' +
  ' section of the stick README carries the full recipe (repo issue #369).')

# ---- pinned tool prerequisites (the release zip is resolved per channel) -----
$Repo = 'physicsdolphin/nv-uefi-unlocker'
$PinnedTag = 'v2.3.0-rc8'
# Named pins (no positional indexing downstream): .sbat patch tool, the
# Route B cert maker (commit-pinned), and the MS-signed shim deb.
$peSbatPin = @{
  Name = 'pe-sbat.exe'
  Url  = "https://github.com/$Repo/releases/download/v2.3.0-rc1/pe-sbat-x86_64-windows-0.1.0.exe"
  Sha  = 'E3699596EE0F68FE079226CA3D220E8B64D6BF2DE686723F0367123B006B981A'
}
$certMakerPin = @{
  Name = 'make-secureboot-cert.ps1'
  Url  = "https://raw.githubusercontent.com/$Repo/3a2144d24ebd7118f0087cd62a22d58d1f9511b3/tools/make-secureboot-cert.ps1"
  Sha  = '9EA00686797EA76F894AE6DB918F59489FE2F7A378661AAA7EE429F3F01CCCB0'
}
$shimDebPin = @{
  Name = 'shim-signed_1.59+15.8-0ubuntu2_amd64.deb'
  Url  = 'https://archive.ubuntu.com/ubuntu/pool/main/s/shim-signed/shim-signed_1.59+15.8-0ubuntu2_amd64.deb'
  Sha  = 'F8ED71CE2D91A304B6D5EB84997F846F331B554578BC02DBFE78E13AD8AC81A9'
}

# ssdiag for the step 6.6 TPC map snapshot: fetched like the other pinned
# tools (same dl\ cache + sha256 verification) from the pinned tag's
# release page, but best effort - a failed fetch skips the snapshot,
# never the build.
$SsdiagPin = @{
  Name = 'ssdiag-x86_64-windows-0.9.16.exe'
  Url = "https://github.com/$Repo/releases/download/$PinnedTag/ssdiag-x86_64-windows-0.9.16.exe"
  Sha = 'C1F7446339DF1240CF57C5010715FFFB1608B65BE4996B5D1B447A79D5C2CB0E'
}

# The pull+build tracks a fixed upstream commit, not main: main moves
# under a cached mirror mid-build. Bump this sha and the matrix cell
# that cites the Pascal unlock together.
$SsdiagMainPin = '5e64d74f02f8f247b518fab672f7c450290c331e'

# ssdiag --pascal-unlock: the pinned 0.9.16 asset predates the flag; the
# flag lives on upstream main only and no published prebuilt carries it.
# Test-SsdiagFlag checks a binary; Get-MainSsdiag pulls the ssdiag crate
# from a pinned upstream commit ($SsdiagMainPin) and builds it locally
# (needs cargo), cached under dl\main (repo mirror, wiped when the pin
# changes). A local build carries no checksum: warn on use.
function Test-SsdiagFlag($exe) {
  if (-not $exe -or -not (Test-Path $exe)) { return $false }
  # EAP=Continue locally: the script-wide Stop preference would turn any
  # stderr line from the exe into a terminating error.
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try {
    return ((& $exe --help 2>&1 | Out-String) -match 'pascal-unlock')
  } catch { return $false } finally { $ErrorActionPreference = $prevEap }
}

function Get-UpstreamDir($RepoDir, $Dst) {
  # Mirrors one upstream main directory into a local cache dir.
  $files = $null
  try {
    $files = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/contents/$RepoDir`?ref=$SsdiagMainPin" -Headers @{'User-Agent'='nv-uefi-unlocker-builder'}
  } catch {
    $script:SsdiagMainErr = "could not list upstream $RepoDir : $($_.Exception.Message)"
    return $false
  }
  if (@($files).Count -eq 1 -and $files.type -eq 'file') {
    $script:SsdiagMainErr = "upstream path $RepoDir is a file, not a directory"
    return $false
  }
  New-Item -ItemType Directory -Path $Dst -Force | Out-Null
  foreach ($f in @($files)) {
    if ($f.name -eq '.gitignore') { continue }
    if ($f.type -eq 'dir') {
      if (-not (Get-UpstreamDir "$RepoDir/$($f.name)" (Join-Path $Dst $f.name))) { return $false }
      continue
    }
    if ($f.type -ne 'file') { continue }
    # raw.githubusercontent occasionally 404s a file that exists; retry
    $dstF = Join-Path $Dst $f.name
    $okF = $false
    for ($try = 1; $try -le 3 -and -not $okF; $try++) {
      try {
        Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$Repo/$SsdiagMainPin/$RepoDir/$($f.name)" -OutFile $dstF -UseBasicParsing -Headers @{'User-Agent'='nv-uefi-unlocker-builder'}
        $okF = $true
      } catch {
        if ($try -eq 3) {
          $script:SsdiagMainErr = "download failed ($RepoDir/$($f.name)): $($_.Exception.Message)"
          return $false
        }
        Start-Sleep -Seconds 2
      }
    }
  }
  return $true
}

function Get-UpstreamFile($RepoFile, $Dst) {
  # Always re-downloads: upstream main moves, and a stale mirror file
  # (e.g. a #[path] include whose symbols grew upstream) breaks the build.
  New-Item -ItemType Directory -Path (Split-Path $Dst -Parent) -Force | Out-Null
  for ($try = 1; $try -le 3; $try++) {
    try {
      Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$Repo/$SsdiagMainPin/$RepoFile" -OutFile $Dst -UseBasicParsing -Headers @{'User-Agent'='nv-uefi-unlocker-builder'}
      return $true
    } catch {
      if ($try -eq 3) {
        $script:SsdiagMainErr = "download failed ($RepoFile): $($_.Exception.Message)"
        return $false
      }
      Start-Sleep -Seconds 2
    }
  }
}

function Get-MainSsdiag {
  # Returns a locally built ssdiag exe carrying --pascal-unlock, or $null;
  # $script:SsdiagMainErr carries the reason. The crate is pulled under
  # dl\main mirroring the repo layout, so relative path dependencies
  # (reswin) resolve; those are pulled too, recursively. #[path] mod
  # includes that reach outside the crate (falcgen/src/bip3.rs) are
  # pulled file by file.
  $script:SsdiagMainErr = $null
  $root = Join-Path $Work 'dl\main'
  # the mirror is pinned: a cache from another commit (or from the old
  # main-tracking era, which wrote no marker) is wiped so the build tree
  # matches $SsdiagMainPin exactly.
  $pinFile = Join-Path $root 'SSDIAG_PIN'
  $pinOk = (Test-Path $pinFile) -and ((Get-Content $pinFile -Raw).Trim() -eq $SsdiagMainPin)
  if (-not $pinOk -and (Test-Path $root)) { Remove-Item $root -Recurse -Force }
  $dir = Join-Path $root 'tools\ssdiag'
  $rel = Join-Path $dir 'target\release'
  foreach ($c in @(Get-ChildItem (Join-Path $rel '*.exe') -ErrorAction SilentlyContinue)) {
    if (Test-SsdiagFlag $c.FullName) { return $c.FullName }
  }
  $cargo = Get-Command cargo -ErrorAction SilentlyContinue
  if (-not $cargo) {
    $script:SsdiagMainErr = 'cargo not found (install Rust from rustup.rs, or pass -Ssdiag PATH)'
    return $null
  }
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  if (-not (Get-UpstreamDir 'tools/ssdiag' $dir)) { return $null }
  # path dependencies, recursively
  $todo = @(@{ Repo = 'tools/ssdiag'; Local = $dir })
  while ($todo.Count) {
    $cur = $todo[0]; $todo = @($todo | Select-Object -Skip 1)
    $man = Join-Path $cur.Local 'Cargo.toml'
    if (-not (Test-Path $man)) { continue }
    foreach ($m in [regex]::Matches((Get-Content $man -Raw), 'path\s*=\s*"([^"]+)"')) {
      $depPath = $m.Groups[1].Value
      # skip crate-internal file paths (e.g. [[bin]] path = "main.rs");
      # real crate deps point outside the manifest dir
      if ($depPath -notmatch '/' -and $depPath -notmatch '^\.\.') { continue }
      $parts = @($cur.Repo -split '/')
      foreach ($seg in ($depPath -split '/')) {
        if ($seg -eq '..') { if ($parts.Count) { $parts = @($parts | Select-Object -SkipLast 1) } }
        elseif ($seg -ne '.' -and $seg -ne '') { $parts += $seg }
      }
      $depRepo = $parts -join '/'
      $depLocal = Join-Path $root ($parts -join '\')
      if (-not (Test-Path (Join-Path $depLocal 'Cargo.toml'))) {
        if (-not (Get-UpstreamDir $depRepo $depLocal)) { return $null }
      }
      $todo += @{ Repo = $depRepo; Local = $depLocal }
    }
  }
  # #[path = ...] mod includes that reach outside the crate
  $scan = @(@{ Repo = 'tools/ssdiag'; Local = $dir })
  $scanned = @{}
  while ($scan.Count) {
    $cur = $scan[0]; $scan = @($scan | Select-Object -Skip 1)
    if ($scanned[$cur.Repo]) { continue }
    $scanned[$cur.Repo] = $true
    foreach ($rs in @(Get-ChildItem (Join-Path $cur.Local '*.rs') -ErrorAction SilentlyContinue)) {
      foreach ($m in [regex]::Matches((Get-Content $rs.FullName -Raw), '#\[\s*path\s*=\s*"([^"]+)"\s*\]')) {
        $inc = $m.Groups[1].Value -replace '\\', '/'
        $parts = @($cur.Repo -split '/')
        foreach ($seg in ($inc -split '/')) {
          if ($seg -eq '..') { if ($parts.Count) { $parts = @($parts | Select-Object -SkipLast 1) } }
          elseif ($seg -ne '.' -and $seg -ne '') { $parts += $seg }
        }
        $incRepo = $parts -join '/'
        $incLocal = Join-Path $root ($parts -join '\')
        if (-not (Get-UpstreamFile $incRepo $incLocal)) { return $null }
        $dirParts = @($parts | Select-Object -SkipLast 1)
        $incDirRepo = $dirParts -join '/'
        $incDirLocal = Join-Path $root ($dirParts -join '\')
        if (-not $scanned[$incDirRepo]) {
          $scan += @{ Repo = $incDirRepo; Local = $incDirLocal }
        }
      }
    }
  }
  # workspace root manifest: reswin inherits edition/license from it.
  # members/default-members are trimmed to what the mirror carries.
  $rootMan = Join-Path $root 'Cargo.toml'
  # always re-fetched: upstream can add workspace members or move them
  try {
      Invoke-WebRequest -Uri "https://raw.githubusercontent.com/$Repo/$SsdiagMainPin/Cargo.toml" -OutFile $rootMan -UseBasicParsing -Headers @{'User-Agent'='nv-uefi-unlocker-builder'}
    } catch {
      $script:SsdiagMainErr = "could not fetch the workspace root manifest: $($_.Exception.Message)"
      return $null
    }
    $mTxt = Get-Content $rootMan -Raw
    $mTxt = [regex]::Replace($mTxt, '(?m)^(members|default-members)\s*=\s*\[([^\]]*)\]', {
      param($mm)
      $keep = @()
      foreach ($q in [regex]::Matches($mm.Groups[2].Value, '"([^"]+)"')) {
        if (Test-Path (Join-Path $root ($q.Groups[1].Value -replace '/', '\'))) { $keep += ('"' + $q.Groups[1].Value + '"') }
      }
      $mm.Groups[1].Value + ' = [' + ($keep -join ', ') + ']'
    })
    Set-Content -Path $rootMan -Value $mTxt -NoNewline
  Write-Host ("pulling the ssdiag source from pinned upstream commit {0} and building it here -" -f $SsdiagMainPin.Substring(0, 10))
  Write-Host 'a few minutes the first time; cached afterwards.'
  # EAP=Continue locally: cargo prints progress (crates.io index, compiling)
  # on stderr; the script-wide Stop preference would turn the first line
  # into a terminating error. 2>&1 keeps it in $log for failure diagnostics.
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try {
    $log = (& cargo build --release --manifest-path (Join-Path $dir 'Cargo.toml') --locked 2>&1 | Out-String)
  } finally { $ErrorActionPreference = $prevEap }
  if ($LASTEXITCODE -ne 0) {
    $script:SsdiagMainErr = "cargo build failed:`n$log"
    if ($log -match 'link\.exe|linker .*not found|can not find link') {
      $script:SsdiagMainErr += "`nthe MSVC toolchain needs the Visual Studio C++ Build"
      $script:SsdiagMainErr += ' Tools (link.exe). Install with:'
      $script:SsdiagMainErr += '  winget install Microsoft.VisualStudio.2022.BuildTools --override "--quiet --wait --add Microsoft.VisualStudio.Workload.VCTools"'
    }
    return $null
  }
  foreach ($c in @(Get-ChildItem (Join-Path $rel '*.exe') -ErrorAction SilentlyContinue)) {
    if (Test-SsdiagFlag $c.FullName) {
      Set-Content -Path $pinFile -Value $SsdiagMainPin -NoNewline
      return $c.FullName
    }
  }
  $script:SsdiagMainErr = 'the built binary does not report --pascal-unlock (pinned source does not carry it?)'
  return $null
}

function Install-RustToolchain {
  # Installs rustup (winget, Rustlang.Rustup: rustup-init -y -q, stable
  # toolchain, user profile). The caller gated on a y/N and checked for
  # winget. Returns $true when cargo is available afterwards; refreshes
  # the session PATH. The MSVC linker is not pre-installed: current
  # stable rustc links without link.exe. If a build ever fails at the
  # link step, Resolve-PascalSsdiag offers the Build Tools reactively.
  Write-Host 'installing rustup with winget - a few minutes...'
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try {
    & winget install --id Rustlang.Rustup -e --source winget --silent --accept-package-agreements --accept-source-agreements | Out-Null
  } finally { $ErrorActionPreference = $prevEap }
  $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
  if (@($env:PATH -split ';') -notcontains $cargoBin) { $env:PATH = "$cargoBin;$env:PATH" }
  if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Write-Host 'winget finished but cargo is still not on PATH - open a new terminal'
    Write-Host 'and run the builder again, or pass -Ssdiag PATH.'
    return $false
  }
  Write-Host 'cargo is available now.'
  return $true
}

# Resolve the ssdiag to use for a Pascal unlock. If the binary lacks
# --pascal-unlock, offer to pull+build main; returns the exe to use or
# $null when declined or the pull failed (reason already shown).
function Resolve-PascalSsdiag($ss) {
  $script:SsdiagUnpinned = $false
  if (Test-SsdiagFlag $ss) { return $ss }
  Write-Host 'the ssdiag in use does not carry --pascal-unlock:'
  Write-Host "  $ss"
  Write-Host 'the flag is on upstream main only; no published prebuilt carries it.'
  if ([Console]::IsInputRedirected) {
    Write-Host 'non-interactive run: pass -Ssdiag PATH to a binary with --pascal-unlock.'
    return $null
  }
  if (Get-Command cargo -ErrorAction SilentlyContinue) {
    $ans = Read-Host 'pull the pinned upstream commit and build it here? y/N'
    if (-not ($ans -and $ans.Trim() -match '^(?i)y')) {
      Write-Host 'skipped; nothing was changed. Pass -Ssdiag PATH to retry with your own binary.'
      return $null
    }
  } else {
    # one yes covers the toolchain install and the pull+build
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
      Write-Host 'the pull-and-build needs the Rust toolchain (cargo); neither it nor'
      Write-Host 'winget is here. Install Rust from rustup.rs, or pass -Ssdiag PATH'
      Write-Host 'to a binary that carries --pascal-unlock.'
      return $null
    }
    $ans = Read-Host 'rust is not installed. Install it with winget (Rustlang.Rustup), then pull the pinned commit and build here? y/N'
    if (-not ($ans -and $ans.Trim() -match '^(?i)y')) {
      Write-Host 'skipped; nothing was changed. Pass -Ssdiag PATH to retry with your own binary.'
      return $null
    }
    if (-not (Install-RustToolchain)) { return $null }
  }
  $built = Get-MainSsdiag
  # reactive linker fix: current stable rustc links without link.exe, but
  # an older toolchain may fail at the link step; offer Build Tools then
  if (-not $built -and $script:SsdiagMainErr -match 'link\.exe|linker .*not found|can not find link') {
    Write-Host 'the build failed at the link step: this toolchain needs the MSVC'
    Write-Host 'linker (link.exe), which is missing.'
    $ans2 = Read-Host 'install the VS 2022 C++ Build Tools with winget? y/N'
    if ($ans2 -and $ans2.Trim() -match '^(?i)y') {
      Write-Host 'installing the Build Tools - multi-gigabyte, a few minutes or more...'
      $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
      try {
        & winget install --id Microsoft.VisualStudio.2022.BuildTools -e --source winget --silent --accept-package-agreements --accept-source-agreements --override '--quiet --wait --add Microsoft.VisualStudio.Workload.VCTools' | Out-Null
      } finally { $ErrorActionPreference = $prevEap }
      $built = Get-MainSsdiag
    }
  }
  if (-not $built) {
    Write-Host "pull/build failed: $script:SsdiagMainErr"
    return $null
  }
  Write-Host 'using a local build from upstream main source (unpinned, no checksum):'
  Write-Host "  $built"
  $script:SsdiagUnpinned = $true
  return $built
}

# enable-turing-unlock.ps1 (upstream tools/windows): sets the Windows GSP
# firmware switch (EnableGpuFirmware=1) that a Turing target needs, or the
# unlocked card TDR-loops (Code 43). Shipped on the stick (best effort).
# Pinned to the rc8 tag like the loader (file unchanged since rc7).
$TuringHelperPin = @{
  Name = 'enable-turing-unlock.ps1'
  Url  = "https://raw.githubusercontent.com/$Repo/$PinnedTag/tools/windows/enable-turing-unlock.ps1"
  Sha  = 'A8BDFBA172F6C899F203D6821C3184236029947B30B4D34DCB1FF813E8D6430E'
}

function Set-TuringGspMode {
  # Applies EnableGpuFirmware=1 to every NVIDIA Turing adapter on this pc
  # (the Code 43 fix; the same registry change the staged
  # enable-turing-unlock.ps1 makes). Needs admin. Turing device-id ranges
  # per that script: 0x1E02..0x1FFF (TU102-106 + TU116/117) and
  # 0x2182..0x21D1 (TU116/117 desktop+mobile). Returns @{ Seen; Changed },
  # or $null on failure (e.g. not elevated, registry not writable).
  $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
  try {
    $seen = 0; $changed = 0
    Get-ChildItem $class -ErrorAction Stop | ForEach-Object {
      $key = $_
      $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
      if (-not $props.MatchingDeviceId) { return }
      if ($props.MatchingDeviceId -notmatch '(?i)ven_10de&dev_([0-9a-f]{4})') { return }
      $dev = [Convert]::ToInt32($Matches[1], 16)
      if (!(($dev -ge 0x1E02 -and $dev -le 0x1FFF) -or ($dev -ge 0x2182 -and $dev -le 0x21D1))) { return }
      $seen++
      if ($props.EnableGpuFirmware -ne 1) {
        Set-ItemProperty -Path $key.PSPath -Name EnableGpuFirmware -Value 1 -Type DWord
        $changed++
      }
    }
    return @{ Seen = $seen; Changed = $changed }
  } catch {
    return $null
  }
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

# Best-effort fetch of a pinned tool: same cache dir + sha256 check as
# Get-Pinned, but ANY problem returns $null (with a warning naming
# $what) instead of exiting, so the optional step can skip without
# killing the build. Used for the ssdiag snapshot tool and the Turing
# GSP helper - both are "nice to have", unlike the mandatory pins above.
function Get-PinnedBestEffort($p, $dir, $what) {
  $dest = Join-Path $dir $p.Name
  try {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path $dest) -and ((Get-FileHash $dest -Algorithm SHA256).Hash -eq $p.Sha)) {
      Write-Host "cached   : $($p.Name)"
      return $dest
    }
    Write-Host "downloading: $($p.Name)"
    Invoke-WebRequest -Uri $p.Url -OutFile $dest -UseBasicParsing
    $h = (Get-FileHash $dest -Algorithm SHA256).Hash
    if ($h -ne $p.Sha) {
      Remove-Item $dest -Force
      Write-Host "WARNING: sha256 mismatch for $($p.Name) - $what" -ForegroundColor Yellow
      return $null
    }
    return $dest
  } catch {
    Write-Host "WARNING: could not obtain $($p.Name) ($($_.Exception.Message)) - $what" -ForegroundColor Yellow
    return $null
  }
}

# ---- payload variants (-PayloadVariant): experimental assets -----------------
# The release payload is the default for every build. 'six'/'doors59'/
# 'doors328' swap in assets from the v2.3.0-rc-ampere-diag diagnostic
# release (same repo, pinned tag), sha256-verified and cached like every
# other tool. 'aon42' is different: the rc8 42-write all-AON golden has
# no release asset - it is generated locally by the release's own asset
# tool (the same command and pin the maker uses) and sha-verified. The
# loader reads the fixed name v67-<family>-four-plm.bin, so variants are
# staged under that name; a rebuild without the flag restores the
# release payload.
# NOTE (since rc6): the old Ada 'feat-reconf' dual-gate payload and its
# \tx-ada-feat-only.txt marker are RETIRED upstream - the pinned rc8
# default Ada payload is already the six-write FEAT+XVE+RECONFIG golden
# that covers the #369 route, and rc6+ loaders no longer recognize the
# marker (staging the old dual-gate on a current stick risks failing the
# new POST-BOOT check), so the entry was removed. tu11x (GTX 16) has no
# experimental variants either - its release payload is the mainline
# four-gate golden.
$PayloadVariantBase = 'https://github.com/physicsdolphin/nv-uefi-unlocker/releases/download/v2.3.0-rc-ampere-diag'
$PayloadVariants = @{
  ga102 = @{
    'aon42' = @{
      # rc8 optional 42-write all-AON golden. Generated by the release's
      # own asset tool (maker line: generate-ga102 --golden aon-all) and
      # verified against the maker's own pin (136f4a1d...). Opens the
      # FEAT/XVE/XP3G/PTRIM/P2P/PMGR gates the ecc/rebar_cap/sriov arms
      # need. UNPROVEN on silicon until readback (rc8 release notes).
      Generate = @('generate-ga102', '--golden', 'aon-all')
      CacheName = 'v67-ga102-aon42.bin'
      Sha       = '136F4A1DC2E52AA314C1DDC99865258C540FAE9FDC9FAAF281DD2525B14E61AE'
      Fnv       = '0xeac06958'
      Marker    = ''
      Short     = '42-write all-AON golden - opens the ecc/rebar_cap/sriov gates (rc8)'
      Note      = 'rc8 42-write all-AON golden: required by the ecc/rebar_cap/sriov arms on GA10x; unproven on silicon until readback - confirm the loader readback lines before relying on the arms'
    }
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
  # Ada (ad102): no experimental variants - the rc8 default payload already
  # carries the #369 route (six-write FEAT+XVE+RECONFIG golden; the old
  # feat-reconf dual-gate + marker are retired upstream).
  ad102 = @{}
  # GTX 16 (tu11x): no experimental variants - the rc8 default is the
  # mainline four-gate golden (v67-tu11x-four-plm.bin).
  tu11x = @{}
}
# Display order for the build prompt (hashtables are unordered)
$PayloadVariantOrder = @{
  ga102 = @('aon42', 'six', 'doors59')
  tu10x = @('doors328')
  ad102 = @()
  tu11x = @()
}

function New-VariantSpec($key, $vname, $spec) {
  # The single place a variant-table entry is stamped for use: the loader
  # reads the fixed name v67-<family>-four-plm.bin, so the stick name is
  # derived here and never repeated at call sites. (Both the flag path
  # and the interactive ask go through this.)
  $spec['Key'] = $key
  $spec['Name'] = $vname
  $spec['StickName'] = "v67-$key-four-plm.bin"
  return $spec
}

function Get-PayloadVariantKey($famRaw) {
  # Family alias -> variant-table key ('ga102'/'tu10x'/'tu11x'/'ad102');
  # $null when the family does not map (e.g. 'all', or 'localhost' before
  # the stick json resolved). Shared by the -PayloadVariant flag path and
  # the build prompt. Upstream routes four families (docs/compatibility.md):
  #   tu10x = RTX 20     TU102/104/106, TITAN/Quadro RTX, CMP 40/50HX
  #   tu11x = GTX 16     TU116/117, CMP 30HX (mainline since v2.3.0-rc6)
  #   ga102 = RTX 30     GA102/104/106 (family asset label - not GA102-only)
  #   ad102 = RTX 40     AD102/103/104/106/107 (same: family label)
  # One payload serves every die of a family - the loader reads the real
  # die id (PMC_BOOT_0) at boot and adapts; the family names are
  # upstream's asset labels, not per-die restrictions.
  switch -Regex (([string]$famRaw).ToLower()) {
    '^(ga102|ga10x|ampere|30)$'  { return 'ga102' }
    '^(tu10x|turing|20)$'        { return 'tu10x' }
    '^(tu11x|gtx16|16)$'         { return 'tu11x' }
    '^(ad102|ad10x|ada|40)$'     { return 'ad102' }
  }
  return $null
}

function Get-PayloadVariantSpec($famRaw, $variant) {
  # Normalizes a family alias to a variant-table key and checks the
  # variant name. Returns the spec hashtable (with Key + Name + StickName
  # added), or $null when no variant is asked for. Fails clearly on
  # unmappable families ('all', 'localhost' before the maker resolved) or
  # on a variant that is not valid for the resolved family.
  if (-not $variant) { return $null }
  $key = Get-PayloadVariantKey $famRaw
  if (-not $key) {
    Fail "-PayloadVariant: family '$famRaw' does not map to a payload variant - pass -Family ga102 / tu10x / tu11x / ad102 (or the aliases 30 / 20 / 16 / 40), or -Family localhost once the stick json is resolved"
  }
  $tbl = $PayloadVariants[$key]
  if ($tbl.Count -eq 0) {
    Fail "-PayloadVariant: $key has no experimental payload variants upstream - the release payload is the only option (omit the flag)"
  }
  $vname = $variant.ToLower()
  if (-not $tbl.ContainsKey($vname)) {
    Fail "-PayloadVariant '$variant' does not exist for $key. Valid: $($tbl.Keys -join ', ') (or omit it for the default release payload)"
  }
  return New-VariantSpec $key $vname $tbl[$vname]
}

function Invoke-PayloadVariantAsk($famRaw) {
  # The plain-build offer (step 3.5): a numbered list of this family's
  # variants; Enter (or unparsable input) keeps the release payload - the
  # same forgiving style as the TPC pick. All display goes through
  # Write-Host, so the return value is the spec hashtable (or $null)
  # ONLY. Console runs only; the caller gates on that. Unmappable
  # families ('all', unresolved 'localhost') get a one-line note and no
  # offer. 0 = no TPC payload (release default) on every family. Ampere
  # (ga102): an extra note marks the variants diagnostic (TPC recovery
  # is fused off in tested samples).
  $key = Get-PayloadVariantKey $famRaw
  if (-not $key) {
    Write-Host "no payload options for family '$famRaw' - keeping the release payload"
    return $null
  }
  $order = $PayloadVariantOrder[$key]
  if ($order.Count -eq 0) {
    Write-Host "no experimental payload variants for $key - the release payload is the only option"
    return $null
  }
  Write-Host ''
  if ($key -eq 'ga102') {
    Write-Host 'Ampere note: six/doors59 are diagnostic (TPC recovery is fused off'
    Write-Host 'in tested GA10x samples, issue #404). aon42 is the rc8 42-write'
    Write-Host 'all-AON golden; the ecc/rebar_cap/sriov keys need it. Answer 0 or'
    Write-Host 'Enter to keep the release payload (base unlock, no variant).'
  }
  Write-Host "$key payload options (detected family; Enter = keep the release default):"
  for ($i = 0; $i -lt $order.Count; $i++) {
    Write-Host ("  {0}) {1,-12} - {2}" -f ($i + 1), $order[$i], $PayloadVariants[$key][$order[$i]].Short)
  }
  $ans = $null
  $prompt = 'Pick: number = stage that variant, 0 or Enter = no TPC payload (release default)'

  try { $ans = Read-Host $prompt } catch { $ans = $null }
  if (-not $ans -or -not $ans.Trim()) { return $null }
  $ans = $ans.Trim().ToLower()
  if ($ans -eq '0') { return $null }
  if ($ans -match '^([0-9]+)$') {
    $n = [int]$ans
    if ($n -ge 1 -and $n -le $order.Count) {
      $vname = $order[$n - 1]
      return New-VariantSpec $key $vname $PayloadVariants[$key][$vname]
    }
  }
  Write-Host "ignoring '$ans' - keeping the release default payload" -ForegroundColor Yellow
  return $null
}

function Write-StagedPayload($pvSpec) {
  # Obtains (download or generate) and stages one payload variant under
  # the loader's fixed name. Called by step 3.5 and by the rc8 feature
  # ask below (the ecc/rebar_cap/sriov arms auto-stage the aon42 golden
  # when the default payload is still in place).
  if ($pvSpec.Generate) {
    # Generated locally by the release's own asset tool - the same
    # command and expected hash the maker verifies. Deterministic output.
    $assetsExe = Join-Path $Work 'rel\assets-x86_64-windows.exe'
    if (-not (Test-Path $assetsExe)) { Fail "release zip did not contain assets-x86_64-windows.exe - cannot generate $($pvSpec.Name)" }
    $dlDir = Join-Path $Work 'dl'
    New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
    $pvLocal = Join-Path $dlDir $pvSpec.CacheName
    & $assetsExe @($pvSpec.Generate + @($pvLocal))
    if (-not (Test-Path $pvLocal)) { Fail "asset tool did not produce $pvLocal" }
  } else {
    $pvLocal = Get-Pinned @{ Name = $pvSpec.CacheName; Url = $pvSpec.Url; Sha = $pvSpec.Sha } (Join-Path $Work 'dl')
    if (-not $pvLocal) { Fail "could not obtain payload variant $($pvSpec.Name)" }
  }
  $pvTarget = Join-Path $Root $pvSpec.StickName
  if (-not (Test-Path $pvTarget)) { Fail "maker did not place $pvTarget - family/variant mismatch" }
  Copy-Item $pvLocal $pvTarget -Force
  $pvHash = (Get-FileHash $pvTarget -Algorithm SHA256).Hash
  if ($pvHash -ne $pvSpec.Sha) { Fail "staged payload sha256 mismatch: $pvHash" }
  "staged         : $($pvSpec.StickName)  sha256 $($pvHash.Substring(0, 16))..."
  "variant        : $($pvSpec.Note)"
  if ($pvSpec.Fnv) { "boot warning     : expect 'PROVENANCE MISMATCH fnv1a32=$($pvSpec.Fnv)' - expected, the loader continues" }
  else { 'boot warning     : expect a PROVENANCE MISMATCH warning (custom payload) - the loader continues' }
  'note           : rebuilding without a variant restores the release payload.'
}

# ---- rc8 INI-only feature keys ------------------------------------------------
# rc8 added these keys (all INI-only via \tx.ini, default OFF). The
# upstream tool asks about NONE of them - verified: the rc8 maker's
# Read-Host prompts cover layout/marker/distro only. The builder offers
# them in step 4 (console runs); scripted runs use -TxKey. Every value
# is validated before it is written: the loader refuses boot on a
# malformed value (INI-REFUSED, zero writes).
# Family availability (upstream docs/tx-ini.en.md + docs/rebar-routes.md):
#   rebar_route/rebar_realloc/acpi_widen/msix - all loader families
#   devid_swap          - Turing only (GA10x/Ada refuse with zero writes)
#   ecc                 - GA10x (aon42 golden) + Ada (default payload); Turing ignores it
#   rebar_cap/sriov     - GA10x only (aon42 golden); Ada deferred, Turing has no PLM
$Rc8FeatureSets = @{
  tu10x = @('rebar_route', 'rebar_realloc', 'acpi_widen', 'msix', 'devid_swap')
  tu11x = @('rebar_route', 'rebar_realloc', 'acpi_widen', 'msix', 'devid_swap')
  ga102 = @('rebar_route', 'rebar_realloc', 'acpi_widen', 'msix', 'ecc', 'rebar_cap', 'sriov')
  ad102 = @('rebar_route', 'rebar_realloc', 'acpi_widen', 'msix', 'ecc')
}
$Rc8FeatureInfo = @{
  rebar_route   = 'auto route: per-family candidates with readback-verified fallback'
  rebar_realloc = 'auto BAR1 placement ladder, sibling reclaim when needed'
  acpi_widen    = 'Stage C ACPI _CRS widening for active ReBAR (Z170-A + TU106 verified)'
  msix          = 'expose the MSI-X capability after FLR'
  devid_swap    = 'auto device-ID swap: CMP 40HX/30HX/50HX only (retail cards need an explicit target via -TxKey)'
  ecc           = 'ECC override, sram mode (full mode costs 1/16 VRAM: -TxKey ecc=full)'
  rebar_cap     = 'post-FLR BAR1 capability expansion'
  sriov         = 'expose the SR-IOV capability'
}

function Test-Rc8RebarCap($v) {
  # Valid rebar_cap forms (docs/tx-ini.en.md): off/false/0, selector
  # 1..15, or a power-of-two size 128MB..2048GB. Anything else =
  # INI-REFUSED at boot, so validate before writing.
  if ($v -match '^(?i)(off|false|0)$') { return $true }
  if ($v -match '^([1-9]|1[0-5])$') { return $true }
  if ($v -match '^(\d+)(?i:(MB|GB))$') {
    $n = [long]$Matches[1]
    if ($Matches[2] -ieq 'GB') { $n = $n * 1024 }
    if ($n -lt 128 -or $n -gt 2097152) { return $false }
    return (($n -band ($n - 1)) -eq 0)
  }
  return $false
}

function Invoke-Rc8FeatureAsk($famKey, $existingKeys) {
  # y/N per feature key; Enter/N = skip. rebar_cap takes a value (or
  # Enter to skip). Keys already set via -TxKey are skipped (a duplicate
  # key = INI-REFUSED at boot). Returns @{ Lines; Armed }. Console runs
  # only; the caller gates on [Console]::IsInputRedirected.
  $lines = @(); $armed = @()
  Write-Host ''
  Write-Host "rc8 feature keys for $famKey (all default OFF; Enter or N skips):"
  foreach ($feat in $Rc8FeatureSets[$famKey]) {
    if ($existingKeys -contains $feat) {
      Write-Host "  $feat - already set via -TxKey, skipped"
      continue
    }
    if ($feat -eq 'rebar_cap') {
      try { $ans = Read-Host "  rebar_cap - $($Rc8FeatureInfo[$feat]); size (e.g. 256GB) or selector 1-15, Enter = skip" } catch { $ans = $null }
      # 'n'/'no' = skip (same as Enter); only a value is validated.
      if ($ans -and $ans.Trim() -and $ans.Trim() -notmatch '^(?i)n') {
        $v = $ans.Trim()
        if (Test-Rc8RebarCap $v) { $lines += "rebar_cap = $v"; $armed += 'rebar_cap' }
        else { Write-Host "    invalid rebar_cap value '$v' - skipped (valid: off, 1-15, or a power-of-two size 128MB-2048GB)" }
      }
      continue
    }
    $line = switch ($feat) {
      'rebar_route'   { 'rebar_route = auto' }
      'rebar_realloc' { 'rebar_realloc = auto' }
      'acpi_widen'    { 'acpi_widen = auto' }
      'msix'          { 'msix = true' }
      'devid_swap'    { 'devid_swap = auto' }
      'ecc'           { 'ecc = sram' }
      'sriov'         { 'sriov = true' }
    }
    try { $ans = Read-Host "  $feat - $($Rc8FeatureInfo[$feat])? y/N" } catch { $ans = $null }
    if ($ans -and $ans.Trim() -match '^(?i)y') { $lines += $line; $armed += $feat }
  }
  return @{ Lines = $lines; Armed = $armed }
}

# ---- auto-run marker (\i_know_what_i_am_doing.txt) ----------------------------
# The loader's auto-run toggle: an empty stick-root file read at boot.
# Present -> the GPU transaction auto-runs after a 5s countdown (any key
# aborts). Absent -> the loader waits up to 30s for Space/Enter. It does
# not change the MOK hash (not part of any enrollment). The maker script
# asks about this at build time; -AutoRun writes the marker directly.
function Set-AutoRunMarker($root) {
  [System.IO.File]::WriteAllText((Join-Path $root 'i_know_what_i_am_doing.txt'), '', (New-Object System.Text.UTF8Encoding($false)))
  'auto-run         : \i_know_what_i_am_doing.txt written - loader auto-runs at'
  '                   every boot (5s countdown, any key aborts). Remove: delete'
  '                   that file from the stick.'
}

# ---- -PascalStartup: install the logon unlock so the Pascal TPC unlock is
# ---- automatic (mirror of -AdaOvrStartup; the state is volatile and a cold
# ---- boot restores stock, so it replays at every logon).
if ($PascalStartup) {
  $famP = Get-ResolvedFamily
  if (-not (Test-PascalFamily $famP)) {
    Fail "-PascalStartup is for Pascal families only (resolved family: $famP) - pass -Family gp102 / gp104 / gp106 / pascal explicitly."
  }
  $ssP = $Ssdiag; $ssFromPinP = $false
  if (-not $ssP) {
    $ssP = Get-PinnedBestEffort $SsdiagPin (Join-Path $Work 'dl') 'the Pascal unlock needs ssdiag'
    $ssFromPinP = $true
  }
  if (-not $ssP) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  $ssP0 = $ssP
  $ssP = Resolve-PascalSsdiag $ssP
  if (-not $ssP) { return }
  if ($ssP -ne $ssP0) { $ssFromPinP = $false }
  if (-not (Test-Admin)) {
    'not elevated - relaunching in an elevated window; accept the UAC prompt and'
    'watch that window for the install result...'
    Start-Process powershell -Verb RunAs -ArgumentList (New-SelfArgs @('-PascalStartup', '-Family', $famP, '-Ssdiag', "`"$ssP`""))
    return
  }
  $inst = Join-Path $env:ProgramData 'NV-Unlock'
  New-Item -ItemType Directory -Path $inst -Force | Out-Null
  $ssDst = Join-Path $inst 'ssdiag.exe'
  Copy-Item $ssP $ssDst -Force
  if ($ssFromPinP -and (Get-FileHash $ssDst -Algorithm SHA256).Hash -ne $SsdiagPin.Sha) { Fail 'the ssdiag copy failed its sha256 re-check' }
  $bat = Join-Path $inst 'pascal-unlock.bat'
  Write-PascalOvrBat $bat
  try {
    $act = New-ScheduledTaskAction -Execute $bat
    $trg = New-ScheduledTaskTrigger -AtLogOn
    $prn = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -RunLevel Highest
    Register-ScheduledTask -TaskName 'NV-Unlock PascalOvr' -Action $act -Trigger $trg -Principal $prn -Force | Out-Null
  } catch {
    Fail "could not register the logon task (is the Scheduler module available?): $($_.Exception.Message)"
  }
  $startupDir = [Environment]::GetFolderPath('Startup')
  if (-not $startupDir) { Fail 'could not resolve the user Startup folder' }
  $startupBat = Join-Path $startupDir 'NV-Unlock PascalOvr.bat'
  Write-PascalStartupBat $startupBat $inst
  "installed    : $ssDst"
  "bat          : $bat"
  'task         : NV-Unlock PascalOvr (SYSTEM, at logon, highest - no UAC prompt)'
  "startup bat  : $startupBat"
  "log          : $(Join-Path $inst 'pascal-unlock.log')"
  ''
  'running the unlock once now (volatile: it replays at every logon):'
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & $ssP --pascal-unlock 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  finally { $ErrorActionPreference = $prevEap }
  "ssdiag exit code: $LASTEXITCODE"
  if ($script:SsdiagUnpinned) {
    'note: this ssdiag is a local build from upstream main source'
    '      (unpinned, no checksum).'
  }
  ''
  'To remove (all three pieces):'
  '  1. schtasks /Delete /TN "NV-Unlock PascalOvr" /F'
  "  2. delete the folder $inst"
  "  3. delete the startup entry $startupBat"
  if (-not [Console]::IsInputRedirected) { Read-Host 'press Enter to close' | Out-Null }
  return
}

# ---- Pascal auto-route: no stick; run the in-OS unlock, then exit --------------
# On a Pascal target the builder does not build: the stick loader does
# nothing on Pascal (no payload family, no FEAT clamp, no ReBAR). It says
# so, runs ssdiag --pascal-unlock with the sha-pinned ssdiag, and offers
# the logon startup script (the same pattern as the Ada logon race - both
# create a startup script that applies the TPC unlock at every logon).
# Explicit mode flags (-TpcMapOnly / -AdaOvr* / -PascalStartup / -Check)
# keep their normal meaning.
if (-not ($TpcMapOnly -or $AdaOvr -or $AdaOvrStartup -or $PascalStartup -or $Check) -and (Get-PascalRouteVerdict)) {
  $idsP = @(Get-AdaDevId)
  "Pascal target detected (NVIDIA device id(s): $($idsP -join ', '))."
  'A USB boot stick is NOT needed for Pascal. The TPC unlock is an in-OS'
  'step (ssdiag --pascal-unlock). There is no Pascal payload family, and'
  'the stick loader does nothing on Pascal. The builder stops here.'
  $ssR = $Ssdiag
  if (-not $ssR) { $ssR = Get-PinnedBestEffort $SsdiagPin (Join-Path $Work 'dl') 'the Pascal unlock needs ssdiag' }
  if (-not $ssR) {
    'no ssdiag available (pinned download failed). Pass -Ssdiag PATH (a build'
    'from upstream main carries --pascal-unlock) and run again.'
    return
  }
  $ssR = Resolve-PascalSsdiag $ssR
  if (-not $ssR) { return }
  if (-not (Test-Admin)) {
    'note: ssdiag needs admin. If the unlock below fails with an access'
    'error, re-run this builder from an elevated PowerShell.'
  }
  'running the unlock: ssdiag --pascal-unlock'
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & $ssR --pascal-unlock 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  finally { $ErrorActionPreference = $prevEap }
  "ssdiag exit code: $LASTEXITCODE"
  if ($LASTEXITCODE -eq 0) {
    'the unlock is applied. The state is volatile: a cold boot or power-off'
    'restores stock.'
  } else {
    'the unlock did not apply. Read the ssdiag output above. Known causes:'
    '  - the device id is outside the upstream allowlist (GP102 1b06,'
    '    GP104 1b81, GP106 1c02).'
    '  - a previous attempt in the same session: power the PC off fully'
    '    before retrying.'
  }
  if (-not [Console]::IsInputRedirected) {
    Write-Host ''
    $ansP = $null
    try { $ansP = Read-Host 'Install a startup script so the TPC unlock applies at every logon (like the Ada logon race)? y/N' } catch { $ansP = $null }
    if ($ansP -and $ansP.Trim() -match '^(?i)y') {
      $famArgP = 'pascal'
      if ($Family.ToLower() -ne 'localhost') { $famArgP = $Family }
      'installing - relaunching elevated (one UAC)...'
      $saP = @('-PascalStartup', '-Family', $famArgP)
      if ($ssR) { $saP += @('-Ssdiag', "`"$ssR`"") }
      Start-Process powershell -Verb RunAs -ArgumentList (New-SelfArgs $saP)
      'watch the elevated window for the install result.'
    }
  }
  'the state is volatile: replay after every cold boot (or install the'
  'startup script above). See README "Pascal TPC route".'
  return
}

# ---- -TuringGsp: apply the Turing GSP firmware switch, then exit --------------
# The Code 43 fix (EnableGpuFirmware=1) needs admin. The main build
# launches this as a hidden elevated copy (one UAC, same pattern as the
# 6.6 TPC map snapshot): it applies the switch, writes its result to
# \gsp-result.txt for the waiting parent, and exits by itself. Can also
# be run directly: build-stick.ps1 -TuringGsp.
if ($TuringGsp) {
  $gsp = Set-TuringGspMode
  $resLines = @()
  if ($null -eq $gsp) {
    $resLines += 'ERROR: could not apply EnableGpuFirmware=1 (registry write failed - run from an elevated prompt)'
  } elseif ($gsp.Seen -eq 0) {
    $resLines += 'no Turing adapter under the display class - nothing to apply'
  } elseif ($gsp.Changed -gt 0) {
    $resLines += "EnableGpuFirmware=1 set for $($gsp.Changed) Turing adapter(s) - RESTART to apply"
  } else {
    $resLines += 'EnableGpuFirmware=1 already set - no change'
  }
  try {
    # The child short-circuits before step 0, so $Work may not exist yet.
    New-Item -ItemType Directory -Force -Path $Work -ErrorAction SilentlyContinue | Out-Null
    [System.IO.File]::WriteAllLines((Join-Path $Work 'gsp-result.txt'), $resLines)
  } catch { }
  $resLines | ForEach-Object { Write-Host $_ }
  return
}

# ---- -TpcMapOnly: run just the ssdiag TPC/GPC snapshot, then exit -------------
# This is what the elevated window launched from step 6.6 re-runs; it can
# also be called directly: build-stick.ps1 -TpcMapOnly [-Ssdiag PATH] [-Root X:\]
if ($TpcMapOnly) {
  $ss = $Ssdiag
  if (-not $ss) { $ss = Get-PinnedBestEffort $SsdiagPin (Join-Path $Work 'dl') 'TPC map snapshot skipped' }
  if (-not $ss) { Fail 'no ssdiag available (pinned download failed; pass -Ssdiag PATH to override)' }
  Save-TpcMap $ss $Root
  return
}

# ---- -AdaOvr: Ada in-OS TPC override shortcut --------------------------------
# Runs the documented in-OS step - ssdiag --ovr-race --sync-wpr --select
# <devid> - without a full build. This cannot be folded into the build
# itself: the builder runs BEFORE the stick boot, and the race needs the
# RECONFIG-open state the loader applies at boot. Flow: build the stick,
# boot it into Windows, then run this once per boot. Relaunches elevated
# when needed (one UAC prompt).
if ($AdaOvr) {
  # Family gate + ssdiag + single-GPU device id: Resolve-AdaRaceContext
  # (shared with -AdaOvrStartup below).
  $ctx = Resolve-AdaRaceContext 'AdaOvr' 'run ssdiag manually'
  $famOvr = $ctx.Family; $ssOvr = $ctx.Ssdiag; $devid = $ctx.DeviceId
  "Ada in-OS TPC override : ssdiag --ovr-race --sync-wpr --select $devid"
  'the override is volatile GPU state and must run AFTER booting the stick into'
  'Windows (the loader has to apply the RECONFIG-open state first).'
  if (-not (Test-Admin)) {
    'not elevated - relaunching in an elevated window; accept the UAC prompt and'
    'watch that window for the race result...'
    Start-Process powershell -Verb RunAs -ArgumentList (New-SelfArgs @('-AdaOvr', '-Family', $famOvr, '-Ssdiag', "`"$ssOvr`""))
    return
  }
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & $ssOvr --ovr-race --sync-wpr --select $devid 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  finally { $ErrorActionPreference = $prevEap }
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
  # Family gate + ssdiag + single-GPU device id: Resolve-AdaRaceContext
  # (shared with -AdaOvr above).
  $ctx = Resolve-AdaRaceContext 'AdaOvrStartup' 'install manually'
  $famS = $ctx.Family; $ssS = $ctx.Ssdiag; $devidS = $ctx.DeviceId
  if (-not (Test-Admin)) {
    'not elevated - relaunching in an elevated window; accept the UAC prompt and'
    'watch that window for the install result...'
    Start-Process powershell -Verb RunAs -ArgumentList (New-SelfArgs @('-AdaOvrStartup', '-Family', $famS, '-Ssdiag', "`"$ssS`""))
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
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & $ssS --ovr-race --sync-wpr --select $devidS 2>&1 | ForEach-Object { Write-Host "$_" } }
  catch { Write-Host "ssdiag error: $($_.Exception.Message)" -ForegroundColor Yellow }
  finally { $ErrorActionPreference = $prevEap }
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
# Hard gate: the build target must be a FAT32 USB stick - UEFI firmware
# only boots FAT32, so anything else produces an unbootable stick.
$stick = Get-StickVerdict $Root
$fmtCmd = "format $($stick.Drive): /FS: FAT32 /Q"
switch ($stick.Verdict) {
  'nodrive' {
    Fail ("-Root must be a drive letter (e.g. E:\) - got '$Root'. Copy this file" +
          ' onto the FAT32 USB stick and run it from there, or pass -Root E:\')
  }
  'novol' {
    Fail "drive '$($stick.Drive):' for -Root '$Root' is not a volume Windows can see - plug the stick in and re-run."
  }
  'unformatted' {
    Fail ("$Root is unformatted - UEFI firmware only boots FAT32. Format the stick" +
          " (this ERASES everything on it):`n  $fmtCmd`nThen re-run this builder." +
          ' (The command works on sticks over 32 GB, where File Explorer will not offer FAT32.)')
  }
  'notfat' {
    Fail ("$Root is $($stick.Fs), not FAT32 - UEFI firmware only boots FAT32." +
          " Format the stick (this ERASES everything on it):`n  $fmtCmd`nThen re-run this builder." +
          ' (The command works on sticks over 32 GB, where File Explorer will not offer FAT32.)')
  }
  'notusb' {
    Fail "-Root '$Root' is not on a USB drive (bus: $($stick.BusType)) - UEFI boots the boot stick over USB. Point -Root at the USB stick and re-run."
  }
  'usbunknown' {
    Write-Host "WARNING: cannot confirm $Root is a USB drive (disk check needs admin) - assuming it is" -ForegroundColor Yellow
  }
}
# Volume-root check, only once the verdict says this plausibly IS the
# stick: firmware only boots \EFI\ at the volume root, so a subfolder
# target (e.g. an explicit -Root E:\some\folder\) would build an
# unbootable stick in secret. (After the switch so a plain non-stick
# folder still gets the accurate notfat/notusb message instead.)
if (@('ok', 'usbunknown') -contains $stick.Verdict -and $Root -notmatch '^[A-Za-z]:\\?$') {
  Fail "-Root '$Root' is a subfolder, not a volume root - UEFI firmware only boots \EFI\ from a drive root. Pass the drive root (e.g. E:\) instead."
}
if (-not (Get-Command tar -ErrorAction SilentlyContinue)) {
  Fail 'tar.exe not found. Windows 10 1803+ ships it; without it the shim deb cannot be unpacked.'
}
if ($TpcUnlock -and $Family.ToLower() -like 'ad*') {
  # Warn, do not Fail: the stick is still needed on Ada (base unlock + the
  # RECONFIG-open state the in-OS TPC route rides on); the end-of-build
  # note carries the full recipe.
  Write-Host "WARNING: $AdaTpcMsg" -ForegroundColor Yellow
}
foreach ($d in @($Work, (Join-Path $Work 'dl'), (Join-Path $Work 'rel'), (Join-Path $Work 'shim'), (Join-Path $Work 'out'))) {
  New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# ---- 0.5 version check / channel resolution ----------------------------------
Step "0.5 version check"
$stable = $null; $pre = $null; $releases = $null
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
  # Pinned/explicit tags resolve by direct lookup: the build must not
  # depend on the tag still being among the 20 newest releases (or on the
  # listing call).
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
$pePin = $peSbatPin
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
$certSrc = Get-Pinned $certMakerPin (Join-Path $Work 'dl')
$debPath = Get-Pinned $shimDebPin (Join-Path $Work 'dl')

# ---- 2. extract --------------------------------------------------------------
Step "2/6  extract release zip + shim deb"
Expand-Archive -LiteralPath $zipPath -DestinationPath (Join-Path $Work 'rel') -Force
$maker = Join-Path $Work 'rel\make-usbroot.ps1'
if (-not (Test-Path $maker)) { Fail "release zip did not contain make-usbroot.ps1" }
# Upstream guard (PS 5.1 root-path quirk): on some systems New-Item
# -ItemType Directory rejects bare drive roots ("E:\" AND "E:" both ->
# "The path is not of a legal form"), which kills the maker's pre-create
# of $Out (upstream issue #195 trimmed the backslash but New-Item on the
# bare root can still fail). Patch that one line in the extracted copy to
# skip directories that already exist. Applied after the sha256 gate;
# re-applied on every run (extract is -Force). BOM-preserving UTF-8 rewrite.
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
# Only the shim members matter; other members (apport hooks etc.) can upset bsdtar.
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
# Status is informational, NOT a gate: the shim carries a UEFI
# driver-publisher cert that Windows does not anchor for Authenticode, so
# Get-AuthenticodeSignature typically returns UnknownError even on a
# pristine MS-signed shim (verified on a known-good build). The sha256
# pin on the deb + the subject match are the gates.
"shim signer : $subj  (status $($sig.Status))"
"shim sha256 : $((Get-FileHash $shimLatest -Algorithm SHA256).Hash)"

# ---- 3. build stick root (interactive menu: Enter = safe defaults) -----------
Step "3/6  make-usbroot (loader + $Family assets -> $Root)"
& $maker -Family $Family -Out $Root -NoInstallPrompt -Work (Join-Path $Work 'inputs')
$loader = Join-Path $Root 'EFI\BOOT\BOOTX64.EFI'
if (-not (Test-Path $loader)) { Fail "maker did not produce $loader" }

# ---- Turing GSP-mode helper: ship it on the stick (best effort) ----------------
# A Turing target needs Windows GSP firmware mode (EnableGpuFirmware=1), or
# the unlocked card TDR-loops (Code 43). enable-turing-unlock.ps1 (upstream,
# sha-pinned) sets that switch. Stage it on the stick so any Turing target has
# it. Best effort: a failed fetch warns and skips - it never blocks the build.
$turingHelper = Get-PinnedBestEffort $TuringHelperPin (Join-Path $Work 'dl') 'Turing helper not staged'
if ($turingHelper) {
  Copy-Item $turingHelper (Join-Path $Root 'enable-turing-unlock.ps1') -Force
  "staged         : enable-turing-unlock.ps1 (other Turing machines: run it elevated, then RESTART)"
}
# Turing GSP firmware mode (Code 43 fix): the Windows Turing driver only
# accepts the pre-OS unlock in GSP firmware mode (EnableGpuFirmware=1), or
# the unlocked card TDR-loops and shows Code 43. The build runs on the
# target pc, so apply the switch here. The registry write needs admin:
# already elevated -> apply right here; not elevated -> launch a hidden
# elevated copy with -TuringGsp (one UAC, same pattern as the 6.6 TPC map
# snapshot), wait for its result file and print it here. The stick also
# carries enable-turing-unlock.ps1 for other machines; its -Remove
# reverts the setting.
$famGsp = Get-ResolvedFamily
if ($famGsp -like 'tu*') {
  if (Test-Admin) {
    $gsp = Set-TuringGspMode
    if ($null -eq $gsp) {
      Write-Host 'WARNING: could not apply EnableGpuFirmware=1 (registry write failed) - run the' -ForegroundColor Yellow
      Write-Host '         stick''s enable-turing-unlock.ps1 elevated, then RESTART.' -ForegroundColor Yellow
    } elseif ($gsp.Seen -eq 0) {
      'gsp mode       : no Turing adapter under the display class - nothing to apply'
    } elseif ($gsp.Changed -gt 0) {
      "gsp mode       : EnableGpuFirmware=1 set for $($gsp.Changed) Turing adapter(s) - RESTART to apply"
    } else {
      'gsp mode       : EnableGpuFirmware=1 already set - no change'
    }
  } elseif (-not $PSCommandPath) {
    Write-Host 'WARNING: cannot relaunch elevated (script path unknown) - run from an elevated prompt: powershell -File build-stick.ps1 -TuringGsp (or the stick''s enable-turing-unlock.ps1), then RESTART.' -ForegroundColor Yellow
  } else {
    try {
      # Hidden elevated child (no lingering window), result via a FRESH
      # write of \gsp-result.txt in the work dir (a stale file from an
      # earlier run must not satisfy the wait). A trailing backslash
      # before a closing quote would escape it, so double it.
      $workQ = $Work
      if ($workQ.EndsWith('\')) { $workQ += '\' }
      $gspFile = Join-Path $Work 'gsp-result.txt'
      $t0 = Get-Date
      $gspArgs = New-SelfArgs @('-TuringGsp', '-Work', "`"$workQ`"")
      Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList $gspArgs
      'gsp mode       : elevated apply launched (accept the UAC prompt) - waiting...'
      $res = $null
      for ($w = 0; $w -lt 60; $w++) {
        Start-Sleep -Seconds 1
        if ((Test-Path $gspFile) -and ((Get-Item $gspFile).LastWriteTime -ge $t0)) { $res = $gspFile; break }
      }
      if ($res) {
        foreach ($gl in @(Get-Content $res)) { "gsp mode       : $gl" }
      } else {
        Write-Host 'WARNING: no result from the elevated GSP apply within 60s - run from an elevated prompt: powershell -File build-stick.ps1 -TuringGsp, then RESTART.' -ForegroundColor Yellow
      }
    } catch {
      Write-Host 'WARNING: elevation was declined - run the stick''s enable-turing-unlock.ps1 elevated, then RESTART (or: powershell -File build-stick.ps1 -TuringGsp from an elevated prompt).' -ForegroundColor Yellow
    }
  }
}

# ---- 3.5 payload variant: -PayloadVariant flag, or a plain-build prompt --------
# Runs AFTER the maker (which re-stages the release payload every build)
# and before tx.ini/Route B, so the variant always wins. Staged under the
# loader's fixed payload name; rebuilding without choosing one restores
# the release payload. -PayloadVariant skips the prompt; console runs get
# the prompt, scripted runs (redirected stdin) stay silent and keep the
# default.
$pvFam = Get-ResolvedFamily
$pvSpec = $null
if ($PayloadVariant) {
  $pvSpec = Get-PayloadVariantSpec $pvFam $PayloadVariant
} elseif (-not [Console]::IsInputRedirected) {
  $pvSpec = Invoke-PayloadVariantAsk $pvFam
}
if ($pvSpec) {
  Step "3.5/6 payload variant: $($pvSpec.Name) ($($pvSpec.Key))"
  Write-StagedPayload $pvSpec
}

# ---- 4. optional TPC/GPC unlock (tx.ini; AFTER the maker, which clears it) ---
Step "4/6  TPC/GPC unlock config"
# Family sanity: the loader carries payloads for tu*/ga*/ad* only. A
# stick build on another die (e.g. Pascal gp10x) completes, but the
# loader does nothing on it - say so here instead of at boot.
$famChk = Get-ResolvedFamily
if ($famChk -and $famChk -ne 'localhost' -and $famChk -notmatch '^(tu|ga|ad)') {
  Write-Host "WARNING: resolved family '$famChk' has no loader payload - the stick unlock does not apply to this GPU." -ForegroundColor Yellow
  Write-Host '         Pascal TPC unlock is an in-OS route (upstream ssdiag --pascal-unlock, main branch;' -ForegroundColor Yellow
  Write-Host '         the pinned ssdiag 0.9.16 asset predates it; the builder then offers to pull' -ForegroundColor Yellow
  Write-Host '         and build it from main). See README "Pascal TPC route".' -ForegroundColor Yellow
}
# -TxKey (rc8 passthrough): resolve and validate before anything is
# written, so a bad key fails before the first tx.ini write. The lines
# ride along in every Write-TxIni call (see the writer above).
$script:TxKeyLines = @(Resolve-TxKeys $TxKey)
if ($script:TxKeyLines.Count) { "tx.ini extra keys: $($script:TxKeyLines -join '; ')" }
# rc8 feature keys (see the $Rc8FeatureSets table): upstream asks about
# none of them, so offer them here (console runs only; -TxKey covers
# scripted runs). Keys already given via -TxKey are skipped - a duplicate
# key = INI-REFUSED at boot. ecc/rebar_cap/sriov on GA10x need the
# 42-write aon42 golden; without it the arms skip with zero writes.
$allRc8Feats = @('rebar_route', 'rebar_realloc', 'acpi_widen', 'msix', 'devid_swap', 'ecc', 'rebar_cap', 'sriov')
$txKeyNames = @($script:TxKeyLines | ForEach-Object { ($_ -split '=', 2)[0].Trim() })
$rc8Armed = @($txKeyNames | Where-Object { $allRc8Feats -contains $_ })
$featFam = Get-PayloadVariantKey (Get-ResolvedFamily)
if ($featFam -and $Rc8FeatureSets.ContainsKey($featFam)) {
  if (-not [Console]::IsInputRedirected) {
    $featRes = Invoke-Rc8FeatureAsk $featFam $txKeyNames
    if ($featRes.Lines.Count) {
      $script:TxKeyLines += $featRes.Lines
      "tx.ini feature keys: $($featRes.Lines -join '; ')"
      $rc8Armed += $featRes.Armed
    }
  }
  if ($featFam -eq 'ga102' -and @($rc8Armed | Where-Object { $_ -in @('ecc', 'rebar_cap', 'sriov') }).Count) {
    if ($pvSpec -and $pvSpec.Name -eq 'aon42') {
      'payload check    : aon42 golden staged - the ecc/rebar_cap/sriov gates are open'
    } elseif ($pvSpec) {
      Write-Host "WARNING: ecc/rebar_cap/sriov need the 42-write aon42 golden; the staged '$($pvSpec.Name)' variant does not open the gates - the arms skip with zero writes." -ForegroundColor Yellow
      Write-Host '         Rebuild without a variant, then pick aon42 (or -PayloadVariant aon42).' -ForegroundColor Yellow
    } else {
      'rc8 arms need the 42-write all-AON golden - staging aon42 (unproven until readback):'
      Write-StagedPayload (New-VariantSpec 'ga102' 'aon42' $PayloadVariants['ga102']['aon42'])
    }
  }
}
# -GpcUnlock gate (rc7, Turing-only): validate early so a wrong family or
# a bad spec fails before anything is written. Get-ResolvedFamily needs
# the maker's json for -Family localhost, so the check lives here
# (post-maker), like the ga102 auto-mode refusal below.
$gpcSpec = ''
if ($GpcUnlock) {
  $famNow = Get-ResolvedFamily
  if ($famNow -notlike 'tu*') {
    Fail "-GpcUnlock is Turing-only (rc7, issue #415): family '$famNow' does not support gpc_unlock - drop the flag (GA10x is blocked by SECURE_FUSE_RESENSE_DISABLE; Ada/Blackwell differ architecturally)"
  }
  $gpcSpec = $GpcUnlock.Trim().ToLower()
  if ($gpcSpec -notmatch '^(all-off|gpc\d+(,gpc\d+)*)$') {
    Fail "-GpcUnlock: '$GpcUnlock' not understood - use all-off or an explicit list like GPC0,GPC2"
  }
}
if (-not $TpcUnlock) {
  if (-not $gpcSpec) {
    'TPC unlock: off for now. After the TPC map snapshot (6.6), the builder'
    'offers an interactive pick from the map''s OFF/REC cells in console runs.'
    'DEFECTIVE cells appear as a separate gated test-only option (off by'
    'default; forcing them gives Code 43).'
    'The pick offers 0 = no TPC unlock (base unlock only) on every family.'
  } else {
    # -GpcUnlock without -TpcUnlock: write the standard rc7 pairing (the
    # TPC layer must cover the revived GPCs or the loader rolls back
    # GpcWithoutTpc).
    Write-TxIni @("gpc_unlock = $gpcSpec", 'tpc_unlock = all-off')
    "tx.ini armed: gpc_unlock = $gpcSpec + tpc_unlock = all-off (family: $(Get-ResolvedFamily))"
    'Standard rc7 pairing. Takes effect on the next stick boot; power cycle reverts.'
  }
} else {
  # With -Family localhost the maker resolved the real family into
  # nvuu-stick.json; gate on that, not on the literal word 'localhost'.
  $fam = Get-ResolvedFamily; $spec = $TpcUnlock.Trim()
  # (?i): aliases are matched case-insensitively (the -GpcUnlock path
  # lowercases its input; here the written spec keeps the user's case).
  if ($spec -match '(?i)^(all\+def|all-off\+def|all)$') { $spec = 'all-off-def' }
  if ($fam -like '*ga102*' -and $spec -match '(?i)^(all-off|all-off-def)$') {
    Fail 'ga102 refuses auto TPC modes (zero writes). Use an explicit position, e.g. -TpcUnlock GPC0.TPC0'
  }
  if ($fam -like 'ad*') {
    # The loader refuses EFI-side tpc_unlock on Ada (zero writes), so a
    # tx.ini here would be dead weight - warn instead, write nothing, and
    # let the end-of-build note carry the working in-OS route.
    Write-Host "WARNING: $AdaTpcMsg" -ForegroundColor Yellow
    Write-Host '         tx.ini NOT written - Ada TPC recovery runs in-OS after stick boot (see note at end).' -ForegroundColor Yellow
  } else {
    if ($gpcSpec) { Write-TxIni @("gpc_unlock = $gpcSpec", "tpc_unlock = $spec") }
    else { Write-TxIni @("tpc_unlock = $spec") }
    if ($gpcSpec) { "tx.ini armed: gpc_unlock = $gpcSpec + tpc_unlock = $spec (family: $fam)" }
    else { "tx.ini armed: tpc_unlock = $spec (family: $fam)" }
  }
}
# -TxKey fallback: TPC/GPC arming wrote nothing (skipped, 0, or refused on
# Ada), but -TxKey keys were given - write a keys-only tx.ini so the flags
# are not silently dropped. A later interactive arm (6.6) replaces this
# file and appends the same keys (Write-TxIni).
if ($script:TxKeyLines.Count -and -not $script:TxIniWritten) {
  Write-TxIni @()   # keys-only file: Write-TxIni appends $script:TxKeyLines itself
  "tx.ini armed : $($script:TxKeyLines -join '; ') (-TxKey keys only; no TPC/GPC arming in this run)"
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
# Drop the unsigned-shim backups the stager leaves behind (firmware never
# boots them, but a fresh stick should not carry a second 1.9MB shim around).
Get-ChildItem (Join-Path $Root 'EFI\BOOT') -Filter '*.bak-*' -ErrorAction SilentlyContinue | Remove-Item -Force
Copy-Item $booted $marker -Force
$h1 = (Get-FileHash $booted -Algorithm SHA256).Hash
if ($h1 -ne (Get-FileHash $marker -Algorithm SHA256).Hash) { Fail 'marker byte-mismatch' }
"loader/marker sha256 : $h1"
"shim  BOOTX64.EFI    : $((Get-FileHash (Join-Path $Root 'EFI\BOOT\BOOTX64.EFI') -Algorithm SHA256).Hash)"
"mmx64.efi            : $((Get-FileHash (Join-Path $Root 'EFI\BOOT\mmx64.efi') -Algorithm SHA256).Hash)"

# ---- 6.5 volume label (cosmetic; FAT32 roots only) ---------------------------
# Name the stick NV-UNLOCK so it is recognisable in Explorer and in
# firmware boot menus. The volume label is NOT part of any MOK hash, so
# this can never affect enrollment. Only FAT32 roots are renamed (11-char
# limit; an NTFS temp root used for testing must not be touched). Failure
# is a warning, never fatal.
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
# Saves the TPC/GPC map section (table header -> experimentability
# verdict) to \tpc-map.txt on the stick, recording the pre-unlock state
# next to the build. The deep scan needs admin (it installs the pinned
# pmxdrv probe driver for the duration and removes it afterwards):
# already elevated -> run it right here; not elevated -> launch a hidden
# elevated copy with -TpcMapOnly (one UAC prompt, no lingering window),
# wait for \tpc-map.txt and print the map here. Declining the prompt, no
# ssdiag, or no in-scope GPU all just warn - the build stays complete.
Step "6.6 TPC map snapshot (ssdiag, best effort)"
$mapLines = $null
$ss = $Ssdiag
if (-not $ss) { $ss = Get-PinnedBestEffort $SsdiagPin (Join-Path $Work 'dl') 'TPC map snapshot skipped' }
if (-not $ss) {
  'ssdiag unavailable (pinned download failed) - snapshot skipped (pass -Ssdiag PATH to override; build is complete)'
} elseif (Test-Admin) {
  $mapLines = Save-TpcMap $ss $Root
} else {
  if (-not $PSCommandPath) {
    Write-Host 'WARNING: cannot relaunch elevated (script path unknown) - run from an elevated prompt with -File to snapshot' -ForegroundColor Yellow
  } else {
    try {
      # A trailing backslash before a closing quote would escape it on the
      # command line (E:\ -> E:"), so double it for the child's argument parse.
      $rootQ = $Root
      if ($rootQ.EndsWith('\')) { $rootQ += '\' }
      $mapFile = Join-Path $Root 'tpc-map.txt'
      $t0 = Get-Date
      # Hidden child, no -NoExit: it runs the scan, saves \tpc-map.txt and
      # exits by itself, so no blue console is left open. -WindowStyle
      # Hidden is best-effort - where the shell ignores it the window
      # flashes by and closes on exit. Wait for a FRESH write of the map
      # (a stale file from an earlier run must not satisfy the wait), then
      # print it here.
      $snapArgs = New-SelfArgs @('-TpcMapOnly', '-Ssdiag', "`"$ss`"", '-Root', "`"$rootQ`"")
      Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList $snapArgs
      'elevated snapshot launched (accept the UAC prompt) - waiting for the'
      'ssdiag deep scan to finish (up to 120s)...'
      $fresh = $null
      # The child keeps the full ssdiag output when the scan finds no map;
      # a FRESH copy of that file means it already failed - stop waiting and
      # show the reason instead of burning the whole 120s.
      $failFile = Join-Path $Root 'ssdiag-last-output.txt'
      for ($w = 0; $w -lt 120; $w++) {
        Start-Sleep -Seconds 1
        if ((Test-Path $mapFile) -and ((Get-Item $mapFile).LastWriteTime -ge $t0)) { $fresh = $mapFile; break }
        if ((Test-Path $failFile) -and ((Get-Item $failFile).LastWriteTime -ge $t0)) { break }
      }
      if ($fresh) {
        ''
        'TPC map (from the elevated scan; also saved to \tpc-map.txt):'
        $mapLines = @(Get-Content $fresh)
        foreach ($ml in $mapLines) { Write-MapText $ml }
      } elseif ((Test-Path $failFile) -and ((Get-Item $failFile).LastWriteTime -ge $t0)) {
        Write-Host 'WARNING: the elevated scan found no TPC map - ssdiag said:' -ForegroundColor Yellow
        $failLines = @(Get-Content $failFile | ForEach-Object { ConvertFrom-Ansi $_ } | Where-Object { $_.Trim() } | Select-Object -Last 15)
        foreach ($fl in $failLines) { Write-Host "  $fl" }
        Write-Host "full ssdiag output kept: $failFile"
      } else {
        Write-Host 'WARNING: no fresh \tpc-map.txt within 120s - the elevated scan may have failed; re-run from an elevated prompt: powershell -File build-stick.ps1 -TpcMapOnly' -ForegroundColor Yellow
      }
    } catch {
      Write-Host 'WARNING: elevation was declined - TPC map snapshot skipped (build is complete; re-run any time with: powershell -File build-stick.ps1 -TpcMapOnly)' -ForegroundColor Yellow
    }
  }
}
# Ada: not an arming ask (EFI-side tpc_unlock is refused) - just check the
# map for recoverable RECONFIG cuts and report; runs even with -TpcUnlock
# given, since that path is refused on Ada anyway. Other families:
# interactive arming.
# $adaRecCount: how many RECONFIG cells the Ada map check found - the two
# end-of-build blocks below ask about the in-OS race only when this is
# non-zero (or unknown, i.e. no map to check). Counted here explicitly so
# no function carries hidden state for later code to read.
$adaRecCount = $null
if ((Get-ResolvedFamily) -like 'ad*') {
  if ($mapLines) {
    Show-AdaTpcCheck $mapLines
    $adaRecCount = @(Get-TpcCandidates $mapLines | Where-Object { $_.Kind -eq 'REC' }).Count
  }
} elseif (-not $TpcUnlock -and $mapLines -and -not [Console]::IsInputRedirected) {
  Invoke-TpcUnlockAsk $mapLines
} elseif (-not $TpcUnlock -and $mapLines) {
  'TPC unlock selection needs a real console - re-run interactively or pass -TpcUnlock SPEC'
} elseif (-not $TpcUnlock) {
  'No TPC map from the in-OS scan this run (scan failed, or the card is'
  'rejected in Windows): the TPC pick is skipped; the stick-side build'
  'proceeds unchanged.'
}
# Ada end-of-build note: state-aware and compact on purpose. The full #369
# recipe (payload swap, marker, ssdiag command, install/removal) lives in
# the stick README's "Ada TPC route" section - the console only prints
# what is still actionable here: nothing when the map found no REC cells
# (already reported by the map check), otherwise a short pointer ahead of
# the y/N menu below. No repeating of what the install/menu just handled.
if ((Get-ResolvedFamily) -like 'ad*' -and ($null -eq $adaRecCount -or $adaRecCount -gt 0)) {
  ''
  'Ada TPC recovery is in-OS, not an EFI-side tx.ini: it rides on the stick'
  'boot + the ssdiag logon race (auto-replayed at every logon once installed'
  'below). On the pinned rc8 loader the default Ada payload is already the'
  'six-write FEAT+XVE+RECONFIG golden that carries the #369 recipe - no'
  'payload swap is needed (the old feat-reconf payload + marker are retired'
  'upstream). Full recipe: the README "Ada TPC route" section (issue #369).'
}
# Ada: ask before anything in-OS runs - two independent y/N questions at
# the end of a plain build: (1) install the automatic logon race (Ada
# startup ovr; skipped when already installed), (2) run the race once now.
# Both launch the matching short-circuit mode elevated (one UAC); nothing
# executes without a y. Skips entirely when the map check said there is
# nothing to unlock. Console runs only, like the other asks.
if ((Get-ResolvedFamily) -like 'ad*' -and -not [Console]::IsInputRedirected) {
  $already = Test-Path (Join-Path $env:ProgramData 'NV-Unlock\ada-ovr.bat')
  if ($null -eq $adaRecCount -or $adaRecCount -gt 0) {
    ''
    if (-not $already) {
      try { $insAns = Read-Host 'Install the automatic logon race (Ada startup ovr)? (SYSTEM task + ProgramData files + Startup entry; needs admin) [y/N]' } catch { $insAns = $null }
      if ($insAns -match '^[yY]') {
        $chArgs = New-SelfArgs @('-AdaOvrStartup', '-Family', (Get-ResolvedFamily))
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
      $rnArgs = New-SelfArgs @('-AdaOvr', '-Family', (Get-ResolvedFamily))
      if ($ss) { $rnArgs += @('-Ssdiag', "`"$ss`"") }
      Start-Process powershell -Verb RunAs -ArgumentList $rnArgs
      'launched the race in an elevated window - accept the UAC prompt and watch'
      'that window for the result.'
    } else {
      'skipped - run any time after a stick boot with: build-stick.ps1 -AdaOvr'
    }
  }
}
# Auto-run marker: the maker script asks about the 30s boot confirmation
# at build time (its [marker] menu), so the builder no longer re-asks.
# -AutoRun still writes the marker directly (explicit opt-in); a marker
# already on the stick is kept and reported.
$autoRunMarkerPath = Join-Path $Root 'i_know_what_i_am_doing.txt'
if ($AutoRun) {
  Set-AutoRunMarker $Root
} elseif (Test-Path $autoRunMarkerPath) {
  'auto-run         : \i_know_what_i_am_doing.txt already on the stick (kept;'
  '                   the maker asked at build time; use -AutoRun to re-arm).'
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

# ---- Reboot offer (end of a successful build) --------------------------------
# The next step is booting the stick. Offer a restart; never restart
# without an explicit choice. 1 = straight into UEFI/firmware setup
# (pick the stick there); Enter = later. A plain restart only boots
# Windows, so it is not offered. Scripted runs (redirected stdin) skip
# the ask. The firmware restart needs admin; the builder elevates it
# (one UAC prompt) if needed.
function Invoke-RebootAsk {
  # Pure choice: returns 'fw' or $null (later). The caller runs it.
  Write-Host ''
  Write-Host 'Build done. Reboot into UEFI/firmware setup now?'
  Write-Host '  1 = restart into UEFI/firmware setup (pick the stick there)'
  $ans = $null
  try { $ans = Read-Host '1, or Enter = later' } catch { $ans = $null }
  if (-not $ans) { return $null }
  $ans = $ans.Trim()
  if ($ans -eq '1') { return 'fw' }
  Write-Host "ignoring '$ans' - staying on" -ForegroundColor Yellow
  return $null
}

if (-not [Console]::IsInputRedirected) {
  $rebootChoice = Invoke-RebootAsk
  if ($rebootChoice) {
    $shutdownArgs = @('/r', '/fw', '/t', '0')
    try {
      if (Test-Admin) {
        Start-Process shutdown -ArgumentList $shutdownArgs
      } else {
        # Firmware restart needs admin: elevate (one UAC prompt).
        Start-Process shutdown -ArgumentList $shutdownArgs -Verb RunAs
      }
      Write-Host 'restarting now...'
    } catch {
      Write-Host "could not restart ($($_.Exception.Message))." -ForegroundColor Yellow
      Write-Host 'do it manually: shutdown /r /fw /t 0 (UEFI setup) or shutdown /r /t 0'
    }
  }
}