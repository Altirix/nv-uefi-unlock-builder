# NV-UNLOCK builder stick

**What it is:** a one-file builder (`build-stick.ps1`) for an
nv-uefi-unlocker Secure Boot **Route B** stick (Microsoft-signed shim +
MokManager hash enrollment). Plug it into the target pc, run it - it
downloads everything else itself (sha256-verified), builds the volume it
sits on, and unlocks that pc's GPU at every boot. No vendored binaries,
no WSL, no SDK - Windows PowerShell 5.1 (in-box) is enough.

**What it does:**

- Base unlock (Tensor/PLM/SS) - EFI-side, applied by the loader on every
  boot from the stick. Secure Boot stays ON.
- Snapshots your GPU's TPC map, then asks which cut TPCs to unlock
  (writes `\tx.ini`). Ada: checks the map instead, then offers the
  in-OS race below.
- On Ada: optional one-time install of the logon race so TPC recovery
  replays automatically (one y/N, fully reversible).
- Nothing is installed on the host unless you answer y. Hash enrollment
  is per-build: rebuilding needs a fresh enrollment.

**What it supports:**

| GPU family    | Base unlock | TPC unlock                                        |
|---------------|-------------|---------------------------------------------------|
| Turing (tu10x)| EFI-side    | any pick, incl. all-off                           |
| Ampere (GA10x)| EFI-side    | explicit picks (all-off refused by the loader)    |
| Ada (AD10x)   | EFI-side    | in-OS ssdiag race - offered at end of build (below)|

## How to run

On the TARGET pc, in the folder holding the stick:

    powershell -ExecutionPolicy Bypass -File .\build-stick.ps1

It builds, asks what you want (TPC picks; on Ada: install the logon race?
run it now?), then prints the one-time enrollment steps below. From an
interactive prompt: `Set-ExecutionPolicy -Scope Process Bypass -Force`,
then `.\build-stick.ps1`.

## First boot (one-time, per build)

1. Suspend BitLocker if enabled: `Suspend-BitLocker -MountPoint C: -RebootCount 2`
2. Boot from the stick -> shim says "Verification failed: (0x1A)"
   (expected) -> press any key in the 10s window -> MokManager.
3. "Enroll hash from disk" -> `MOK_ENROLL_THIS_FILE_FROM_HASH.efi`
   (stick root - not a Get-FileHash value; MOK enrolls the PE image hash).
4. Shutdown -> set the one-time password -> reboot -> Enroll MOK ->
   enter the password.
5. Loader: Space/Enter within 30s to run the GPU transaction.
   (If the build wrote `\i_know_what_i_am_doing.txt`, the loader
   auto-runs after 5s instead - any key still aborts. Remove by
   deleting that file from the stick.)

## Flags (usually not needed)

