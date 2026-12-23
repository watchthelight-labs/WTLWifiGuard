#!/bin/bash
# <wtl> project: wifi-guard | file: guard.sh | author: watchthelight </wtl>
# Boot-time Wi-Fi guard (LaunchDaemon org.watchthelight.wifi-guard, root). stage.sh records an attempt in pending.json
# before the reboot; this script waits for the attempt's Wi-Fi criteria and, when they are not met, puts the last
# known-good Wi-Fi kexts and config.plist back on the OpenCore EFI partition and restarts. One automatic restart at
# most: a failure after the rollback boot is recorded as "stuck" and left for a person.
#   WIFI_GUARD_DRY=1 guard.sh      restores into a temp folder, never reboots, sends no join request (the dry run before the first real attempt);
#                                  the attempt file and the captures are temporary unless WIFI_GUARD_PENDING=<file> names another
# Settings: /Library/Application Support/wifi-guard/wifi-guard.conf (WIFI_GUARD_CONF=<file> for another one), see
# wifi-guard.conf.example. The guard runs as root and sources a config only when root owns it and every folder above it.
set -u
ROOTDIR=${GUARD_ROOT:-}
# --- trust checks ---
TRUST_UID=${GUARD_TRUST_UID:-0}
# own_ok PATH: not a link, owned by root, not writable by group or others
own_ok() {
  local s
  [ ! -L "$1" ] && [ -e "$1" ] || return 1
  s=$(ls -ldn -- "$1" 2>/dev/null | awk '{print substr($1,1,10), $3}')
  [ "${s##* }" = "$TRUST_UID" ] || return 1
  case ${s%% *} in ?????w*|????????w*) return 1 ;; esac
  return 0
}
# trusted PATH: PATH and every folder above it (down to GUARD_ROOT) pass own_ok. A root daemon runs or reads only such files.
trusted() {
  local p=$1
  case $p in /*) ;; *) return 1 ;; esac
  while [ -n "$p" ] && [ "$p" != / ] && [ "$p" != "$ROOTDIR" ]; do
    own_ok "$p" || return 1
    p=${p%/*}
  done
  return 0
}
# parent_ok PATH: the folder PATH sits in cannot be used to rename or replace it: not a link, owned by root, and either
# sticky (like /Users/Shared) or not writable by group or others
parent_ok() {
  local d s
  d=$1; while [ "${d%/}" != "$d" ] && [ -n "${d%/}" ]; do d=${d%/}; done
  d=${d%/*}; [ -n "$d" ] || d=/
  [ ! -L "$d" ] && [ -d "$d" ] || return 1
  s=$(ls -ldn -- "$d" 2>/dev/null | awk '{print substr($1,1,10), $3}')
  [ "${s##* }" = "$TRUST_UID" ] || return 1
  case ${s%% *} in ?????????[tT]) return 0 ;; esac
  case ${s%% *} in ?????w*|????????w*) return 1 ;; esac
  return 0
}
# one_name FILE: a plain file with a single name (a second name is a hard link: a write or a chmod would reach the other file)
one_name() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(ls -ldn -- "$1" 2>/dev/null | awk '{print $2}')" = 1 ]; }
# --- end trust checks ---
APP=$ROOTDIR/Library/Application\ Support/wifi-guard
CONF=${WIFI_GUARD_CONF:-}
[ -n "$CONF" ] || { CONF=$APP/wifi-guard.conf; [ -e "$CONF" ] || CONF=$ROOTDIR/usr/local/etc/wifi-guard.conf; }   # the second is where 0.1.x put it
if [ -e "$CONF" ]; then
  if trusted "$CONF"; then . "$CONF"; else echo "wifi-guard: ignoring $CONF: it, or a folder above it, is not owned by root or can be written by others" >&2; fi
fi
USER_NAME=${GUARD_USER:-}
[ -n "$USER_NAME" ] || { echo "wifi-guard: GUARD_USER is not set in a root-owned $APP/wifi-guard.conf" >&2; exit 1; }
HOME_DIR=$(dscl . -read "/Users/$USER_NAME" NFSHomeDirectory 2>/dev/null | awk '{print $2}'); [ -n "$HOME_DIR" ] || HOME_DIR=/Users/$USER_NAME
USER_UID=$(id -u "$USER_NAME" 2>/dev/null)
S=${WIFI_GUARD_STATE:-${GUARD_STATE_DIR:-$HOME_DIR/.cache/wifi-guard}}
P=${WIFI_GUARD_PENDING:-$S/pending.json}
LOGDIR=${GUARD_LOG_DIR:-/Users/Shared/wifi-guard}
DRY=${WIFI_GUARD_DRY:-0}
TIMEOUT=${WIFI_GUARD_TIMEOUT:-240}
EFI_DEV=${GUARD_EFI_DEV:-}
EFI_MOUNT=${GUARD_EFI_MOUNT:-}
# the kexts under test: KEXTS are swapped as a set; CORE_ID must be loaded at every stage, NATIVE_ID from stage B on
KEXTS=${GUARD_KEXTS:-MtkWlan.kext MtkWlanNative.kext}
CORE_ID=${GUARD_CORE_ID:-org.watchthelight.MtkWlan}
NATIVE_ID=${GUARD_NATIVE_ID:-org.watchthelight.MtkWlanNative}
DMESG_GREP=${GUARD_DMESG_GREP:-mtk}
CMDT=${GUARD_CMD_TIMEOUT:-20}              # seconds any one diagnostic command may take
LOGT=${GUARD_LOG_TIMEOUT:-90}              # seconds for a unified-log query or system_profiler, which can be slow
DISKT=${GUARD_DISK_TIMEOUT:-60}            # seconds for diskutil
CAPBUDGET=${GUARD_CAPTURE_BUDGET:-120}     # seconds for a whole capture; what is left over is skipped and noted
if [ -n "${GUARD_PATH:-}" ]; then PATH=$GUARD_PATH; fi   # the tests' stub folder; a LaunchDaemon keeps the PATH launchd gives it
# /usr/local/bin counts only when root owns it (with Homebrew on an Intel Mac it belongs to the user)
case ":$PATH:" in *:/usr/local/bin:*) trusted "$ROOTDIR/usr/local/bin" || PATH=$(echo "$PATH" | sed -E 's#(^|:)/usr/local/bin(:|$)#\1\2#; s#::#:#g; s#^:##; s#:$##') ;; esac
export PATH
PY=${GUARD_PYTHON:-/usr/bin/python3}
TD=$(mktemp -d "${TMPDIR:-/tmp}/wifi-guard.XXXXXX") || exit 1
trap 'rm -rf "$TD"' EXIT

# run_t SECS cmd args...: run under a time limit (macOS has no timeout command); 124 when it was killed
run_t() {
  local t=$1 p n=0; shift
  "$@" </dev/null & p=$!
  while kill -0 "$p" 2>/dev/null; do
    [ "$n" -lt $((t * 5)) ] || { kill -9 "$p" 2>/dev/null; return 124; }
    sleep 0.2; n=$((n + 1))
  done
  wait "$p"
}
# tcap SECS cmd args...: run_t with stdout and stderr taken from files, so a command that hangs cannot keep a pipe open
tcap() {
  local t=$1 o e rc; shift
  o=$(mktemp "$TD/o.XXXXXX") && e=$(mktemp "$TD/e.XXXXXX") || return 125
  run_t "$t" "$@" >"$o" 2>"$e"; rc=$?
  cat "$o"; cat "$e" >&2; rm -f "$o" "$e"; return $rc
}
# the commands that talk to the driver, the network stack or the disk, each under a time limit
kextstat() { tcap "$CMDT" command kextstat "$@"; }
ioreg() { tcap "$CMDT" command ioreg "$@"; }
dmesg() { tcap "$CMDT" command dmesg "$@"; }
ifconfig() { tcap "$CMDT" command ifconfig "$@"; }
netstat() { tcap "$CMDT" command netstat "$@"; }
arp() { tcap "$CMDT" command arp "$@"; }
ipconfig() { tcap "$CMDT" command ipconfig "$@"; }
networksetup() { tcap "$CMDT" command networksetup "$@"; }
system_profiler() { tcap "$LOGT" command system_profiler "$@"; }
wdutil() { tcap "$CMDT" command wdutil "$@"; }
logshow() { tcap "$LOGT" command log show "$@"; }
diskutil() { tcap "$DISKT" command diskutil "$@"; }

# the guard's own log, only in a folder that root owns (a user-made link there would make root write somewhere else)
LOGF=""
if { [ -d "$LOGDIR" ] || mkdir -p "$LOGDIR" 2>/dev/null; } && own_ok "$LOGDIR" && parent_ok "$LOGDIR" && [ ! -L "$LOGDIR/wifi-guard.log" ] \
   && { [ ! -e "$LOGDIR/wifi-guard.log" ] || one_name "$LOGDIR/wifi-guard.log"; }; then
  LOGF=$LOGDIR/wifi-guard.log; [ -e "$LOGF" ] || : > "$LOGF"; chmod 644 "$LOGF" 2>/dev/null
fi
log() { local m; m="$(date '+%F %T') $*"; echo "$m"; [ -z "$LOGF" ] || echo "$m" >> "$LOGF"; return 0; }
[ -n "$LOGF" ] || echo "wifi-guard: $LOGDIR is missing, not owned by root, in a folder others can change, or its log is a link or has a second name; not writing a log file" >&2

# the state folder is the user's (stage.sh writes pending.json there). Root reads from it, and writes only by renaming a
# new file over the old one or into a folder it just made, so a link planted there is replaced, never followed.
state_ok() {
  local s
  [ -d "$S" ] && [ ! -L "$S" ] || return 1
  s=$(ls -ldn -- "$S" 2>/dev/null | awk '{print substr($1,1,10), $3}')
  [ "${s##* }" = "$USER_UID" ] || [ "${s##* }" = "$TRUST_UID" ] || return 1
  case ${s%% *} in ?????w*|????????w*) return 1 ;; esac
}
pending_ok() {
  local s
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  s=$(ls -ldn -- "$1" 2>/dev/null | awk '{print substr($1,1,10), $3}')
  [ "${s##* }" = "$USER_UID" ] || [ "${s##* }" = "$TRUST_UID" ] || return 1
  case ${s%% *} in ?????w*|????????w*) return 1 ;; esac
}
if [ ! -f "$P" ]; then log "no pending attempt"; exit 0; fi
# as_user CMD...: run as the user (plain when the guard does not run as root)
as_user() { if [ "$(id -u)" = 0 ]; then sudo -u "$USER_NAME" "$@"; else "$@"; fi; }
if [ ! -d "$S" ] && [ "$DRY" != 1 ]; then
  # as the user, so that a missing ~/.cache is not left behind owned by root
  as_user mkdir -p "$S" 2>/dev/null
fi
{ [ "$DRY" = 1 ] && [ ! -d "$S" ]; } || state_ok || { log "REFUSED: state folder $S is not a plain folder of $USER_NAME (a link, someone else's, or writable by others)"; exit 1; }
pending_ok "$P" || { log "REFUSED: $P is not a plain file of $USER_NAME or root, or is writable by others"; exit 1; }
[ -n "$EFI_DEV" ] && [ -n "$EFI_MOUNT" ] || { log "GUARD_EFI_DEV and GUARD_EFI_MOUNT must be set in $APP/wifi-guard.conf"; exit 1; }
# a dry run must never write started_boot or a result into the real pending file, nor a capture into the real state folder
W=$S
if [ "$DRY" = 1 ]; then
  W=$TD/work; mkdir "$W"
  if [ -z "${WIFI_GUARD_PENDING:-}" ]; then T=$TD/pending.json; cp "$P" "$T"; P=$T; log "DRY: working on a copy ($P), the captures go to $W"; fi
fi
BOOT=$(sysctl -n kern.boottime | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
case $BOOT in ''|*[!0-9]*) log "REFUSED: cannot read the boot time (sysctl kern.boottime); no decision is made without it"; exit 1 ;; esac
# kern.boottime is the wall clock minus the uptime, so it moves whenever the clock is corrected: by a second when network
# time arrives, by hours on a PC whose clock Windows keeps in local time. kern.bootsessionuuid is made once per boot and
# stays. Both are recorded; the id decides when both sides have one, else the times have to agree within 10 seconds.
SESSION=$(sysctl -n kern.bootsessionuuid 2>/dev/null)
is_id() { case ${1:-} in *[!0-9A-Fa-f-]*) return 1 ;; ????????-????-????-????-????????????) return 0 ;; *) return 1 ;; esac; }
is_id "$SESSION" || SESSION=""
# same_boot TIME ID: was this recorded in the boot that runs now?
same_boot() {
  if [ -n "$SESSION" ] && is_id "${2:-}"; then [ "$2" = "$SESSION" ]; return; fi
  case ${1:-} in ''|*[!0-9]*) return 1 ;; esac
  [ "$(( $1 > BOOT ? $1 - BOOT : BOOT - $1 ))" -le 10 ]
}
field() { $PY -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); print(v if not isinstance(v,bool) else int(v))' "$P" "$1"; }
# setfield KEY JSON: the file is rewritten as a new file and renamed over the old one (same owner), so a link is replaced, not followed
setfield() { $PY - "$P" "$1" "$2" <<'EOF'
import json, os, sys, tempfile
p, k, v = sys.argv[1:4]
d = json.load(open(p))
try: v = json.loads(v)
except Exception: pass
d[k] = v
st = os.lstat(p)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(p)), prefix=".gg.")
# on the open descriptor, never by name: the folder is the user's, who could swap the name for a link between the steps
try: os.fchown(fd, st.st_uid, st.st_gid)
except OSError: pass
os.fchmod(fd, 0o644)
with os.fdopen(fd, "w") as f: json.dump(d, f, indent=1)
os.replace(tmp, p)
EOF
}
ATTEMPT=$(field attempt); STAGE=$(field stage); IFACE=$(field iface); [ -n "$IFACE" ] || IFACE=${GUARD_IFACE:-en1}
case $ATTEMPT in ''|.*|*[!A-Za-z0-9._-]*) log "REFUSED: the attempt id in $P is empty or has characters other than letters, digits, . _ -"; exit 1 ;; esac
case $STAGE in A|B|C|D|E) ;; *) log "REFUSED: the stage in $P is not A to E"; exit 1 ;; esac
case $IFACE in ''|*[!A-Za-z0-9]*) log "REFUSED: the interface name in $P has characters other than letters and digits"; exit 1 ;; esac
SSID=$(field ssid); [ -n "$SSID" ] || SSID=${GUARD_SSID:-}   # the network stages D/E ask macOS to join
REBOOTS=$(field auto_reboots); case $REBOOTS in ''|*[!0-9]*) REBOOTS=0 ;; esac
STARTED=$(field started_boot); RESULT=$(field result); STAGED_BOOT=$(field staged_boot)
STARTED_ID=$(field started_session); STAGED_ID=$(field staged_session)

# give_back: the capture is written in a folder only root can reach (CAP) and handed over at the end by a copy that runs as
# the user, into the folder the user made for it (CAPDEST). Root never writes, copies or chowns by name in the user's folder,
# so nothing there (a renamed folder, a link, a hard link) can redirect it.
give_back() {
  [ -n "${CAP:-}" ] && [ -n "${CAPDEST:-}" ] && [ "$CAP" != "$CAPDEST" ] || return 0
  ( cd "$CAP" && tar -cf - . ) | as_user tar -xf - -C "$CAPDEST" 2>/dev/null
  return 0
}
# What the boot looked like, kept for the next session whatever happens next (the kexts' registry properties hold the
# driver's trace and counters; kernel IOLog lines may not reach log show). The packet capture started below shows
# whether DHCP left the interface and whether anything came back. It goes into a new folder (an existing name, or a
# link planted there, is never reused). It is written in a work folder of its own in $TD and handed to the user at the end
# (give_back). Each command has its time limit, and when the whole capture has used its budget the rest is skipped and
# noted in skipped.txt.
capture() {
  local tag=$1 k c n=0 until
  local d=$W/$ATTEMPT-$tag
  until=$(( $(date +%s) + CAPBUDGET ))
  CAP=""; CAPDEST=""
  if [ "$DRY" = 1 ]; then
    while ! mkdir "$d" 2>/dev/null; do n=$((n + 1)); [ "$n" -le 50 ] || { log "capture $tag: no free folder name"; return 1; }; d=$W/$ATTEMPT-$tag.$n; done
    CAP=$d; CAPDEST=$d
  else
    while ! as_user mkdir "$d" 2>/dev/null; do n=$((n + 1)); [ "$n" -le 50 ] || { log "capture $tag: no free folder name"; return 1; }; d=$W/$ATTEMPT-$tag.$n; done
    CAPDEST=$d; CAP=$(mktemp -d "$TD/cap.XXXXXX") || { CAP=""; return 1; }
  fi
  d=$CAP
  for c in ioreg ifconfig netstat arp kextstat dmesg configd profile wdutil daemons pcap; do
    [ "$(date +%s)" -lt "$until" ] || { echo "skipped $c: the capture budget of ${CAPBUDGET}s is used" >> "$d/skipped.txt"; continue; }
    case $c in
      ioreg) for k in $KEXTS; do k=${k%.kext}; ioreg -r -c "$k" -l > "$d/ioreg-$(echo "$k" | tr 'A-Z' 'a-z').txt" 2>/dev/null; done ;;
      ifconfig) ifconfig -a > "$d/ifconfig.txt" 2>/dev/null ;;
      netstat) netstat -rn > "$d/netstat-rn.txt" 2>/dev/null ;;
      arp) arp -an > "$d/arp.txt" 2>/dev/null ;;
      kextstat) kextstat 2>/dev/null | grep -E "${GUARD_KEXT_GREP:-watchthelight|nullmoth}" > "$d/kextstat.txt" ;;
      dmesg) dmesg 2>/dev/null | grep -iE "$DMESG_GREP" | tail -200 > "$d/dmesg.txt" ;;
      configd) logshow --last 6m --predicate "(subsystem == \"com.apple.IPConfiguration\" AND eventMessage CONTAINS \"$IFACE\") OR (process == \"configd\" AND eventMessage CONTAINS \"$IFACE\")" --style compact > "$d/configd-$IFACE.txt" 2>/dev/null ;;
      # what the Family made of the scan results and the join: the previous boot's unified log may not survive the reboot
      profile) system_profiler SPAirPortDataType > "$d/airport-profile.txt" 2>/dev/null ;;
      wdutil) wdutil info > "$d/wdutil-info.txt" 2>/dev/null ;;
      daemons) logshow --last 6m --info --predicate 'process == "airportd" OR process == "wifid" OR process == "WiFiAgent" OR subsystem BEGINSWITH "com.apple.wifi" OR (process == "kernel" AND eventMessage CONTAINS "80211")' --style compact > "$d/wifi-daemons.txt" 2>/dev/null ;;
      pcap) [ -n "${TCPDUMP_PID:-}" ] && { kill "$TCPDUMP_PID" 2>/dev/null; sleep 1; cp "$PCAP" "$d/" 2>/dev/null; } ;;
    esac
  done
  give_back
  log "captured $tag -> $CAPDEST"
}
start_capture() {
  PCAP=$LOGDIR/wifi-$ATTEMPT.pcap
  [ -n "$LOGF" ] || return 0
  # tcpdump opens the name as root and follows a link: only a new name or a plain file with one name is used
  if [ -e "$PCAP" ] || [ -L "$PCAP" ]; then one_name "$PCAP" || { log "no packet capture: $PCAP is a link or has a second name"; PCAP=""; return 0; }; fi
  ( for i in $(seq 1 60); do ifconfig "$IFACE" >/dev/null 2>&1 && break; sleep 2; done
    exec tcpdump -i "$IFACE" -s 256 -w "$PCAP" 'udp port 67 or udp port 68 or arp or icmp or icmp6' ) >/dev/null 2>&1 &
  TCPDUMP_PID=$!
}
# mount_efi: print where the EFI partition is mounted, and fail when it is not (OC/ is what says the mount worked: a
# folder made on the boot volume at the mount point would otherwise take its place)
mount_efi() {
  local i
  if [ "$DRY" = 1 ]; then R=$(mktemp -d "$TD/efi.XXXXXX"); mkdir -p "$R/EFI/OC/Kexts"; echo "$R"; return; fi
  if [ ! -d "$EFI_MOUNT/EFI/OC" ]; then
    diskutil mount "$EFI_DEV" >/dev/null 2>&1
    for i in 1 2 3 4 5; do [ -d "$EFI_MOUNT/EFI/OC" ] && break; sleep "${GUARD_MOUNT_WAIT:-1}"; done
  fi
  [ -d "$EFI_MOUNT/EFI/OC" ] || return 1
  echo "$EFI_MOUNT"
}
# restore_set LASTGOOD ROOT: put the known-good kexts and config.plist back, one kext at a time through a temporary name
restore_set() {
  local lg=$1 root=$2 k rc=0
  for k in $KEXTS; do
    [ -d "$lg/Kexts/$k" ] || continue
    rm -rf "$root/EFI/OC/Kexts/$k.rollback-tmp"
    cp -Rp "$lg/Kexts/$k" "$root/EFI/OC/Kexts/$k.rollback-tmp" && rm -rf "$root/EFI/OC/Kexts/$k" && mv "$root/EFI/OC/Kexts/$k.rollback-tmp" "$root/EFI/OC/Kexts/$k" || { log "could not restore $k"; rc=1; }
  done
  if [ -f "$lg/config.plist" ]; then
    rm -f "$root/EFI/OC/config.plist.rollback-tmp"
    cp "$lg/config.plist" "$root/EFI/OC/config.plist.rollback-tmp" && mv "$root/EFI/OC/config.plist.rollback-tmp" "$root/EFI/OC/config.plist" || { rm -f "$root/EFI/OC/config.plist.rollback-tmp"; log "could not restore config.plist"; rc=1; }
  fi
  return $rc
}
rollback() {
  local why=$1 root lg
  root=$(mount_efi) || { log "ROLLBACK IMPOSSIBLE: the EFI partition $EFI_DEV did not mount at $EFI_MOUNT"; setfield result '"stuck"'; setfield reason "\"EFI not mounted: $why\""; return 1; }
  lg=${WIFI_GUARD_LASTGOOD:-$EFI_MOUNT/EFI/OC/wifi-lastgood}
  # a swap that was cut short (power loss, a failed rename) leaves the known-good set as wifi-lastgood.old
  if [ ! -d "$lg" ] && [ -d "$lg.old" ]; then log "no $lg, using $lg.old (an earlier refresh was cut short)"; lg=$lg.old; fi
  if [ ! -d "$lg" ]; then log "ROLLBACK IMPOSSIBLE: no $lg"; setfield result '"stuck"'; setfield reason "\"no lastgood: $why\""; return 1; fi
  log "rollback ($why): $lg -> $root/EFI/OC"
  restore_set "$lg" "$root" || log "ROLLBACK INCOMPLETE: see the lines above"
  run_t "$CMDT" sync
  capture "rollback"
  if [ "$DRY" = 1 ]; then log "DRY: restored into $root, no reboot"; setfield result '"rolled-back"'; setfield reason "\"$why\""; return 0; fi
  diskutil unmount "$EFI_DEV" >/dev/null 2>&1
  setfield result '"rolled-back"'; setfield reason "\"$why\""; setfield auto_reboots "$((REBOOTS + 1))"
  log "restarting after rollback ($ATTEMPT)"
  shutdown -r now "wifi-guard rollback $ATTEMPT: $why"
}
# refresh_lastgood: the passing set becomes the known-good set. It is built beside the old one and swapped in only when
# every copy worked, so a failed copy keeps the old set, and a mount that did not happen writes nothing.
refresh_lastgood() {
  local root lg k
  [ "$DRY" = 1 ] && { log "DRY: would refresh lastgood"; return; }
  root=$(mount_efi) || { log "lastgood NOT refreshed: the EFI partition $EFI_DEV did not mount at $EFI_MOUNT"; return 1; }
  lg=$root/EFI/OC/wifi-lastgood
  rm -rf "$lg.new"; mkdir -p "$lg.new/Kexts" || { log "lastgood NOT refreshed: cannot write $lg.new"; return 1; }
  for k in $KEXTS; do
    cp -Rp "$root/EFI/OC/Kexts/$k" "$lg.new/Kexts/$k" || { log "lastgood NOT refreshed: could not copy $k"; rm -rf "$lg.new"; diskutil unmount "$EFI_DEV" >/dev/null 2>&1; return 1; }
  done
  cp "$root/EFI/OC/config.plist" "$lg.new/config.plist" || { log "lastgood NOT refreshed: could not copy config.plist"; rm -rf "$lg.new"; diskutil unmount "$EFI_DEV" >/dev/null 2>&1; return 1; }
  rm -rf "$lg.old"
  { [ ! -d "$lg" ] || mv "$lg" "$lg.old"; } && mv "$lg.new" "$lg" && rm -rf "$lg.old" || {
    log "lastgood NOT refreshed: could not swap in the new set"
    # the old set must stay where a rollback looks for it
    [ -d "$lg" ] || { [ ! -d "$lg.old" ] || mv "$lg.old" "$lg"; }
    return 1
  }
  run_t "$CMDT" sync; diskutil unmount "$EFI_DEV" >/dev/null 2>&1
  log "lastgood refreshed from the passing set"
}
criteria_ok() {
  # kexts loaded, an IPv4 lease on the Wi-Fi interface, the gateway answers; stages D/E also need the SSID
  kextstat 2>/dev/null | grep -q "$CORE_ID" || { WHY="$CORE_ID not loaded"; return 1; }
  [ "$STAGE" = A ] || kextstat 2>/dev/null | grep -q "$NATIVE_ID" || { WHY="$NATIVE_ID not loaded"; return 1; }
  local ip gw
  ip=$(ipconfig getifaddr "$IFACE" 2>/dev/null)
  [ -n "$ip" ] || { WHY="no IPv4 lease on $IFACE"; return 1; }
  # the default route on the interface, scoped or not: until the Family sees an association (stage D) the Wi-Fi service
  # gets no unscoped default (only "default 192.0.2.1 UGScIg en1"), which route get default does not report
  gw=$(netstat -rn -f inet 2>/dev/null | awk -v i="$IFACE" '$1 == "default" && $NF == i {print $2; exit}')
  [ -n "$gw" ] || { WHY="no default route on $IFACE (lease $ip)"; return 1; }
  ping -c 1 -W 2000 -b "$IFACE" "$gw" >/dev/null 2>&1 || { WHY="gateway $gw does not answer (lease $ip)"; return 1; }
  case "$STAGE" in E)
    netstat -rn -f inet 2>/dev/null | awk -v i="$IFACE" '$1=="default" && $NF==i && $3 !~ /I/' | grep -q . \
      || { WHY="default route on $IFACE is interface-scoped only (configd ranks it Never: captive portal or no Wi-Fi service; lease $ip)"; return 1; } ;;
  esac
  case "$STAGE" in D|E)
    ipconfig getsummary "$IFACE" 2>/dev/null | grep -q ' SSID : ' || networksetup -getairportnetwork "$IFACE" 2>/dev/null | grep -q 'Current Wi-Fi Network' \
      || { WHY="no SSID reported on $IFACE (lease $ip, gateway ok)"; return 1; } ;;
  esac
  WHY="lease $ip, gateway $gw answers"; return 0
}

log "guard start: attempt=$ATTEMPT stage=$STAGE iface=$IFACE boot=$BOOT started_boot=${STARTED:-none} result=${RESULT:-none} auto_reboots=$REBOOTS dry=$DRY"
case "$RESULT" in
  pass|stuck|pass-after-rollback) log "attempt already finished ($RESULT); nothing to do"; exit 0 ;;
esac
# A started marker from an earlier boot with no result = that boot never reached the criteria (a panic the user
# power-cycled, or a hang): roll back now without waiting.
if [ -n "$STARTED" ] && ! same_boot "$STARTED" "$STARTED_ID" && [ -z "$RESULT" ]; then
  if [ "$REBOOTS" -ge 1 ]; then setfield result '"stuck"'; setfield reason '"second failure (earlier boot never passed)"'; log "STUCK: no further reboot"; exit 1; fi
  rollback "earlier boot $STARTED never passed"; exit $?
fi
# staged in this very boot (install.sh bootstraps the daemon, which runs at load, and so does a manual run): the staged
# kexts have not booted yet, so the criteria would judge the old ones and could promote the untested set
if [ -z "$STARTED" ] && [ -n "$STAGED_BOOT" ] && same_boot "$STAGED_BOOT" "$STAGED_ID" && [ "$DRY" != 1 ]; then
  log "attempt $ATTEMPT was staged in this boot; waiting for the reboot"; exit 0
fi
setfield started_session "\"$SESSION\""; setfield started_boot "$BOOT"
[ "$DRY" = 1 ] || start_capture
if [ "$RESULT" = "rolled-back" ]; then
  log "this is the rollback boot; checking that the known-good set works"
  deadline=$(( $(date +%s) + TIMEOUT )); WHY=""
  while [ "$(date +%s)" -lt "$deadline" ]; do criteria_ok && break; sleep "${GUARD_POLL:-5}"; done
  if criteria_ok; then setfield result '"pass-after-rollback"'; log "rollback boot ok: $WHY"; exit 0; fi
  setfield result '"stuck"'; setfield reason "\"rollback boot failed too: $WHY\""; log "STUCK: $WHY (no further reboot)"; exit 1
fi
deadline=$(( $(date +%s) + TIMEOUT )); WHY=""; n=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  criteria_ok && break
  # stages D/E: macOS drives the join, so ask it the way the Wi-Fi menu would, once the interface exists, every 20 s
  # until an SSID is reported. The network goes into its known-networks list too.
  # stage E: if the interface was an Ethernet port before (an earlier driver published it that way), its network service
  # in preferences.plist still says so ("Network Service Inactive" in the Wi-Fi profile). Once macOS lists the port as
  # Wi-Fi, drop that service and let configd create the Wi-Fi one (networksetup -detectnewhardware). Once per boot.
  if [ "$STAGE" = E ] && [ -z "${SERVICE_FIXED:-}" ] && networksetup -listallhardwareports 2>/dev/null | grep -A1 'Hardware Port: Wi-Fi' | grep -q "Device: $IFACE"; then
    SERVICE_FIXED=1
    svc=$(networksetup -listnetworkserviceorder 2>/dev/null | awk -v i="$IFACE" '/^\([0-9*]+\) /{name=$0; sub(/^\([0-9*]+\) /,"",name)} /Hardware Port: Ethernet, Device: /{if ($NF==i")") print name}')
    if [ -n "$svc" ] && [ "$DRY" = 1 ]; then
      log "DRY: would remove the stale Ethernet service '$svc' for $IFACE and run networksetup -detectnewhardware"
    elif [ -n "$svc" ]; then
      out=$(networksetup -removenetworkservice "$svc" 2>&1); log "removed stale Ethernet service '$svc' for $IFACE: ${out:-ok}"
      out=$(networksetup -detectnewhardware 2>&1); log "detectnewhardware: ${out:-ok}"
      log "services now: $(networksetup -listnetworkserviceorder 2>/dev/null | grep -A1 "Device: $IFACE" | tr '\n' ' ')"
    else log "no stale Ethernet service for $IFACE (ok)"; fi
  fi
  case "$STAGE" in D|E)
    if [ $((n % 4)) = 0 ] && ifconfig "$IFACE" >/dev/null 2>&1 && ! ipconfig getsummary "$IFACE" 2>/dev/null | grep -q ' SSID : '; then
      if [ "$DRY" = 1 ]; then log "DRY: would ask macOS to join '$SSID' on $IFACE"
      else out=$(networksetup -setairportnetwork "$IFACE" "$SSID" 2>&1); log "join request '$SSID' on $IFACE: ${out:-ok}"; fi
    fi ;;
  esac
  n=$((n + 1)); sleep "${GUARD_POLL:-5}"
done
if criteria_ok; then
  setfield result '"pass"'; setfield reason "\"$WHY\""; log "PASS $ATTEMPT stage $STAGE: $WHY"
  case "$STAGE" in
    B|C)
      # A pass at these stages still has no internet for apps (the interface is ranked Never until the Family sees an
      # association, stage D), so whatever continues the test could not reach the network. Give the menu a minute to
      # issue scans, capture everything, then go back to the known-good set so the next boot has network; the result
      # stays pass.
      sleep "${WIFI_GUARD_LINGER:-60}"
      capture "pass"
      [ "$DRY" = 1 ] && exit 0
      if ! root=$(mount_efi); then log "the EFI partition $EFI_DEV did not mount at $EFI_MOUNT: the known-good set could not be put back, not restarting"; exit 1; fi
      lg=${WIFI_GUARD_LASTGOOD:-$EFI_MOUNT/EFI/OC/wifi-lastgood}
      restore_set "$lg" "$root" || log "the known-good set was only partly put back (see above)"
      run_t "$CMDT" sync; diskutil unmount "$EFI_DEV" >/dev/null 2>&1
      setfield auto_reboots "$((REBOOTS + 1))"
      log "pass at stage $STAGE: known-good set put back for the next boot (no internet at this stage), restarting"
      shutdown -r now "wifi-guard pass $ATTEMPT stage $STAGE: back to the known-good set" ;;
    *)
      capture "pass"
      refresh_lastgood ;;
  esac
  exit 0
fi
log "FAIL $ATTEMPT stage $STAGE after ${TIMEOUT}s: $WHY"
if [ "$REBOOTS" -ge 1 ]; then setfield result '"stuck"'; setfield reason "\"$WHY\""; log "STUCK: already restarted once"; exit 1; fi
rollback "$WHY"
