#!/bin/bash
# <wtl> project: wifi-guard | file: stage.sh | author: watchthelight </wtl>
# Stage a Wi-Fi boot attempt on the OpenCore EFI partition for the guard (guard.sh) and record it. Run as the user
# named in GUARD_USER (not with sudo: it calls sudo itself and asks for the password once on a terminal):
#   ./stage.sh test-07 B "mtkfe=native mtknativeif=1" [<dir with the built kexts> | --no-kexts]
# The first argument is a free-form label for the attempt (it names the capture folders). Without a terminal the
# password is read from the first line of stdin and handed to sudo -S; it is kept in a shell variable only, never
# written to a file or printed.
# What it does, in order: mounts GUARD_EFI_DEV; keeps the current kexts (GUARD_KEXTS) and config.plist as the
# known-good set in EFI/OC/wifi-lastgood/ (only when none is there yet: the guard refreshes it after a pass); copies
# the freshly built kexts (from the given dir, or GUARD_KEXT_SRC) unless --no-kexts; rewrites the GUARD_BOOTARG_STRIP
# tokens of the config.plist boot-args to the given ones (a config.<attempt>.plist.bak is kept beside it; the newest
# one only, the older ones are removed); writes pending.json. It does not reboot. If a step fails after the EFI was
# changed, it puts the known-good set back and removes pending.json, so the EFI never holds a staged build that no
# guard knows about.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
CONF=${WIFI_GUARD_CONF:-}
[ -n "$CONF" ] || { CONF=$ROOTDIR/Library/Application\ Support/wifi-guard/wifi-guard.conf; [ -f "$CONF" ] || CONF=$ROOTDIR/usr/local/etc/wifi-guard.conf; }
[ -f "$CONF" ] && . "$CONF"
ID=${1:?attempt label}; STAGE=${2:?stage A..E}; ARGS=${3:?the boot-arg tokens for this attempt}; KSRC=${4:-}
case $ID in ''|.*|*[!A-Za-z0-9._-]*) echo "FAIL: the attempt label may have only letters, digits, . _ - (it names folders)"; exit 1 ;; esac
case $STAGE in A|B|C|D|E) ;; *) echo "FAIL: the stage is A, B, C, D or E"; exit 1 ;; esac
REPO=${GUARD_REPO:-}; S=${WIFI_GUARD_STATE:-${GUARD_STATE_DIR:-$HOME/.cache/wifi-guard}}; mkdir -p "$S"
EFI_DEV=${GUARD_EFI_DEV:?set GUARD_EFI_DEV in $CONF}; EFI_MOUNT=${GUARD_EFI_MOUNT:?set GUARD_EFI_MOUNT in $CONF}
KEXTS=${GUARD_KEXTS:-MtkWlan.kext MtkWlanNative.kext}
SRC_TPL=${GUARD_KEXT_SRC:-$PWD/{name\}.kext}
[ -n "$KSRC" ] && [ "$KSRC" != "--no-kexts" ] && SRC_TPL="$(cd "$KSRC" && pwd)/{name}.kext"
STRIP=${GUARD_BOOTARG_STRIP:-mtkfe= mtknativeif= mtknative= mtknativedelay=}
STRIP_RE="^($(echo "$STRIP" | tr -s ' ' '|' | sed -E 's/^\|//; s/\|$//'))"
if [ -t 0 ]; then
  sudo -v
  sudo_() { sudo "$@"; }
