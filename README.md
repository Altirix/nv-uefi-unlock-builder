# NV-UNLOCK builder stick

The builder is one file: `build-stick.ps1`. It makes a USB stick.
The stick unlocks the GPU at every boot. The stick uses Secure Boot
Route B: a Microsoft-signed shim and MokManager hash enrollment. Secure
Boot stays ON.

The builder downloads all other tools. It checks every download with
sha256. You need Windows PowerShell 5.1 and git.

## What it supports

Each family has one payload. At boot, the loader reads the real die id.
Therefore, every die of a family works.

| Capability | Pascal (gp10x) | Turing (tu10x, tu11x) | Ampere (ga10x) | Ada (ad10x) |
|------------|----------------|------------------------|----------------|-------------|
| GPC unlock | Yes (in-OS; no stick; 94177829b3) | Yes (2.3.0-rc7+) | No | No |
| TPC unlock | Yes (in-OS; no stick; a2a5e079dd) | Yes (EFI; 2.3.0-rc5+; tu11x 2.3.0-rc6+) | No (fused off) | Yes (RECONF; in-OS; 2.3.0-rc5+) |
| rebar | No | Yes (2.1.12-rc8+) | Yes (2.1.12-rc8+) | Yes (2.1.12-rc8+) |
| rebar_route | No | Yes (auto; 2.3.0-rc6+) | Yes (auto; 2.3.0-rc6+) | Yes (auto; 2.3.0-rc6+) |
| rebar_realloc | No | Yes (auto; 2.3.0-rc1+) | Yes (auto; 2.3.0-rc1+) | Yes (auto; 2.3.0-rc1+) |
| acpi_widen | No | Yes (auto; 2.3.0-rc7+) | Yes (auto; 2.3.0-rc7+) | Yes (auto; 2.3.0-rc7+) |
| devid_swap | No | Yes (auto: CMP; 2.3.0-rc8+) | No | No |
| ecc | No | No | Yes (aon42; 2.3.0-rc8+) | Yes (default payload; 2.3.0-rc8+) |
| msix | No | Yes (2.3.0-rc8+) | Yes (2.3.0-rc8+) | Yes (2.3.0-rc8+) |
| rebar_cap | No | No | Yes (aon42; 2.3.0-rc8+) | No |
| sriov | No | No | Yes (aon42; 2.3.0-rc8+) | No |

The rebar-to-sriov rows are the feature keys. All are optional and
default OFF. The upstream tool does not ask about them; the builder asks
on console runs; `-TxKey` covers scripted runs. See "Feature keys"
under Extra options.

Pascal needs no stick. The builder detects a Pascal target, runs the
in-OS unlock, and offers a startup script. See "Pascal route". Volta and
Maxwell 2 are theoretical only upstream (read-only scans; no unlock
transactions).

Not supported: Maxwell 1 / Kepler and earlier, GA100 (A100), Hopper,
RTX 50 / Blackwell. For the per-card matrix and device-id ranges, see
upstream `docs/compatibility.md`.

Notes:

- aon42 = the 42-write all-AON golden payload. ecc, rebar_cap, and
  sriov need it on Ampere; without it the keys skip with zero writes.
  The builder stages it automatically when you arm those keys.
- msix: GA102 verified (6 vectors). Turing and Ada await on-silicon
  readback.
- ecc: GA102/GA104M measured. Ada enabled, not silicon-verified. Turing
  ignores it. `full` mode costs 1/16 VRAM; the prompt arms `ecc = sram`.
- devid_swap: Turing only. `auto` covers CMP 40HX/30HX/50HX. Retail
  cards need an explicit target: `-TxKey devid_swap=0x1F07`.
- rebar_cap and sriov: GA102 measured. Ada deferred (the default payload
  lacks the PLMs). Turing has no such PLM.
- rebar_route `auto` falls back per family with readback-verified
  restores: Turing (config, xve_pair, cya_cfg), Ampere (xve_pair,
  cya_cfg), Ada (xve_pair only).
- acpi_widen `auto` refuses with zero writes when the firmware ACPI
  tables already use the loader's private name WCHK (e.g. ASUS FX506LH).
  Fail closed; ReBAR then skips cleanly.

## What it does

- Builds the stick: EFI loader + family payload + `\tx.ini` + shim and
  MokManager (Route B hash enrollment). Secure Boot stays ON.
- Reads the TPC map, then asks which cut TPCs to unlock. DEFECTIVE
  cells are a separate gated option: test only, expect Code 43.
  Enter 0 = base unlock only. Ada offers the in-OS race instead.
- Asks about the feature keys (rebar_route, rebar_realloc,
  acpi_widen, msix, devid_swap, ecc, rebar_cap, sriov - per family).
  All default OFF.
