#!/bin/bash
# <wtl> project: wifi-guard | file: install.sh | author: watchthelight </wtl>
# Install the Wi-Fi boot guard: sudo ./install.sh (from this folder, as the user who will stage the attempts).
# The guard and its config go to /Library/Application Support/wifi-guard/, a folder only root writes (0.1.x put them in
# /usr/local/bin and /usr/local/etc, which belong to the user on an Intel Mac with Homebrew). Writes wifi-guard.conf
# with GUARD_USER set to that user if there is none yet. Running it again upgrades: it moves a 0.1.x config over (only
# when root owned it and its folders), removes the old guard and config, and reloads the daemon.
# Undo:
#   sudo launchctl bootout system/org.watchthelight.wifi-guard
#   sudo rm /Library/LaunchDaemons/org.watchthelight.wifi-guard.plist
#   sudo rm -r "/Library/Application Support/wifi-guard" /Users/Shared/wifi-guard
#   sudo rm -f /usr/local/bin/wifi-guard /usr/local/etc/wifi-guard.conf      # only left over from 0.1.x
# It leaves what stage.sh put on the EFI partition (mount it first): EFI/OC/wifi-lastgood (the known-good set; delete it
# only when you no longer want the guard's rollback) and EFI/OC/config.*.plist.bak. ~/.cache/wifi-guard holds pending.json.
set -e
cd "$(dirname "$0")"
. ./lib.sh
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
APP="$ROOTDIR/Library/Application Support/wifi-guard"
CONF=$APP/wifi-guard.conf
OLDCONF=$ROOTDIR/usr/local/etc/wifi-guard.conf
LOGDIR=$ROOTDIR/Users/Shared/wifi-guard
for d in "$APP" "$LOGDIR"; do
  [ ! -L "$d" ] || { echo "refusing: $d is a symbolic link"; exit 1; }
  mkdir -p "$d"
  # the daemon writes its log and reads its config here: root's folder, whoever made it first
  chown root:wheel "$d"; chmod 755 "$d"
done
# a link, or a second name for another file, left in the log folder from before root owned it would make the daemon (or
# launchd, for the .out file) write to that other file: take such names out (rm removes the name, never the file behind it)
for f in "$LOGDIR"/*; do
  if [ -L "$f" ] || { [ -f "$f" ] && ! one_name "$f"; }; then rm -f "$f"; echo "removed $f (a link, or a file with a second name)"; fi
done
if [ ! -f "$CONF" ]; then
  if [ -f "$OLDCONF" ] && trusted "$OLDCONF"; then
    cp "$OLDCONF" "$CONF"; rm -f "$OLDCONF"
    echo "moved $OLDCONF to $CONF"
  else
    [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] || { echo "run with sudo from the user account that stages the attempts, or write $CONF first (see wifi-guard.conf.example)"; exit 1; }
    sed "s/^GUARD_USER=.*/GUARD_USER=$SUDO_USER/" wifi-guard.conf.example > "$CONF"
    echo "wrote $CONF (GUARD_USER=$SUDO_USER)"
    [ ! -e "$OLDCONF" ] || echo "NOT copied: $OLDCONF (a user can write it or a folder above it, so the guard would not trust it). Read it, and put the settings you want into $CONF yourself, then delete it."
  fi
  chown root:wheel "$CONF"; chmod 644 "$CONF"
fi
install -m 755 -o root -g wheel guard.sh "$APP/guard.sh"
install -m 644 -o root -g wheel org.watchthelight.wifi-guard.plist "$ROOTDIR/Library/LaunchDaemons/org.watchthelight.wifi-guard.plist"
[ ! -e "$ROOTDIR/usr/local/bin/wifi-guard" ] || UPGRADED=1
rm -f "$ROOTDIR/usr/local/bin/wifi-guard"   # the 0.1.x guard, no longer run
launchctl bootout system/org.watchthelight.wifi-guard 2>/dev/null || true
launchctl bootstrap system "$ROOTDIR/Library/LaunchDaemons/org.watchthelight.wifi-guard.plist"
[ -z "${UPGRADED:-}" ] || echo "upgraded from 0.1.x: the guard needs GUARD_EFI_DEV and GUARD_EFI_MOUNT in $CONF (copy them from the old config if it was not moved), and an attempt that is still pending from before should be finished or cleared first."
