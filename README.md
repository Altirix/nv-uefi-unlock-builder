# NV-UNLOCK builder stick

This folder has one file: `build-stick.ps1`. It makes a USB stick that
unlocks your GPU at every boot. The stick uses Secure Boot Route B:
a Microsoft-signed shim plus MokManager hash enrollment. Secure Boot
stays ON.

The builder gets all other tools itself. It checks every download with
sha256. You need only Windows PowerShell 5.1, which Windows already
has. No WSL. No SDK. No extra files.

## What the builder does

- Base unlock (Tensor/PLM/SS): EFI-side. The loader applies it at every
  boot from the stick.
- TPC map: the builder reads your GPU TPC map, then asks which cut TPCs
  to unlock. Answer 0 for no TPC unlock (base unlock only). It saves
  your answer to `\tx.ini`. Ada is different: the builder reads the
  map, then offers the in-OS race (below).
- Ada logon race: the builder can install it once. TPC recovery then
  replays automatically. One y/N answer. You can remove it fully.
- Nothing installs on your pc unless you answer y.
- Hash enrollment lasts one build. Rebuild the stick, then enroll the
  new hash.

## What it supports

One payload per family. At boot the loader reads the real die id, so
every die of a family works.

| Family                | GPC unlock             | TPC unlock                        |
|-----------------------|------------------------|-----------------------------------|
| Turing (tu10x, tu11x) | Yes (since v2.3.0-rc7) | Yes (EFI; since v2.3.0-rc5; tu11x since v2.3.0-rc6) |
| Ampere (ga10x)        | No                     | No (fused off)                    |
| Ada (ad10x)           | No                     | Yes (RECONF only, in-OS; since v2.3.0-rc5) |

Not supported: pre-Turing (GTX 900/10), GA100 (A100), Hopper,
RTX 50 / Blackwell. For the per-card matrix and device-id ranges, see
upstream `docs/compatibility.md`.

## How to run

On the target pc, open the stick folder. Run this command:

```powershell
powershell -ExecutionPolicy Bypass -File .\build-stick.ps1
```

By default the builder targets the stick it sits on (this file lives on
the stick). If the script lives elsewhere, it uses the single FAT32 USB
stick attached; with none or several attached it stops and asks you to
pass `-Root`. An explicit `-Root` always wins.

