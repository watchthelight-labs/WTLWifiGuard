# How wifi-guard works

Two scripts share `pending.json` in the state folder, and the known-good set in `EFI/OC/wifi-lastgood/` on the EFI partition.

## stage.sh

Runs as the user, before the restart:

1. With `GUARD_REPO` set, refuses if that repo has uncommitted changes.
2. Mounts `GUARD_EFI_DEV` and checks for `EFI/OC/config.plist` under `GUARD_EFI_MOUNT`.
3. If there is no `EFI/OC/wifi-lastgood/` yet, copies the current kexts (`GUARD_KEXTS`) and `config.plist` there, into `wifi-lastgood.new/` first and renamed only when every copy worked (a failed copy stops the stage and leaves nothing behind). That's the known-good set. Later, the guard refreshes it after each pass.
4. Unless `--no-kexts`, copies each built kext in next to the live one as `<name>.kext.new`, deletes the live one and renames the new one into place, then prints its version and short sha256.
5. Backs up `config.plist` as `config.<label>.plist.bak`.
6. Rewrites `NVRAM > Add > 7C436110-AB2A-4BBB-A880-FE41995C9F82 > boot-args`: removes every token starting with one of `GUARD_BOOTARG_STRIP` and appends the attempt's tokens.
7. Writes `pending.json` and unmounts the partition:

```json
{
 "attempt": "test-07",
 "stage": "E",
 "iface": "en1",
 "boot_args": "mtkfe=native mtknativeif=1",
 "ssid": "My Network",
 "auto_reboots": 0,
 "repo_head": "",
 "staged_boot": 1792390000,
 "staged_session": "6F1C0E52-4B7A-4D0E-9A35-2C81D7B0E4F6",
 "staged_at": "2026-10-19 10:00:00 CEST"
}
```

`staged_boot` and `staged_session` are `kern.boottime` and `kern.bootsessionuuid` of the boot you staged in. `guard.sh` writes the same two for the boot under test (`started_boot`, `started_session`). The boot time is the wall clock minus the uptime, so it moves when the clock is corrected during a boot: by a second when network time arrives (seen on the Legion on 2026-11-10), by hours on a PC whose clock Windows keeps in local time. The id is made once per boot and stays, so the id decides. When one side has none (an attempt staged by an older version), two boot times within 10 seconds count as one boot.

## guard.sh

Runs as root at every boot (`RunAtLoad`), and once when `install.sh` loads it. It doesn't wait for a login. With no `pending.json` it exits. Otherwise:

| State | What the guard does |
|---|---|
| `result` is `pass`, `stuck` or `pass-after-rollback` | nothing, the attempt is finished |
| no `started_boot`, and `staged_boot` is this boot | staged in this very boot (the daemon ran at install): wait for the restart |
| `started_boot` is an earlier boot and no result | that boot never reached a decision (a panic you power-cycled, or a hang): roll back at once, or record `stuck` if it already restarted once |
| `result` is `rolled-back` | the rollback boot: check the criteria for up to 240 s, record `pass-after-rollback` or `stuck`. Never restarts |
| otherwise | the boot under test, below |

The guard writes `started_boot` and `started_session` and starts a `tcpdump` on the interface (DHCP, ARP, ICMP), which waits up to 2 minutes for the interface to appear. Then, every 5 s until the deadline, it checks the criteria.

### Criteria

In order, the first failure is the reason:

1. `GUARD_CORE_ID` in `kextstat`.
2. From stage B: `GUARD_NATIVE_ID` in `kextstat`.
3. `ipconfig getifaddr <iface>` returns an address.
4. A default route on the interface in `netstat -rn`, scoped or not. Until the IO80211 family sees an association, the Wi-Fi service only gets an interface-scoped default (`UGScIg`), which `route get default` doesn't report.
5. The gateway answers one ping, sent out of that interface.
6. Stage E: a default route on the interface without the `I` (interface-scoped) flag. Without it configd ranks the service Never and apps get no internet (no Wi-Fi service, or a captive portal).
7. Stages D and E: `ipconfig getsummary` shows an SSID, or `networksetup -getairportnetwork` reports a current network.

While it waits, at stages D and E it asks macOS to join `GUARD_SSID` with `networksetup -setairportnetwork` every 20 s until an SSID shows up. At stage E, once the interface is listed as a Wi-Fi hardware port, it removes any Ethernet network service still bound to that interface and runs `networksetup -detectnewhardware`, once per boot. A driver that first published the interface as Ethernet leaves such a service behind in `preferences.plist`, and it blocks the Wi-Fi one.

### Pass

`result: pass`, then:

- stages A, D, E: capture to `<label>-pass/`, then copy the live kexts and `config.plist` into `wifi-lastgood/`;
- stages B, C: wait `WIFI_GUARD_LINGER` (60 s) so the Wi-Fi menu issues scans, capture, put the known-good set back, `auto_reboots + 1`, restart. The next boot sees `pass` and does nothing.

### Rollback

1. Mount the EFI partition.
2. No `wifi-lastgood/` (and no `wifi-lastgood.old/`, which is used when it is the only one left): `stuck`, no restart.
3. For each kext in `GUARD_KEXTS` that the known-good set has: copy it in as `<name>.kext.rollback-tmp`, delete the live one, rename. A crash halfway leaves either the old or the new kext, never half of one.
4. Copy the known-good `config.plist` over the live one.
5. Capture to `<label>-rollback/`, unmount, `result: rolled-back` with the reason, `auto_reboots + 1`, restart.

In a dry run (`WIFI_GUARD_DRY=1`) the "EFI partition" is a fresh temporary folder, there is no packet capture, no join request is sent and no network service is removed (the log says what would be), the known-good set isn't refreshed after a pass, nothing restarts, and `pending.json` and the captures are temporary copies (unless `WIFI_GUARD_PENDING` names a file).

## What root trusts

The guard runs as root at boot, so it reads only what root owns. It sources the config only when the file and every folder above it are owned by root and not writable by anyone else. `pending.json` and the state folder belong to the user, so the guard checks that they are plain files and folders (no links) owned by the user or root, and it writes by making a new file and renaming it over the old one. It never writes, copies or chowns by name inside the state folder otherwise: each capture, the packet capture included, is written in a folder only root can reach and handed over at the end by a copy that runs as the user, into a folder the user's own `mkdir` made, so a folder or link swapped in meanwhile only gets files the user could write anyway. If the state folder is missing it is created as the user, so root leaves no `~/.cache` behind. The EFI partition counts as mounted only when `EFI/OC` is there, and the known-good set is built next to the old one and swapped in only when every copy worked. If the swap fails half way, the old set is moved back. If the Mac stops between the two renames, the set is left as `wifi-lastgood.old`: the rollback and `stage.sh` use it from there. Every command that talks to the driver, the network or the disk has a time limit, so a stuck driver cannot keep the rollback from running. `stage.sh` writes `staged_boot` into `pending.json`; a guard run in that same boot (the install does one) leaves the attempt alone, because the staged kexts have not booted yet.

## Why it doesn't ask a person

A broken Wi-Fi build is visible from inside the machine: no lease, no gateway, no association. The guard can judge it alone, which matters because the person may be away and the thing that would normally fix it remotely is the network that just broke. Its GPU counterpart, gpu-guard, can't do that: a frozen panel looks fine from inside, so there a person has to say Good.