else
  read -r PW
  sudo_() { printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
fi
if [ -n "$REPO" ] && [ -n "$(git -C "$REPO" status --porcelain | grep -v '^??')" ]; then echo "REFUSED: uncommitted changes in $REPO"; exit 2; fi
sudo_ diskutil mount "$EFI_DEV" >/dev/null 2>&1 || true
OC=$EFI_MOUNT/EFI/OC
[ -f "$OC/config.plist" ] || { echo "FAIL: $EFI_DEV not mounted at $EFI_MOUNT"; exit 1; }
PB=${GUARD_PLISTBUDDY:-/usr/libexec/PlistBuddy}
LG=$OC/wifi-lastgood
# a refresh by the guard that was cut short leaves the known-good set as wifi-lastgood.old: put it back, do not record the current files
if [ ! -d "$LG" ] && [ -d "$LG.old" ]; then sudo_ mv "$LG.old" "$LG" && echo "known-good set put back from $LG.old"; fi
if [ ! -d "$LG" ]; then
  # built beside the final name and renamed when every copy worked, so a full ESP never leaves a part set that the
  # next run (and a later rollback) would take for the known-good one
  rc=0
  sudo_ rm -rf "$LG.new"
  sudo_ mkdir -p "$LG.new/Kexts" || rc=1
  for k in $KEXTS; do [ "$rc" = 0 ] && { sudo_ cp -Rp "$OC/Kexts/$k" "$LG.new/Kexts/$k" || rc=1; }; done
  [ "$rc" = 0 ] && { sudo_ cp "$OC/config.plist" "$LG.new/config.plist" || rc=1; }
  [ "$rc" = 0 ] && { sudo_ mv "$LG.new" "$LG" || rc=1; }
  if [ "$rc" != 0 ]; then sudo_ rm -rf "$LG.new"; echo "FAIL: could not record the known-good set in $LG (no space left on the EFI partition, or a kext is missing). Nothing was staged."; exit 1; fi
  echo "lastgood set recorded from the current EFI files"
fi
# From here on the EFI changes. A failure in any step puts the known-good set back and removes pending.json.
CHANGED=0
undo() {
  local rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ] && [ "$CHANGED" = 1 ]; then
    echo "FAILED (exit $rc): putting the known-good set back on the EFI partition"
    for k in $KEXTS; do
      [ -d "$LG/Kexts/$k" ] || continue
      sudo_ rm -rf "$OC/Kexts/$k.new"
      sudo_ cp -Rp "$LG/Kexts/$k" "$OC/Kexts/$k.new" && sudo_ rm -rf "$OC/Kexts/$k" && sudo_ mv "$OC/Kexts/$k.new" "$OC/Kexts/$k" || echo "COULD NOT RESTORE $k: copy it back from $LG/Kexts by hand"
    done
    sudo_ rm -f "$OC/config.plist.rollback-tmp"
    sudo_ cp "$LG/config.plist" "$OC/config.plist.rollback-tmp" && sudo_ mv "$OC/config.plist.rollback-tmp" "$OC/config.plist" || { sudo_ rm -f "$OC/config.plist.rollback-tmp"; echo "COULD NOT RESTORE config.plist: copy $LG/config.plist back by hand"; }
    rm -f "$S/pending.json"
  fi
  exit "$rc"
}
trap undo EXIT
if [ "$KSRC" != "--no-kexts" ]; then
  for kx in $KEXTS; do
    k=${kx%.kext}
    SRC=${SRC_TPL//\{name\}/$k}
    [ -d "$SRC" ] || { echo "FAIL: no build at $SRC"; exit 1; }
    CHANGED=1
    sudo_ rm -rf "$OC/Kexts/$k.kext.new"
    sudo_ cp -Rp "$SRC" "$OC/Kexts/$k.kext.new"
    sudo_ rm -rf "$OC/Kexts/$k.kext"
    sudo_ mv "$OC/Kexts/$k.kext.new" "$OC/Kexts/$k.kext"
    echo "$k.kext <- $SRC ($($PB -c 'Print :CFBundleVersion' "$SRC/Contents/Info.plist"), sha $(shasum -a 256 "$SRC/Contents/MacOS/$k" | cut -c1-12))"
  done
fi
CHANGED=1
# one backup per attempt, and only the newest few: the ESP is small
BAK=$OC/config.$(echo "$ID" | tr 'A-Z' 'a-z').plist.bak
sudo_ cp "$OC/config.plist" "$BAK"
for old in $(ls -t "$OC"/config.*.plist.bak 2>/dev/null | tail -n +$((${GUARD_KEEP_BAK:-3} + 1))); do sudo_ rm -f "$old"; done
KEY=':NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args'
# a missing key or a boot-args made only of stripped tokens is normal input, not an error
if OLD=$($PB -c "Print $KEY" "$OC/config.plist" 2>/dev/null); then HAVE_KEY=1; else OLD=""; HAVE_KEY=0; fi
NEW=$(echo "$OLD" | tr ' ' '\n' | { grep -vE "$STRIP_RE" || true; } | tr '\n' ' ' | sed -E 's/ +$//')
NEW="$NEW $ARGS"
NEW=${NEW# }
if [ "$HAVE_KEY" = 1 ]; then sudo_ "$PB" -c "Set $KEY $NEW" "$OC/config.plist"; else sudo_ "$PB" -c "Add $KEY string $NEW" "$OC/config.plist"; fi
echo "boot-args: $($PB -c "Print $KEY" "$OC/config.plist")"
sync
${GUARD_PYTHON:-/usr/bin/python3} - "$ID" "$STAGE" "$ARGS" "$S/pending.json" "$REPO" "${GUARD_IFACE:-en1}" "${WIFI_GUARD_SSID:-${GUARD_SSID:-}}" <<'PY'
import json, sys, time, subprocess
aid, stage, args, path, repo, iface, ssid = sys.argv[1:8]
head = subprocess.run(["git", "-C", repo, "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip() if repo else ""
boot = subprocess.run(["sysctl", "-n", "kern.boottime"], capture_output=True, text=True).stdout.split("sec = ")[1].split(",")[0]
session = subprocess.run(["sysctl", "-n", "kern.bootsessionuuid"], capture_output=True, text=True).stdout.strip()   # stays when the clock is corrected
json.dump({"attempt": aid, "stage": stage, "iface": iface, "boot_args": args, "ssid": ssid, "auto_reboots": 0, "repo_head": head,
           "staged_boot": int(boot), "staged_session": session, "staged_at": time.strftime("%Y-%m-%d %H:%M:%S %Z")}, open(path, "w"), indent=1)
print(f"pending {aid} stage {stage} recorded in {path}" + (f" (repo {head})" if head else ""))
PY
CHANGED=0
sudo_ diskutil unmount "$EFI_DEV" >/dev/null 2>&1 || true
echo "staged $ID: restart the Mac to run it"