The builder first checks its target: the build must land at the **drive
root** of a USB stick formatted FAT32 (UEFI firmware only boots FAT32,
and only looks for `\EFI\` at the root). If it is not, the builder
stops and prints the exact `format` command to run - formatting erases
the stick, so back anything you need off it first.

The builder builds the stick. It asks what you want: TPC picks; on Ada,
whether to install the logon race and whether to run it now. Then it
prints the enrollment steps below. At the end it asks whether to
restart into UEFI setup now or later. It never restarts without your
choice.

In a PowerShell window you can also run
`Set-ExecutionPolicy -Scope Process Bypass -Force`, then
`.\build-stick.ps1`.

## First boot (one time, per build)

1. If BitLocker is on, suspend it:
   `Suspend-BitLocker -MountPoint C: -RebootCount 2`
2. Boot from the stick. The shim shows "Verification failed: (0x1A)".
   This is expected. Press any key in the 10-second window. MokManager
   opens.
3. Choose "Enroll hash from disk". Select `MOK_ENROLL_THIS_FILE_FROM_HASH.efi`
   in the stick root. Do not type a Get-FileHash value. MOK enrolls the
   PE image hash.
4. Shut down. Set the one-time password. Reboot. Choose Enroll MOK and
   enter the password.
5. The loader runs the GPU transaction. Press Space or Enter within 30
   seconds. If the build wrote `\i_know_what_i_am_doing.txt`, the loader
   runs automatically after 5 seconds. Any key still aborts it. Delete
   that file to stop the auto-run.

## Flags (usually not needed)

| Flag | What it does |
|------|--------------|
| -TpcUnlock SPEC | Skip the ask and arm SPEC. Turing: all-off is fine. ga102: explicit positions only. Ada: refused, so the builder warns. |
| -GpcUnlock SPEC | Turing only (rc7): revive whole GPC rows. Use `all-off` or `GPC0,GPC2`. Pairs with `tpc_unlock = all-off` (below). |
| -TpcMapOnly | Only save the TPC map to `\tpc-map.txt`. If ssdiag finds no map, the builder shows its output and keeps the full log at `\ssdiag-last-output.txt`. |
| -AdaOvr | Run the Ada in-OS race once now. Handles devid and UAC. |
| -AdaOvrStartup | Install the Ada logon race (no build). See below. |
| -Family X | Force a family. Default: localhost (auto-detect). |
| -Channel stable / prerelease, -Tag vX.Y.Z | Loader version. Default: pinned v2.3.0-rc7 (fully verified). Others: sha256-verified with the release SHA256SUMS. |
| -Check | Print pinned and latest loader versions. Change nothing. |
| -Root G:\ | Build to a different volume. Default: the stick this script sits on, else the single FAT32 USB stick attached. Must be a drive root (e.g. `E:\`), never a subfolder. |
| -Work DIR | Download and cache folder. Default: %TEMP%\nvuu-builder. |
| -Label NAME | Name the built volume. '' skips the rename. |
| -Ssdiag PATH | Use a different map-snapshot tool. |
| -PayloadVariant N | Skip the payload ask and stage this variant (below). |
| -AutoRun | Write `\i_know_what_i_am_doing.txt` (auto-run at boot, no 30s wait). The maker script asks about this at build time; the builder no longer re-asks. |

## Turing whole-GPC unlock (rc7, issue #415)

rc7 adds `gpc_unlock`. It revives whole-row-disabled GPCs on Turing
(TU102/104/106/116/117) with a two-pass PCIe FLR path. The loader edits
the GPC/PES latches, then FLRs the card. VBIOS DevInit runs again and
re-latches the topology. Pass 2 then restores FEAT/SS/Quadro and
rewrites the ReBAR registers. Factory `[DEF]` TPCs stay off; forcing
them crashes the driver.

- Builder offer: on Turing, if the TPC map shows a whole-row-disabled
  GPC (a "GPC disabled" row), the build ask offers the standard pairing:
  `gpc_unlock = all-off` + `tpc_unlock = all-off`. Enter = yes.
- Scripted: `-GpcUnlock all-off` (or `GPC0,GPC2`). Without `-TpcUnlock`,
  the builder writes the standard pairing. The TPC layer must cover the
  revived GPCs, or the loader rolls back (`GpcWithoutTpc`).
- Requirements: PCIe FLR (DEVCAP bit28=1). Non-FLR cards (e.g. Tesla
  T10) fail closed in the loader. `\tx-gpc-sbr-test.txt` is experimental;
  SBR is not an FLR substitute, so leave it off.
- Evidence: one external single-card proof (TU104 RTX 2060, 30 -> 44 SM,
  5 -> 6 GPC, issue #415) plus a local TU106 full-die negative control.
  Other dies are per-card candidates: read `STATUS_OPT_GPC`,
  `DEVCAP bit28`, and the TPC matrix first. All state is volatile. Use
  S4 or a cold boot; S3 bypasses the loader and desyncs topology.
- GA10x and Ada refuse `-GpcUnlock` (Turing only).

## Turing GSP firmware mode (Code 43 fix)

A Turing target needs Windows GSP firmware mode, or the unlocked card
TDR-loops and shows Code 43. The builder stages `enable-turing-unlock.ps1`
on the stick (sha-pinned to the rc7 tag). On the target, run it from an
elevated PowerShell, then RESTART:

    .\enable-turing-unlock.ps1

It sets `EnableGpuFirmware=1` for the Turing GPU. `-Remove` reverts it.
The maker also warns during the build if GSP mode looks off.

## Payload variants

A plain build asks which payload to use. It shows a numbered offer for
the detected family. Enter keeps the release default. You do not need a
flag; `-PayloadVariant N` only skips the ask. The options are
sha-pinned experimental assets from the v2.3.0-rc-ampere-diag release.
The builder stages them as `v67-<family>-four-plm.bin`. Rebuild and
press Enter to restore the release payload. Custom payloads print an
expected PROVENANCE MISMATCH warning at boot (fnv1a32 printed when
documented) and continue.

| Family | Variant | What it is |
|--------|---------|------------|
| ga102 | `six` | ampere-diag six-write. Opens FEAT/D0/D8/E0 and probes 0x821058. First attempt; same role as the default. |
| ga102 | `doors59` | 59-write all-gates fallback. Use it when `loader.log` shows `TPC-EDIT: CHECK FAILED preflight`. The GA102 chain is simulation-validated; the grammar is field-proven on GA106. |
| tu10x | `doors328` | 328-write aggressive all-gates. TU102/TU104/TU106 only. Never use with `\tx-wdata-probe.txt`. |
| tu11x | - | None upstream. The pinned rc7 payload is the mainline four-gate golden. |
| ad102 | - | None. The pinned rc7 default Ada payload is the six-write FEAT+XVE+RECONFIG golden; it covers #369. The old `feat-reconf` dual-gate + marker are retired upstream. |

Quadro note (since rc6): the Quadro override is ON by default for 20/30/40
series (reverse gate). To opt out, set `quadro = false` in `\tx.ini` or
put a `\tx-no-quadro.txt` marker on the stick.

After a variant boot, check `loader.log` on the stick for the verdict:
TPC lines like `34 -> 36`, and no `ETpcEdit`.

## Ada TPC route (repo issue #369)

Ada refuses EFI-side tpc_unlock. TPC recovery happens in the OS:

- After a stick boot, run: `ssdiag --ovr-race --sync-wpr --select <devid>`.
  The builder reads the devid from WMI; it pins ssdiag 0.9.14. The state
  is volatile, so replay after every cold boot. Verified: AD107 28e1,
  20->24 SM.
- For automatic replay: `build-stick.ps1 -AdaOvrStartup` (one time,
  admin). It installs the SYSTEM task "NV-Unlock AdaOvr" (at logon,
  highest, no UAC), plus `C:\ProgramData\NV-Unlock\{ssdiag.exe,
  ada-ovr.bat, ada-ovr.log}` and a startup-folder status bat. A plain
  Ada build offers this at the end (one y + one UAC). After the next
  stick boot, verify via ada-ovr.log.
- Removal (all three): `schtasks /Delete /TN "NV-Unlock AdaOvr" /F`,
  delete `C:\ProgramData\NV-Unlock`, delete the startup-folder bat.
- Payload: on the pinned rc7 loader, the default Ada payload
  (v67-ad102-four-plm.bin) is the six-write FEAT+XVE+RECONFIG golden
  that carries this recipe. No payload swap needed. The old
  `feat-reconf` dual-gate payload + `\tx-ada-feat-only.txt` marker are
  retired upstream: rc6+ loaders no longer know the marker, and the
  legacy four-write chain fails the new POST-BOOT check. Linux
  equivalent: `diag-unlock.py --ovr-race`.

## Pinned versions

| Component | Pinned version |
|-----------|----------------|
| Loader (nv-uefi-unlocker) | v2.3.0-rc7 |
| pe-sbat (.sbat patch tool) | 0.1.0 |
| make-secureboot-cert.ps1 | commit 3a2144d |
| shim-signed + MokManager (Ubuntu deb) | 1.59+15.8-0ubuntu2 |
| ssdiag (TPC map snapshot) | 0.9.14 |
| enable-turing-unlock.ps1 (Turing GSP switch) | v2.3.0-rc7 |
| Payload variants (optional) | v2.3.0-rc-ampere-diag |

The tools carry hardcoded sha256 hashes; the loader zip is checked
against the release SHA256SUMS.txt.

## Downloads + cache

The builder fetches everything from the pinned repo
(physicsdolphin/nv-uefi-unlocker v2.3.0-rc7), plus pinned pe-sbat 0.1.0,
commit-pinned cert maker, Ubuntu shim deb,
and ssdiag 0.9.14. It sha256-verifies every download on every run. Files
cache in `%TEMP%\nvuu-builder\` (safe to keep or delete). Only
v2.3.0-rc7 is fully regression-tested; older tags predate the Route B
toolchain (the builder warns).

## Updating

- Builder: it is one file. Replace `build-stick.ps1` and re-run. `-Check`
  reports LOADER versions, not the builder's.
- Tools: delete `%TEMP%\nvuu-builder` to force a re-download.
- New loader: prefer `-Tag`/`-Channel` over editing pins by hand.
- Known in-run patch: one line of the extracted `make-usbroot.ps1`. On
  some systems, PS 5.1 rejects bare drive roots in New-Item. The builder
  applies the patch after the sha256 gate and re-applies it every run.
  It is harmless elsewhere.

## One more thing

![Unlock your silicon](unlock-your-silicon.png)

That is the goal: a full-die unlock, read back and verified. The image
file `unlock-your-silicon.png` sits next to this README.