- Turing: applies the GSP firmware mode (the Code 43 fix) on this pc.
  See below.
- Asks about payload variants (experimental; Enter = release default).
- The builder installs nothing on your PC unless you answer y.
- Hash enrollment lasts one build. Rebuild the stick, then enroll the
  new hash.

### How to run

On the target PC, open a terminal on the USB stick (for example
`E:\`):

```
git clone https://github.com/Altirix/nv-uefi-unlock-builder
.\nv-uefi-unlock-builder\build-stick.ps1
```

The clone and the build both land on the stick. If you cloned elsewhere
(for example `C:`), the builder uses the single FAT32 USB stick that is
attached. If no stick or several sticks are attached, it stops and asks
for `-Root`. The target must be the drive root of a FAT32 USB stick:
UEFI firmware boots FAT32 only, and it looks for `\EFI\` at the root
only. If the target is not correct, the builder stops and prints the
exact `format` command. Formatting erases the stick.

At the end, the builder asks whether to restart the PC into UEFI setup
now or later. It does not restart without your choice.

### First boot (one time, per build)

1. If BitLocker is on, suspend it: `Suspend-BitLocker -MountPoint C: -RebootCount 2`
2. Start the PC from the stick. The shim shows "Verification failed:
   (0x1A)". This is normal. Press any key in the 10-second window.
   MokManager opens.
3. Select "Enroll hash from disk". Select `MOK_ENROLL_THIS_FILE_FROM_HASH.efi`
   in the stick root. Do not enter a Get-FileHash value.
4. Shut down the PC. Set the one-time password. Start the PC again.
   Select Enroll MOK and enter the password.
5. The loader runs the GPU transaction. Press Space or Enter within 30
   seconds. If the build wrote `\i_know_what_i_am_doing.txt`, the loader
   runs automatically after 5 seconds. Delete this file to stop the
   automatic run.

### Turing GSP firmware mode (Code 43 fix)

A Turing target needs Windows GSP firmware mode (`EnableGpuFirmware=1`).
Without it, the unlocked card TDR-loops and shows Code 43. The builder
applies this switch automatically on the target PC during a Turing
build - the same registry change the helper script makes. RESTART after
the build to apply it. Hibernate/resume does not apply it.

The registry write needs admin. The builder already has admin: it
applies the switch right there. Not elevated: it launches a hidden
elevated copy (one UAC prompt, same as the TPC map snapshot) and prints
the result. The builder also stages `enable-turing-unlock.ps1` on the
stick (sha-pinned) for other Turing machines; `-Remove` reverts the
setting.

## How to remove

- GPU unlock: volatile. A cold boot or power-off restores stock. Remove
  the stick to stop the boot-time unlock. Nothing touches the VBIOS.
- Startup scripts: both the Ada and the Pascal route create a startup
  script that applies the TPC unlock at every logon. Remove them with:
  - Ada: `schtasks /Delete /TN "NV-Unlock AdaOvr" /F`, delete
    `C:\ProgramData\NV-Unlock`, delete the Startup-folder
    "NV-Unlock AdaOvr.bat".
  - Pascal: `schtasks /Delete /TN "NV-Unlock PascalOvr" /F`, delete
    `C:\ProgramData\NV-Unlock`, delete the Startup-folder
    "NV-Unlock PascalOvr.bat".
  Both routes share `C:\ProgramData\NV-Unlock`; delete the folder once.
- GSP firmware mode: run the stick's `enable-turing-unlock.ps1` with
  `-Remove` (elevated), then RESTART.
- Automatic run marker: delete `\i_know_what_i_am_doing.txt` from the
  stick.
- The stick itself: delete the built files, or reformat the stick.

## Extra options

### Flags (usually not needed)

| Flag | What it does |
|------|--------------|
| -TpcUnlock SPEC | Skip the TPC question and arm SPEC. Turing: all-off is acceptable; all-off-def also arms [DEF] cells - test only: force-enabling DEFECTIVE TPCs gives Code 43. The interactive pick keeps DEFECTIVE cells separate: a gated y/N option, off by default, expect Code 43. ga102: explicit positions only. Ada: the builder refuses this flag and prints a warning. |
| -GpcUnlock SPEC | Turing only. Revive whole-row-disabled GPCs: `all-off` or `GPC0,GPC2`. See "Turing whole-GPC unlock". |
| -TxKey key=value | Extra `\tx.ini` keys, ";"-separated, e.g. `-TxKey 'rebar_route=auto;acpi_widen=auto'`. The keys are written even when TPC/GPC arming is skipped or refused. Console builds also ask about these keys; keys given here are skipped by that ask. The builder refuses `tpc_unlock`/`gpc_unlock` with this flag. |
| -TpcMapOnly | Save the TPC map to `\tpc-map.txt` only. |
| -AdaOvr | Run the Ada in-OS race one time now (handles devid and UAC). |
| -AdaOvrStartup | Install the Ada logon startup script (no build). See "Ada route". |
| -PascalStartup | Install the Pascal logon startup script (no build). See "Pascal route". |
| -TuringGsp | Apply the Turing GSP switch (EnableGpuFirmware=1) and exit. The builder launches this elevated itself; run manually from an elevated prompt. |
| -Family X | Set a family directly. Default: localhost (auto-detect). |
| -Channel stable / prerelease, -Tag vX.Y.Z | Loader version. Default: the pinned version (fully verified). Other versions: sha256 verification against the release SHA256SUMS. |
| -Check | Show the pinned and the latest loader versions. Change nothing. |
| -Root G:\ | Build to a different volume. Default: the stick that contains the script, else the single attached FAT32 USB stick. Must be a drive root (for example `E:\`). |
| -Work DIR | Download and cache folder. Default: %TEMP%\nvuu-builder. |
| -Label NAME | Name the built volume. '' does not rename. |
| -Ssdiag PATH | Use a different map-snapshot/unlock tool. |
| -PayloadVariant N | Skip the payload question and stage this variant. See "Payload variants". |
| -AutoRun | Write `\i_know_what_i_am_doing.txt` (automatic run at boot, no 30-second wait). |

### Payload variants

A plain build asks which payload to use: a numbered offer per detected
family; Enter = release default. `-PayloadVariant N` skips the question.
Variants stage as `v67-<family>-four-plm.bin`; a rebuild without a
variant restores the release payload. A custom payload shows an expected
PROVENANCE MISMATCH warning at boot (it prints fnv1a32 when documented)
and continues.

| Family | Variant | What it is |
|--------|---------|------------|
| ga102 | `aon42` | 42-write all-AON golden. Opens the gates the `ecc`, `rebar_cap`, and `sriov` keys need. Generated by the release's own asset tool, sha-verified (`136f4a1d...`). Unproven on silicon until readback. |
| ga102 | `six` | ampere-diag six-write. Opens FEAT/D0/D8/E0 and probes 0x821058. First attempt; same role as the default. |
| ga102 | `doors59` | 59-write all-gates fallback. Use when `loader.log` shows `TPC-EDIT: CHECK FAILED preflight`. |
| tu10x | `doors328` | 328-write aggressive all-gates. TU102/TU104/TU106 only. Never use with `\tx-wdata-probe.txt`. |
| tu11x | - | None. The release payload is the mainline four-gate golden. |
| ad102 | - | None. The default Ada payload (six-write FEAT+XVE+RECONFIG golden) carries the Ada TPC route. |

The Quadro override is ON by default for the 20/30/40 series. Refuse it
with `quadro = false` in `\tx.ini`, or `\tx-no-quadro.txt`.

### Feature keys (builder prompt)

The upstream tool does not ask about these keys. The builder asks per
key in step 4/6, for the detected family. Enter or N skips. All keys
default OFF.

| Family | Keys offered |
|--------|--------------|
| Turing (tu10x, tu11x) | rebar_route, rebar_realloc, acpi_widen, msix, devid_swap |
| Ampere (ga10x) | rebar_route, rebar_realloc, acpi_widen, msix, ecc, rebar_cap, sriov |
| Ada (ad10x) | rebar_route, rebar_realloc, acpi_widen, msix, ecc |

- `y` arms the key: rebar_route, rebar_realloc, and acpi_widen write
  `= auto`; msix and sriov write `= true`; ecc writes `= sram`;
  devid_swap writes `= auto`.
- `rebar_cap` asks for a value: a power-of-two size (128MB-2048GB, e.g.
  256GB) or a selector (1-15). The builder validates it before writing;
  the loader refuses boot on a malformed value.
- ecc, rebar_cap, and sriov on Ampere need the `aon42` payload. The
  builder stages it automatically when you arm those keys. If you
  staged a different variant, the builder warns instead, and the keys
  skip with zero writes at boot.
- Keys passed with `-TxKey` are skipped by the prompt. A duplicate key
  in `tx.ini` refuses boot, so the builder never writes one twice.
- Scripted builds (redirected input) get no prompt. Pass the keys with
  `-TxKey`.
- The keys are volatile. They replay on every stick boot and vanish at
  power-off. Nothing touches the VBIOS.

### Ada route

Ada refuses EFI-side tpc_unlock. TPC recovery runs in the OS:
`ssdiag --ovr-race --sync-wpr --select <devid>`. The state is volatile;
replay after every cold boot. Verified: AD107 28e1, 20->24 SM.

- Startup script (automatic replay): a plain Ada build offers it at the
  end (one y + one UAC), or run `build-stick.ps1 -AdaOvrStartup` (one
  time, admin). It installs the SYSTEM task "NV-Unlock AdaOvr" (at
  logon, highest, no UAC), the files
  `C:\ProgramData\NV-Unlock\{ssdiag.exe, ada-ovr.bat, ada-ovr.log}`, and
  a Startup-folder status bat. Like the Pascal route, it creates a
  startup script that applies the TPC unlock at every logon.
- Run once now: `build-stick.ps1 -AdaOvr`.
- Payload: the pinned default Ada payload carries the recipe. No
  payload swap needed. Linux equivalent: `diag-unlock.py --ovr-race`.

### Pascal route (no stick)

The builder detects a Pascal target (the upstream allowlist: GP102
`1b06` GTX 1080 Ti, GP104 `1b81` GTX 1070, GP106 `1c02` GTX 1060 3GB)
and does not build a stick. It runs `ssdiag --pascal-unlock` for you,
states that a USB boot stick is not needed, and offers a startup script
so the TPC unlock applies at every logon. Like the Ada route, it
creates a startup script that applies the TPC unlock at boot.

- The state is volatile: a cold boot or power-off restores stock.
- The pinned ssdiag release asset does not carry `--pascal-unlock`
  yet (the feature is on upstream main only; no published prebuilt
  carries it). The builder then offers to pull a pinned upstream commit
  and build it here. With no Rust toolchain on the PC it offers to
  install rustup via winget. If a build ever fails at the link step, it
  offers to install the C++ Build Tools then. The build is cached
  afterwards and carries no checksum. `-Ssdiag PATH` overrides with your
  own binary.
- Measured: GTX 1080 Ti 28 -> 30 SM; GTX 1070 15 -> 20 SM; GTX 1060
  3GB 9 -> 10 SM.
- Mining SKUs can carry whole-GPC cuts (OPT_GPC_DISABLE /
  OPT_PES_DISABLE); the in-OS unlock releases those as well (volatile).
- Startup script: task "NV-Unlock PascalOvr" (SYSTEM, at logon), files
  `C:\ProgramData\NV-Unlock\{ssdiag.exe, pascal-unlock.bat,
  pascal-unlock.log}`, plus a Startup-folder status bat. Standalone
  install: `build-stick.ps1 -PascalStartup`.
- After a failure, do not retry in the same session. Power the PC off
  fully first.
- `OPT_*_DEFECTIVE=0` is not a health proof. Verify the SM count and run
  a full-load check after the unlock.

### Turing whole-GPC unlock

`gpc_unlock` revives whole-row-disabled GPCs on Turing (two-pass PCIe
FLR; factory `[DEF]` TPCs stay off). Cards without PCIe FLR (DEVCAP
bit28=1) fail closed in the loader. GA10x and Ada refuse it.

- Builder offer: a Turing TPC map with whole-row-disabled GPCs offers
  the standard pairing (`gpc_unlock = all-off` + `tpc_unlock = all-off`).
- Scripted: `-GpcUnlock all-off` (or `GPC0,GPC2`). The TPC layer must
  cover the revived GPCs, or the loader rolls back (`GpcWithoutTpc`).
- Evidence: TU104 RTX 2060, 30 -> 44 SM, 5 -> 6 GPC. Other dies are
  per-card candidates; read `STATUS_OPT_GPC`, `DEVCAP bit28`, and the
  TPC matrix first. All state is volatile: use S4 or a cold boot (S3
  desynchronizes the topology).

## Pinned versions

| Component | Pinned version |
|-----------|----------------|
| Loader (nv-uefi-unlocker) | v2.3.0-rc8 |
| pe-sbat (.sbat patch tool) | 0.1.0 |
| make-secureboot-cert.ps1 | commit 3a2144d |
| shim-signed + MokManager (Ubuntu deb) | 1.59+15.8-0ubuntu2 |
| ssdiag (TPC map snapshot; Ada race; Pascal unlock) | 0.9.16 |
| enable-turing-unlock.ps1 (Turing GSP switch) | v2.3.0-rc8 |
| Payload variants (optional) | v2.3.0-rc-ampere-diag |

The tools carry hardcoded sha256 hashes. The builder checks the loader
zip against the release SHA256SUMS.txt. Downloads cache in
`%TEMP%\nvuu-builder` (delete to force a re-download). Only the pinned
release has full regression testing; older tags warn. To update the
loader, use `-Tag`/`-Channel`. To update the builder, replace
`build-stick.ps1`.