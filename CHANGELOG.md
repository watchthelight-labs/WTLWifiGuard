# Changelog

## Unreleased

Not run on hardware yet: the guard, `stage.sh` and the installer have only been run with stub commands and a fake root folder (`tests/run.sh`).

- The guard and its config now live in `/Library/Application Support/wifi-guard/`, a folder only root writes. 0.1.x put them in `/usr/local/bin` and `/usr/local/etc`, which belong to the user on an Intel Mac with Homebrew, so a user could change what root runs. The guard sources a config only when root owns it and every folder above it. Running `sudo ./install.sh` again upgrades: it moves a root-owned old config over, removes the old guard and reloads the daemon. Not run on hardware.
- The guard checks `pending.json` and the state folder (no links, owned by the user or root), refuses a bad attempt label, stage or interface name, and rewrites files by renaming a new one over the old.
- `stage.sh` builds the first `wifi-lastgood` beside the final name and renames it when every copy worked, so a full EFI partition no longer leaves a part set that a later rollback would use. The guard writes `pending.json` through the open file, so a swapped temporary name is never chowned or chmoded. Not run on hardware.
- Root no longer creates `~/.cache`: the state folder is made as the user, and nothing is made when no attempt is pending (a dry run makes nothing either). Root also no longer writes, copies or chowns by name inside the state folder: each capture, the packet capture included, is written in a folder only root can reach and handed over by a copy that runs as the user, into a folder the user's own `mkdir` made.
- Every diagnostic command has a time limit and the capture has a budget, so a wedged driver cannot hold up the rollback.
- A guard run in the boot where an attempt was staged (the install starts one) leaves it alone until the restart; before, it could judge the old kexts and promote the untested set.
- The EFI partition counts as mounted only when `EFI/OC` is there. The known-good set is refreshed through a new folder and swapped in only when every copy worked; if the swap fails half way the old set is moved back, and a rollback or `stage.sh` uses `wifi-lastgood.old` when a cut-short refresh left only that. A failed mount no longer writes into a folder on the boot volume.
- `stage.sh` no longer stops half way when `boot-args` held only tokens it strips, or the key was missing. If a step fails after the EFI changed, it puts the known-good set back and removes `pending.json`. It keeps the newest three `config.<label>.plist.bak` files.
- The dry run works on a copy of `pending.json` and a temporary capture folder and leaves the real ones alone. At stages D and E it no longer asks macOS to join the network or removes a network service; it logs what it would do.
- The guard writes its log only when the log folder belongs to root and sits in a folder that only root can change (or that is sticky, like `/Users/Shared`), and not into a `wifi-guard.log` or packet capture that is a link or has a second name. It refuses to run when the boot time cannot be read. A trailing slash on the log folder name does not skip the check on the folder that holds it. `install.sh` removes such links from the log folder and no longer makes `/usr/local/bin`.
- A rollback, and the undo in `stage.sh`, copy the known-good `config.plist` to a temporary name and rename it over the live file, like the kexts, so a copy that stops half way cannot leave a cut-off `config.plist` on the EFI partition.
- The guard tells one boot from another by `kern.bootsessionuuid`, which is made once per boot. It used to compare `kern.boottime` for equality, and that value moves when the clock is corrected (one second apart within one boot on the Legion, 2026-11-10). A second run of the guard in the same boot could then roll a good boot back, or judge an attempt before its restart and promote the untested set. Without an id on both sides the boot times have to agree within 10 seconds.
- Documentation: the clone folder is `WTLWifiGuard`; the uninstall list names the files left on the EFI partition and in `/Users/Shared`.
- Tests: `bash tests/run.sh` runs the scripts against stub commands and a fake root folder, on Linux or macOS.

## 0.1.0 (2026-10-19)

- First public release. `stage.sh` puts a Wi-Fi kext build and its boot-args on the OpenCore EFI partition and keeps the known-good set; the `org.watchthelight.wifi-guard` LaunchDaemon checks kexts, lease, gateway and (stages D and E) association, and rolls back and restarts once when they fail.
- Settings in `/usr/local/etc/wifi-guard.conf`; defaults fit the MT7925 drivers MtkWlan and MtkWlanNative.
- `stage.sh` asks for the sudo password on a terminal, or reads it from stdin without one.
- Dry run mode (`WIFI_GUARD_DRY=1`) that restores into a temporary folder.