| Flag                        | What it does                                             |
|-----------------------------|----------------------------------------------------------|
| -TpcUnlock SPEC             | skip the ask, arm SPEC (Turing: all-off ok; ga102: explicit positions only; Ada: refused -> warns) |
| -TpcMapOnly                 | just snapshot the TPC map to `\tpc-map.txt`              |
| -AdaOvr                     | run the Ada in-OS race once now (devid + UAC handled)    |
| -AdaOvrStartup              | install the Ada logon race (no build); see below         |
| -Family X                   | force a family (default localhost = auto-detect)         |
| -Channel stable / prerelease, -Tag vX.Y.Z | loader version (default pinned v2.3.0-rc6, fully verified; others sha256-verified via the release's SHA256SUMS) |
| -Check                      | print pinned vs latest loader versions, change nothing   |
| -Root G:\                   | build to a different volume                              |
| -Work DIR                   | downloads/cache location (default %TEMP%\nvuu-builder)   |
| -Label NAME                 | built volume name ('' = skip the rename)                 |
| -Ssdiag PATH                | override the map-snapshot binary                         |
| -PayloadVariant N           | skip the payload prompt, stage this variant directly (see below) |
| -AutoRun                    | write `\i_know_what_i_am_doing.txt` (auto-run at boot, no 30s wait); plain build offers this (default no) |

## Payload variants

A plain build ASKS which payload to use - a numbered offer per the
detected family (ga102: six / doors59, tu10x: doors328, ad102:
feat-reconf), Enter = keep the release default. No flag needed;
`-PayloadVariant N` just skips the prompt. The options are sha-pinned
experimental assets from the v2.3.0-rc-ampere-diag release (staged as
`v67-<family>-four-plm.bin`; rebuild and press Enter to restore the
release payload). Custom payloads print an expected PROVENANCE MISMATCH
warning at boot (fnv1a32 printed when documented) and continue.

| Family | Variant       | What it is |
|--------|---------------|------------|
| ga102  | `six`         | ampere-diag six-write (opens FEAT/D0/D8/E0, probes 0x821058) - first attempt, same role as default |
| ga102  | `doors59`     | 59-write all-gates fallback - the documented remedy when `loader.log` shows `TPC-EDIT: CHECK FAILED preflight` (GA102 chain simulation-validated; grammar field-proven on GA106) |
| tu10x  | `doors328`    | 328-write aggressive all-gates (TU102/TU104/TU106 only; never with `\tx-wdata-probe.txt`) |
| ad102  | `feat-reconf` | dual-gate SS+OVR payload + empty `\tx-ada-feat-only.txt` marker - the #369 Ada TPC route |

After a variant boot, check `loader.log` on the stick for the verdict
(`34 -> 36`-style TPC lines, no `ETpcEdit`).

## Ada TPC route (repo issue #369)

EFI-side tpc_unlock is refused on Ada; TPC recovery is in-OS:

- After a stick boot: `ssdiag --ovr-race --sync-wpr --select <devid>`
  (devid auto-read from WMI; builder pins ssdiag 0.9.13). Volatile -
  replay after every cold boot. Verified: AD107 28e1, 20->24 SM.
- Automatic instead: `build-stick.ps1 -AdaOvrStartup` (one-time, admin)
  installs SYSTEM task "NV-Unlock AdaOvr" (at logon, highest, no UAC) +
  `C:\ProgramData\NV-Unlock\{ssdiag.exe, ada-ovr.bat, ada-ovr.log}` +
  a startup-folder status bat. A plain Ada build offers this at the end
  (one y + one UAC). Verify via ada-ovr.log after the next stick boot.
- Removal (all three): `schtasks /Delete /TN "NV-Unlock AdaOvr" /F`,
  delete `C:\ProgramData\NV-Unlock`, delete the startup-folder bat.
- Payload caveat: the stick carries the default Ada payload
  (v67-ad102-four-plm.bin, RECONFIG open). Chips whose base recipe still
  refuses need the dual-gate v67-ad102-feat-reconf-open.bin + an empty
  `\tx-ada-feat-only.txt` marker - the builder now fetches + sha-verifies
  it: the build prompt offers it (pick feat-reconf when it appears), or
  rebuild with `-PayloadVariant feat-reconf` (issue #369). Linux
  equivalent: `diag-unlock.py --ovr-race`.

## Downloads + cache

Everything is fetched from the pinned repo (physicsdolphin/nv-uefi-unlocker
v2.3.0-rc6, plus pinned pe-sbat 0.1.0, commit-pinned cert maker, Ubuntu
shim deb, NVIDIA GSP source tarball, ssdiag 0.9.13), sha256-verified on
every run, cached in `%TEMP%\nvuu-builder\` (safe to keep or delete).
Only v2.3.0-rc6 is fully regression-tested; older tags predate the
Route B toolchain (builder warns).

## Updating

- Builder: single file - replace `build-stick.ps1` and re-run. `-Check`
  reports LOADER versions, not the builder's.
- Tools: delete `%TEMP%\nvuu-builder` to force re-download.
- New loader: prefer `-Tag`/`-Channel` over editing pins by hand.
- Known in-run patch: one line of the extracted `make-usbroot.ps1`
  (PS 5.1 on some systems rejects bare drive roots in New-Item);
  applied after the sha256 gate, re-applied every run, harmless
  elsewhere.