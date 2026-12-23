#!/bin/bash
# <wtl> project: wifi-guard | file: tests/run.sh | author: watchthelight </wtl>
# Host tests for guard.sh, stage.sh and install.sh. They run on Linux and on macOS, with stub commands in a PATH folder
# and a fake root folder (GUARD_ROOT), and change nothing outside a temporary folder. Needs bash and python3.
#   bash tests/run.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
BASE=$(mktemp -d "${TMPDIR:-/tmp}/wifi-guard-test.XXXXXX")
trap '[ -n "${KEEP_TEST_TMP:-}" ] || rm -rf "$BASE"' EXIT
PYBIN=$(command -v python3 || command -v python)
FAILS=0; N=0
ok()   { N=$((N + 1)); echo "ok   $1"; }
fail() { N=$((N + 1)); FAILS=$((FAILS + 1)); echo "FAIL $1${2:+: $2}"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }
nothas() { ! grep -q -- "$2" "$1" 2>/dev/null; }
json() { "$PYBIN" -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); print(v)' "$1" "$2"; }

# new_env: a fresh fake machine in $T: root folder $R, an EFI partition at $R/efi, the user's state folder $S, stubs in $T/bin
new_env() {
  T=$(mktemp -d "$BASE/t.XXXXXX"); R=$T/root; U=$(id -un); UIDN=$(id -u)
  mkdir -p "$R/Library/Application Support/wifi-guard" "$R/Library/LaunchDaemons" "$R/usr/local/bin" "$R/usr/local/etc" "$T/bin" "$T/tmp" "$T/home/.cache/wifi-guard" "$R/log" "$R/Users/Shared"
  chmod 755 "$R" "$R/Library/Application Support/wifi-guard" "$R/log"
  S=$T/home/.cache/wifi-guard; CALLS=$T/calls.log; : > "$CALLS"
  EFI=$R/efi; OC=$EFI/EFI/OC
  mkdir -p "$OC/Kexts/MtkWlan.kext" "$OC/Kexts/MtkWlanNative.kext" "$OC/wifi-lastgood/Kexts/MtkWlan.kext" "$OC/wifi-lastgood/Kexts/MtkWlanNative.kext"
  echo new > "$OC/Kexts/MtkWlan.kext/bin"; echo new > "$OC/Kexts/MtkWlanNative.kext/bin"
  echo good > "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin"; echo good > "$OC/wifi-lastgood/Kexts/MtkWlanNative.kext/bin"
  printf 'boot-args=old\n' > "$OC/config.plist"; printf 'boot-args=good\n' > "$OC/wifi-lastgood/config.plist"
  printf 'GUARD_USER=%s\nGUARD_EFI_DEV=disk0s1\nGUARD_EFI_MOUNT=%s\nGUARD_IFACE=en1\n' "$U" "$EFI" > "$R/conf"; chmod 644 "$R/conf"
  make_stubs
  echo "org.watchthelight.MtkWlan org.watchthelight.MtkWlanNative" > "$T/kexts"; echo 192.0.2.5 > "$T/ip"
  export GUARD_ROOT=$R GUARD_TRUST_UID=$UIDN WIFI_GUARD_CONF=$R/conf GUARD_STATE_DIR=$S GUARD_LOG_DIR=$R/log
  export GUARD_PATH="$T/bin:/usr/bin:/bin" GUARD_PYTHON=$PYBIN TMPDIR=$T/tmp GUARD_POLL=0.2 GUARD_CMD_TIMEOUT=2 GUARD_MOUNT_WAIT=0 WIFI_GUARD_TIMEOUT=2 WIFI_GUARD_LINGER=0
  export GUARD_PLISTBUDDY=$T/bin/PlistBuddy STUB_CALLS=$CALLS STUB_T=$T STUB_USER=$U STUB_HOME=$T/home STUB_EFI=$EFI
  unset STUB_SESSION STUB_SWAP WIFI_GUARD_DRY WIFI_GUARD_PENDING WIFI_GUARD_STATE STUB_ROOT_ID STUB_IOREG_SLEEP STUB_PB_FAIL SUDO_USER
}
make_stubs() {
  local b=$T/bin c
  w() { cat > "$b/$1"; chmod 755 "$b/$1"; }
  w sysctl <<'X'
#!/bin/bash
case "$*" in
  *bootsessionuuid*) [ -n "${STUB_SESSION:-}" ] || exit 1; echo "$STUB_SESSION" ;;
  *) echo "{ sec = 1000, usec = 5 } Thu Jan  1 00:16:40 1970" ;;
esac
X
  w dscl <<'X'
#!/bin/bash
echo "NFSHomeDirectory: $STUB_HOME"
X
  w id <<'X'
#!/bin/bash
if [ "$1" = -u ] && [ -z "${2:-}" ] && [ -n "${STUB_ROOT_ID:-}" ]; then echo 0; else exec /usr/bin/id "$@"; fi
X
  w kextstat <<'X'
#!/bin/bash
cat "$STUB_T/kexts"
X
  w ioreg <<'X'
#!/bin/bash
[ -z "${STUB_IOREG_SLEEP:-}" ] || sleep "$STUB_IOREG_SLEEP"
echo ioreg
X
  w ipconfig <<'X'
#!/bin/bash
case "$1" in getifaddr) cat "$STUB_T/ip" ;; getsummary) echo " SSID : net" ;; esac
X
  w netstat <<'X'
#!/bin/bash
echo "default            192.0.2.1          UGScg          en1"
X
  w ping <<'X'
#!/bin/bash
exit 0
X
  for c in dmesg ifconfig arp networksetup system_profiler wdutil log tcpdump sync; do w $c <<'X'
#!/bin/bash
echo "stub"
X
  done
  w diskutil <<'X'
#!/bin/bash
echo "diskutil $*" >> "$STUB_CALLS"
X
  w shutdown <<'X'
#!/bin/bash
echo "shutdown $*" >> "$STUB_CALLS"
X
  w shasum <<'X'
#!/bin/bash
shift 2; sha256sum "$@" 2>/dev/null || /usr/bin/shasum -a 256 "$@"
X
  w sudo <<'X'
#!/bin/bash
echo "sudo $*" >> "$STUB_CALLS"
while [ "${1:-}" = -S ] || [ "${1:-}" = -n ]; do shift; done
[ "${1:-}" = -v ] && exit 0
[ "${1:-}" = -p ] && shift 2
[ "${1:-}" = -u ] && shift 2
[ $# -gt 0 ] || exit 0
exec "$@"
X
  w chown <<'X'
#!/bin/bash
echo "chown $*" >> "$STUB_CALLS"
X
  # PlistBuddy over a text file that holds one line, boot-args=...
  w PlistBuddy <<'X'
#!/bin/bash
f=$3; cmd=$2
case $cmd in
  "Print :CFBundleVersion") echo 1.0; exit 0 ;;
  Print*) grep -q '^boot-args=' "$f" || exit 1; grep '^boot-args=' "$f" | cut -d= -f2-; exit 0 ;;
  Set*) [ -z "${STUB_PB_FAIL:-}" ] || exit 1
        v=${cmd#Set * }; sed "s|^boot-args=.*|boot-args=$v|" "$f" > "$f.t" && mv "$f.t" "$f"; exit 0 ;;
  Add*) v=${cmd#Add * string }; echo "boot-args=$v" >> "$f"; exit 0 ;;
esac
X
}
run_guard() { bash "$HERE/guard.sh" > "$T/out.txt" 2>&1; RC=$?; }
# stage_pending ATTEMPT STAGE [extra json]: a pending.json as stage.sh writes it
stage_pending() {
  "$PYBIN" - "$S/pending.json" "$1" "$2" "${3:-}" <<'PY'
import json, sys
d = {"attempt": sys.argv[2], "stage": sys.argv[3], "iface": "en1", "auto_reboots": 0, "staged_boot": 1}
d.update(json.loads(sys.argv[4] or "{}"))
json.dump(d, open(sys.argv[1], "w"), indent=1)
PY
}
# no_efi: the EFI partition is not mounted, so there is no EFI/OC at the mount point
no_efi() { rm -rf "$EFI/EFI"; }

echo "== idle boot: nothing is created"
new_env; rm -r "$T/home/.cache"; export STUB_ROOT_ID=1
run_guard
check "no pending: exit 0" [ "$RC" = 0 ]
check "no pending: the user's ~/.cache is not made by root" [ ! -e "$T/home/.cache" ]
check "no pending: the temporary folder is gone" [ -z "$(ls -A "$T/tmp")" ]

echo "== pass at stage A refreshes the known-good set"
new_env; stage_pending t1 A
run_guard
check "pass: exit 0" [ "$RC" = 0 ]
check "pass: result" [ "$(json "$S/pending.json" result)" = pass ]
check "pass: lastgood now holds the passing kexts" has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" new
check "pass: no half-built lastgood left" [ ! -e "$OC/wifi-lastgood.new" ] && [ ! -e "$OC/wifi-lastgood.old" ]
check "pass: no restart" nothas "$CALLS" shutdown

echo "== staged in this boot: wait for the restart"
new_env; stage_pending t2 A '{"staged_boot": 1000}'
run_guard
check "staged this boot: exit 0" [ "$RC" = 0 ]
check "staged this boot: says it waits" has "$T/out.txt" "waiting for the reboot"
check "staged this boot: nothing decided" [ -z "$(json "$S/pending.json" result)" ] && [ -z "$(json "$S/pending.json" started_boot)" ]
check "staged this boot: lastgood untouched" has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" good

echo "== failure: rolled back and restarted"
new_env; stage_pending t3 A; echo "" > "$T/kexts"; echo junk > "$OC/config.plist.rollback-tmp"
run_guard
check "fail: result rolled-back" [ "$(json "$S/pending.json" result)" = rolled-back ]
check "fail: kexts restored" has "$OC/Kexts/MtkWlan.kext/bin" good
check "fail: config.plist restored" has "$OC/config.plist" good
check "fail: no temporary config.plist left" [ ! -e "$OC/config.plist.rollback-tmp" ]
check "fail: restarted once" [ "$(grep -c '^shutdown' "$CALLS")" = 1 ]
check "fail: capture made" [ -d "$S/t3-rollback" ]

echo "== config.plist is restored through a temporary name"
new_env; stage_pending t3b A; echo "" > "$T/kexts"; chmod 000 "$OC/wifi-lastgood/config.plist"
run_guard
chmod 644 "$OC/wifi-lastgood/config.plist"
check "restore: a config.plist that cannot be copied leaves the live one and no temporary file" has "$OC/config.plist" old && [ ! -e "$OC/config.plist.rollback-tmp" ] && has "$R/log/wifi-guard.log" "could not restore config.plist"

echo "== EFI partition that does not mount"
new_env; stage_pending t4 A; echo "" > "$T/kexts"; no_efi
run_guard
check "no mount: no restart" nothas "$CALLS" shutdown
check "no mount: result stuck" [ "$(json "$S/pending.json" result)" = stuck ]
check "no mount: says why" has "$T/out.txt" "did not mount"
check "no mount: nothing made at the mount point" [ ! -e "$EFI/EFI/OC" ]
new_env; stage_pending t4b A; no_efi
run_guard
check "no mount on a pass: no lastgood written" [ ! -e "$OC" ]
check "no mount on a pass: says so" has "$T/out.txt" "NOT refreshed"

echo "== a failed copy keeps the old known-good set"
new_env; stage_pending t5 A; rm -r "$OC/Kexts/MtkWlanNative.kext"
run_guard
check "failed copy: old lastgood kept" has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" good
check "failed copy: no .new left" [ ! -e "$OC/wifi-lastgood.new" ]
check "failed copy: says so" has "$T/out.txt" "NOT refreshed"

echo "== the capture folder is swapped after the guard made it"
# the user moves the folder away and puts a folder of their own there, with links to a file of theirs (a symbolic link and
# a hard link); the guard must not write through them
new_env; stage_pending poc-1 A; export STUB_ROOT_ID=1 STUB_S=$S; echo ORIGINAL > "$T/victim"
cat > "$T/bin/ioreg" <<'X'
#!/bin/bash
d=$STUB_S/poc-1-pass
if [ -d "$d" ] && [ ! -e "$STUB_T/swapped" ]; then
  mv "$d" "$d.orig"; mkdir "$d"; ln -s "$STUB_T/victim" "$d/ifconfig.txt"; ln "$STUB_T/victim" "$d/netstat-rn.txt"; ln -s "$STUB_T/victim" "$d/kextstat.txt"; touch "$STUB_T/swapped"
fi
echo ioreg
X
chmod 755 "$T/bin/ioreg"
run_guard
check "capture swap: the swap happened" [ -e "$T/swapped" ]
check "capture swap: the file behind the links is untouched" [ "$(cat "$T/victim")" = ORIGINAL ]
check "capture swap: the folder was made by the user" has "$CALLS" "sudo -u $U mkdir $S/poc-1-pass"
check "capture swap: the capture was handed over by a copy run as the user" has "$CALLS" "sudo -u $U tar"
check "capture swap: nothing in the state folder is chowned" nothas "$CALLS" "^chown"
check "capture swap: the guard still passed" [ "$(json "$S/pending.json" result)" = pass ]
unset STUB_ROOT_ID STUB_S

echo "== a swap of the known-good set that fails half way puts the old set back"
new_env; stage_pending t5b A
cat > "$T/bin/mv" <<'X'
#!/bin/bash
# the second rename of the swap (wifi-lastgood.new -> wifi-lastgood) fails
case "$1" in *wifi-lastgood.new) exit 1 ;; esac
exec /bin/mv "$@"
X
chmod 755 "$T/bin/mv"
run_guard
check "swap fails: the old set is back in place" has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" good
check "swap fails: no .old left over" [ ! -e "$OC/wifi-lastgood.old" ]
check "swap fails: says so" has "$T/out.txt" "could not swap"
echo "== a rollback finds the known-good set when only wifi-lastgood.old is left"
new_env; stage_pending t5c A; echo "" > "$T/kexts"; mv "$OC/wifi-lastgood" "$OC/wifi-lastgood.old"
run_guard
check "only .old: the rollback used it" [ "$(json "$S/pending.json" result)" = rolled-back ]
check "only .old: kexts restored" has "$OC/Kexts/MtkWlan.kext/bin" good
check "only .old: restarted once" [ "$(grep -c '^shutdown' "$CALLS")" = 1 ]

echo "== the result is written through the open file, not by name (a swapped temporary file is not followed)"
new_env; stage_pending race-1 A; : > "$T/victim"; chmod 600 "$T/victim"
cat > "$T/bin/pyrace" <<X
#!/bin/bash
# the same python, but a chown or chmod by name on a .gg. file first swaps the name for a link to the victim file
[ "\$1" = - ] || exec "$PYBIN" "\$@"
shift
exec "$PYBIN" -c '
import os, sys
def swap(path):
    if isinstance(path, str) and os.path.basename(path).startswith(".gg.") and not os.path.islink(path):
        os.remove(path); os.symlink(os.environ["STUB_SWAP"], path)
for n in ("chown", "chmod"):
    def mk(real):
        def f(path, *a, **k):
            swap(path); return real(path, *a, **k)
        return f
    setattr(os, n, mk(getattr(os, n)))
exec(sys.stdin.read())
' "\$@"
X
chmod 755 "$T/bin/pyrace"; export STUB_SWAP=$T/victim GUARD_PYTHON=$T/bin/pyrace; echo "" > "$T/kexts"
run_guard
check "swapped temporary file: the other file keeps its mode" [ "$(stat -c %a "$T/victim" 2>/dev/null || /usr/bin/stat -f %Lp "$T/victim")" = 600 ]
check "swapped temporary file: the result was written" [ -n "$(json "$S/pending.json" result)" ]
unset STUB_SWAP

echo "== dry run changes nothing"
new_env; stage_pending t6 A; cp "$S/pending.json" "$T/pending.before"; echo "" > "$T/kexts"
WIFI_GUARD_DRY=1 run_guard
check "dry: pending.json is byte for byte the same" cmp -s "$S/pending.json" "$T/pending.before"
check "dry: EFI untouched" has "$OC/Kexts/MtkWlan.kext/bin" new
check "dry: no capture in the state folder" [ "$(ls -A "$S")" = pending.json ]
check "dry: no restart" nothas "$CALLS" shutdown
new_env; rm -r "$T/home/.cache"; export STUB_ROOT_ID=1
PEND=$T/elsewhere.json; "$PYBIN" -c 'import json,sys; json.dump({"attempt":"t1","stage":"A","result":"pass"}, open(sys.argv[1],"w"))' "$PEND"
WIFI_GUARD_DRY=1 WIFI_GUARD_PENDING=$PEND run_guard
check "dry: a missing state folder is not made" [ ! -e "$T/home/.cache" ]
check "dry: and no sudo call made it" nothas "$CALLS" "mkdir"
unset STUB_ROOT_ID

echo "== dry run, stages D and E: no join request, no change to the network services"
# the interface has no SSID, so the wait loop asks macOS to join (D, E); at E the Wi-Fi port also has a stale Ethernet service
net_stubs() {
  cat > "$T/bin/ipconfig" <<'X'
#!/bin/bash
case "$1" in getifaddr) cat "$STUB_T/ip" ;; esac
X
  cat > "$T/bin/networksetup" <<'X'
#!/bin/bash
echo "networksetup $*" >> "$STUB_CALLS"
case "$1" in
  -listallhardwareports) printf 'Hardware Port: Wi-Fi\nDevice: en1\n' ;;
  -listnetworkserviceorder) printf '(1) StaleEth\n(Hardware Port: Ethernet, Device: en1)\n' ;;
esac
X
  chmod 755 "$T/bin/ipconfig" "$T/bin/networksetup"
}
for st in D E; do
  new_env; net_stubs; stage_pending "dry-$st" $st '{"ssid": "example-net"}'
  WIFI_GUARD_DRY=1 run_guard
  check "dry stage $st: no join request" nothas "$CALLS" "networksetup -setairportnetwork"
  check "dry stage $st: no service removed" nothas "$CALLS" "networksetup -removenetworkservice"
  check "dry stage $st: no detectnewhardware" nothas "$CALLS" "networksetup -detectnewhardware"
  check "dry stage $st: it says what it would do" has "$T/out.txt" "DRY: would ask macOS to join"
  [ "$st" != E ] || check "dry stage E: it says what it would remove" has "$T/out.txt" "DRY: would remove"
  new_env; net_stubs; stage_pending "real-$st" $st '{"ssid": "example-net"}'
  run_guard
  check "real stage $st: the join request is made" has "$CALLS" "networksetup -setairportnetwork en1 example-net"
  [ "$st" != E ] || { check "real stage E: the stale service is removed" has "$CALLS" "networksetup -removenetworkservice StaleEth"
    check "real stage E: detectnewhardware runs" has "$CALLS" "networksetup -detectnewhardware"; }
done

echo "== files the user can write are not trusted"
new_env; chmod 666 "$R/conf"; stage_pending t7 A
run_guard
check "writable config: ignored" has "$T/out.txt" "ignoring"
check "writable config: guard stops" [ "$RC" != 0 ]
new_env; printf 'GUARD_USER=%s\ntouch "%s/pwned"\n' "$U" "$T" > "$R/conf"; chmod 666 "$R/conf"; stage_pending t7b A
run_guard
check "writable config: not run" [ ! -e "$T/pwned" ]
new_env; chmod 777 "$R/Library/Application Support/wifi-guard"; mv "$R/conf" "$R/Library/Application Support/wifi-guard/wifi-guard.conf"; unset WIFI_GUARD_CONF; stage_pending t7c A
run_guard
check "config in a writable folder: ignored" has "$T/out.txt" "ignoring"
new_env; stage_pending t8 A; mv "$S/pending.json" "$T/real.json"; ln -s "$T/real.json" "$S/pending.json"
run_guard
check "pending.json as a link: refused" has "$T/out.txt" "REFUSED"
check "pending.json as a link: no restart" nothas "$CALLS" shutdown
new_env; stage_pending 'a/../x' A
run_guard
check "attempt id with a slash: refused" has "$T/out.txt" "REFUSED"
new_env; stage_pending t9 Z
run_guard
check "unknown stage: refused" has "$T/out.txt" "REFUSED"

echo "== a hung command cannot stop the rollback"
new_env; stage_pending t10 A; echo "" > "$T/kexts"; export STUB_IOREG_SLEEP=30 GUARD_CMD_TIMEOUT=1
t0=$(date +%s); run_guard; t1=$(date +%s)
check "hung ioreg: the rollback still restarts" [ "$(grep -c '^shutdown' "$CALLS")" = 1 ]
check "hung ioreg: took under 25 s" [ $((t1 - t0)) -lt 25 ]
unset STUB_IOREG_SLEEP

echo "== stage.sh"
stage() { ( cd "$T" && echo pw | PATH="$T/bin:$PATH" WIFI_GUARD_STATE=$S bash "$HERE/stage.sh" "$@" ) > "$T/stage.out" 2>&1; SRC_RC=$?; }
mkkexts() { mkdir -p "$T/build/MtkWlan.kext/Contents/MacOS" "$T/build/MtkWlanNative.kext/Contents/MacOS"; echo built > "$T/build/MtkWlan.kext/Contents/MacOS/MtkWlan"; echo built > "$T/build/MtkWlanNative.kext/Contents/MacOS/MtkWlanNative"; }
new_env; mkkexts; printf 'boot-args=mtkfe=old keepme\n' > "$OC/config.plist"
stage t20 B "mtkfe=native mtknativeif=1" "$T/build"
check "stage: exit 0" [ "$SRC_RC" = 0 ]
check "stage: boot-args rewritten" has "$OC/config.plist" "^boot-args=keepme mtkfe=native mtknativeif=1$"
check "stage: pending.json written" [ "$(json "$S/pending.json" attempt)" = t20 ]
check "stage: staged_boot recorded" [ "$(json "$S/pending.json" staged_boot)" = 1000 ]
check "stage: kexts copied" has "$OC/Kexts/MtkWlan.kext/Contents/MacOS/MtkWlan" built
new_env; mkkexts; printf 'boot-args=mtkfe=old mtknativeif=0\n' > "$OC/config.plist"
stage t21 A "mtkfe=native" --no-kexts
check "boot-args made only of stripped tokens: staged" [ "$SRC_RC" = 0 ] && [ -f "$S/pending.json" ]
check "boot-args made only of stripped tokens: result" has "$OC/config.plist" "^boot-args=mtkfe=native$"
new_env; mkkexts; : > "$OC/config.plist"
stage t22 A "mtkfe=native" --no-kexts
check "config.plist without boot-args: key added" [ "$SRC_RC" = 0 ] && has "$OC/config.plist" "^boot-args=mtkfe=native$"
new_env; mkkexts; export STUB_PB_FAIL=1
stage t23 B "mtkfe=native" "$T/build"
check "failure after the EFI changed: exit non-zero" [ "$SRC_RC" != 0 ]
check "failure after the EFI changed: known-good kexts back" has "$OC/Kexts/MtkWlan.kext/bin" good
check "failure after the EFI changed: known-good config back" has "$OC/config.plist" good
check "failure after the EFI changed: no pending.json" [ ! -e "$S/pending.json" ]
unset STUB_PB_FAIL
new_env; mkkexts; for i in 1 2 3 4 5; do echo b > "$OC/config.old$i.plist.bak"; touch -t 20200${i}010000 "$OC/config.old$i.plist.bak"; done
stage t24 A "mtkfe=native" --no-kexts
check "stage: old config backups pruned to 3" [ "$(ls "$OC"/config.*.plist.bak | wc -l | tr -d ' ')" = 3 ]
new_env; mkkexts; rm -r "$OC/wifi-lastgood"
stage t25 A "mtkfe=native" --no-kexts
check "first lastgood: complete set recorded" [ "$SRC_RC" = 0 ] && has "$OC/wifi-lastgood/Kexts/MtkWlanNative.kext/bin" new && has "$OC/wifi-lastgood/config.plist" "boot-args=old" && [ ! -e "$OC/wifi-lastgood.new" ]
new_env; mkkexts; mv "$OC/wifi-lastgood" "$OC/wifi-lastgood.old"
stage t25b A "mtkfe=native" --no-kexts
check "stage: a known-good set left as .old is put back, not replaced by the current files" [ "$SRC_RC" = 0 ] && has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" good && [ ! -e "$OC/wifi-lastgood.old" ]
new_env; mkkexts; rm -r "$OC/wifi-lastgood" "$OC/Kexts/MtkWlanNative.kext"
stage t26 A "mtkfe=native" --no-kexts
check "first lastgood, a copy fails: stage fails" [ "$SRC_RC" != 0 ]
check "first lastgood, a copy fails: no partial wifi-lastgood left" [ ! -e "$OC/wifi-lastgood" ] && [ ! -e "$OC/wifi-lastgood.new" ]
check "first lastgood, a copy fails: nothing staged" [ ! -e "$S/pending.json" ] && has "$OC/config.plist" "boot-args=old"
new_env; mkkexts
stage 'bad name' A "x" --no-kexts
check "stage: a label with spaces is refused" [ "$SRC_RC" != 0 ] && [ ! -e "$S/pending.json" ]

echo "== install.sh, upgrade from 0.1.x"
new_env; export STUB_ROOT_ID=1 SUDO_USER=$U
cat > "$T/bin/install" <<'X'
#!/bin/bash
while [ "${1:-}" = -m ] || [ "${1:-}" = -o ] || [ "${1:-}" = -g ]; do shift 2; done
cp "$1" "$2"
X
cat > "$T/bin/launchctl" <<'X'
#!/bin/bash
echo "launchctl $*" >> "$STUB_CALLS"
X
chmod 755 "$T/bin/install" "$T/bin/launchctl"
printf 'GUARD_USER=%s\nGUARD_IFACE=en9\n' "$U" > "$R/usr/local/etc/wifi-guard.conf"; chmod 644 "$R/usr/local/etc/wifi-guard.conf"
echo old > "$R/usr/local/bin/wifi-guard"
( cd "$HERE" && PATH="$T/bin:$PATH" bash ./install.sh ) > "$T/inst.out" 2>&1; IRC=$?
check "upgrade: exit 0" [ "$IRC" = 0 ]
check "upgrade: config moved" has "$R/Library/Application Support/wifi-guard/wifi-guard.conf" "GUARD_IFACE=en9"
check "upgrade: old config and guard gone" [ ! -e "$R/usr/local/etc/wifi-guard.conf" ] && [ ! -e "$R/usr/local/bin/wifi-guard" ]
check "upgrade: new guard in place" [ -f "$R/Library/Application Support/wifi-guard/guard.sh" ]
check "upgrade: daemon reloaded" has "$CALLS" "launchctl bootstrap system"
check "upgrade: tells about the pending attempt and the EFI settings" has "$T/inst.out" "upgraded from 0.1.x"
check "upgrade: the plist runs the new path" has "$HERE/org.watchthelight.wifi-guard.plist" "Application Support/wifi-guard/guard.sh"
new_env; export STUB_ROOT_ID=1 SUDO_USER=$U; chmod 777 "$R/usr/local/etc"
printf 'GUARD_USER=%s\ntouch "%s/pwned"\n' "$U" "$T" > "$R/usr/local/etc/wifi-guard.conf"
cat > "$T/bin/install" <<'X'
#!/bin/bash
while [ "${1:-}" = -m ] || [ "${1:-}" = -o ] || [ "${1:-}" = -g ]; do shift 2; done
cp "$1" "$2"
X
cat > "$T/bin/launchctl" <<'X'
#!/bin/bash
echo "launchctl $*" >> "$STUB_CALLS"
X
chmod 755 "$T/bin/install" "$T/bin/launchctl"
( cd "$HERE" && PATH="$T/bin:$PATH" bash ./install.sh ) > "$T/inst.out" 2>&1
check "user-writable old config: not copied" nothas "$R/Library/Application Support/wifi-guard/wifi-guard.conf" pwned
check "user-writable old config: says so" has "$T/inst.out" "NOT copied"
unset STUB_ROOT_ID SUDO_USER

echo "== the boot time must be read"
new_env; stage_pending bt-1 A; printf '#!/bin/bash\nexit 1\n' > "$T/bin/sysctl"; chmod 755 "$T/bin/sysctl"
run_guard
check "no boot time: refused with exit 1" [ "$RC" = 1 ] && has "$T/out.txt" "boot time"
check "no boot time: pending.json untouched" [ -z "$(json "$S/pending.json" started_boot)" ]
check "no boot time: no restart" nothas "$CALLS" shutdown
new_env; stage_pending bt-2 A; printf '#!/bin/bash\necho "garbage"\n' > "$T/bin/sysctl"; chmod 755 "$T/bin/sysctl"
run_guard
check "a boot time with no digits: refused" [ "$RC" = 1 ]
new_env; stage_pending bt-3 A
run_guard
check "a good boot time: the guard runs" [ "$RC" = 0 ] && [ "$(json "$S/pending.json" result)" = pass ]

echo "== the clock is corrected while the boot runs: it is still the same boot"
ID1=11111111-2222-4333-8444-555555555555; ID2=99999999-2222-4333-8444-555555555555
new_env; stage_pending ck-1 A '{"started_boot": 1001}'
run_guard
check "boot time one second off: judged as this boot" [ "$(json "$S/pending.json" result)" = pass ]
check "boot time one second off: no restart" nothas "$CALLS" shutdown
new_env; stage_pending ck-2 A '{"started_boot": 989}'
run_guard
check "boot time 11 seconds off, no id: another boot, rolled back" [ "$(json "$S/pending.json" result)" = rolled-back ]
new_env; export STUB_SESSION=$ID1; stage_pending ck-3 A "{\"started_boot\": 8200, \"started_session\": \"$ID1\"}"
run_guard
check "clock two hours off, same boot id: judged as this boot" [ "$(json "$S/pending.json" result)" = pass ]
check "clock two hours off, same boot id: no restart" nothas "$CALLS" shutdown
new_env; export STUB_SESSION=$ID1; stage_pending ck-4 A "{\"started_boot\": 1000, \"started_session\": \"$ID2\"}"
run_guard
check "same boot time, another boot id: rolled back" [ "$(json "$S/pending.json" result)" = rolled-back ]
new_env; stage_pending ck-5 A '{"staged_boot": 1001}'
run_guard
check "staged in this boot, one second off: waits for the restart" has "$T/out.txt" "waiting for the reboot"
check "staged in this boot, one second off: lastgood untouched" has "$OC/wifi-lastgood/Kexts/MtkWlan.kext/bin" good
new_env; export STUB_SESSION=$ID1; stage_pending ck-6 A "{\"staged_boot\": 8200, \"staged_session\": \"$ID1\"}"
run_guard
check "staged in this boot, clock two hours off: waits for the restart" has "$T/out.txt" "waiting for the reboot"
new_env; export STUB_SESSION=$ID1; stage_pending ck-7 A
run_guard
check "the boot id is recorded" [ "$(json "$S/pending.json" started_session)" = "$ID1" ]
check "the boot id stays out of the log" nothas "$T/out.txt" "$ID1"
new_env; export STUB_SESSION="not an id"; stage_pending ck-8 A '{"started_boot": 1000, "started_session": "not an id"}'
run_guard
check "an id of the wrong form counts as none" [ "$(json "$S/pending.json" result)" = pass ] && [ -z "$(json "$S/pending.json" started_session)" ]
new_env; mkkexts; export STUB_SESSION=$ID1; printf 'boot-args=mtkfe=old\n' > "$OC/config.plist"
stage ck-9 A "mtkfe=native" "$T/build"
check "stage: the boot id is recorded" [ "$(json "$S/pending.json" staged_session)" = "$ID1" ]
unset STUB_SESSION

echo "== the folder of the log must not let a user rename it"
# parent_ok on folders owned by this user: with GUARD_TRUST_UID set to this user the folder counts as root's, with another
# number it belongs to somebody else
pk() { # MODE TRUST_UID [link]: accept or refuse for a folder x inside a parent with this mode
  local d
  rm -r "$BASE/pk" 2>/dev/null; mkdir -p "$BASE/pk/real/x"; chmod "$1" "$BASE/pk/real"
  d=$BASE/pk/real/x
  if [ "${3:-}" = link ]; then ln -s "$BASE/pk/real" "$BASE/pk/lnk"; d=$BASE/pk/lnk/x; fi
  if [ "${3:-}" = slash ]; then d=$d/; fi
  if [ "${3:-}" = slashes ]; then d=$d//; fi
  ( ROOTDIR=$BASE/none; GUARD_TRUST_UID=$2; eval "$(sed -n '/^# --- trust checks ---/,/^# --- end trust checks ---/p' "$HERE/guard.sh")"; parent_ok "$d" && echo accept || echo refuse )
}
check "parent: owned by root, 755: accepted" [ "$(pk 755 "$UIDN")" = accept ]
check "parent: owned by root, sticky 1777 (like /Users/Shared): accepted" [ "$(pk 1777 "$UIDN")" = accept ]
check "parent: 777 without sticky: refused" [ "$(pk 777 "$UIDN")" = refuse ]
check "parent: 775: refused" [ "$(pk 775 "$UIDN")" = refuse ]
check "parent: owned by somebody else, 755: refused" [ "$(pk 755 99999)" = refuse ]
check "parent: owned by somebody else, sticky 1777: refused" [ "$(pk 1777 99999)" = refuse ]
check "parent: a link: refused" [ "$(pk 755 "$UIDN" link)" = refuse ]
check "parent: 777 without sticky, name with a trailing slash: refused" [ "$(pk 777 "$UIDN" slash)" = refuse ]
check "parent: 777 without sticky, name with two trailing slashes: refused" [ "$(pk 777 "$UIDN" slashes)" = refuse ]
check "parent: 755 owned by root, name with a trailing slash: accepted" [ "$(pk 755 "$UIDN" slash)" = accept ]
new_env; chmod 777 "$R"; stage_pending lp-1 A
run_guard
check "log folder in a 777 folder: no log written, the guard still runs" [ ! -e "$R/log/wifi-guard.log" ] && [ "$(json "$S/pending.json" result)" = pass ]
new_env; chmod 1777 "$R"; stage_pending lp-2 A
run_guard
check "log folder in a sticky folder: log written" has "$R/log/wifi-guard.log" "guard start"
new_env; stage_pending lp-3 A
run_guard
check "log folder in a 755 folder of root: log written" has "$R/log/wifi-guard.log" "guard start"

echo "== a log file with a second name is not written or chmoded"
new_env; stage_pending hl-1 A; echo VICTIM > "$T/victim"; chmod 600 "$T/victim"; ln "$T/victim" "$R/log/wifi-guard.log"
run_guard
check "log is a hard link: the file behind it is untouched" [ "$(cat "$T/victim")" = VICTIM ] && [ "$(ls -l "$T/victim" | cut -c1-10)" = -rw------- ]
check "log is a hard link: the guard still ran" [ "$(json "$S/pending.json" result)" = pass ]

echo "== the packet capture file is not a link"
tcp_stub() { cat > "$T/bin/tcpdump" <<'X'
#!/bin/bash
echo "tcpdump $*" >> "$STUB_CALLS"
while [ $# -gt 0 ]; do [ "$1" = -w ] && { echo PCAP > "$2"; break; }; shift; done
X
  chmod 755 "$T/bin/tcpdump"; }
new_env; tcp_stub; stage_pending pc-1 A; echo VICTIM > "$T/victim"; ln -s "$T/victim" "$R/log/wifi-pc-1.pcap"
run_guard; sleep 1
check "pcap name is a link: the file behind it is untouched" [ "$(cat "$T/victim")" = VICTIM ]
check "pcap name is a link: no tcpdump" nothas "$CALLS" "tcpdump"
new_env; tcp_stub; stage_pending pc-2 A; echo VICTIM > "$T/victim"; ln "$T/victim" "$R/log/wifi-pc-2.pcap"
run_guard; sleep 1
check "pcap name has a second name: the file behind it is untouched" [ "$(cat "$T/victim")" = VICTIM ]
new_env; tcp_stub; stage_pending pc-3 A
run_guard; sleep 1
check "a plain pcap name: tcpdump writes it" has "$R/log/wifi-pc-3.pcap" PCAP

echo "== install.sh: old links in the log folder go, and nothing is made in /usr/local/bin"
new_env; export STUB_ROOT_ID=1 SUDO_USER=$U
cat > "$T/bin/install" <<'X'
#!/bin/bash
while [ "${1:-}" = -m ] || [ "${1:-}" = -o ] || [ "${1:-}" = -g ]; do shift 2; done
cp "$1" "$2"
X
printf '#!/bin/bash\necho "launchctl $*" >> "$STUB_CALLS"\n' > "$T/bin/launchctl"
chmod 755 "$T/bin/install" "$T/bin/launchctl"
rm -r "$R/usr/local/bin"; mkdir -p "$R/Users/Shared/wifi-guard"; echo V > "$T/victim"
ln -s "$T/victim" "$R/Users/Shared/wifi-guard/wifi-guard.log"; ln "$T/victim" "$R/Users/Shared/wifi-guard/wifi-guard.out"
ln "$T/victim" "$R/Users/Shared/wifi-guard/wifi-b.pcap"; echo P > "$R/Users/Shared/wifi-guard/wifi-a.pcap"; mkdir "$R/Users/Shared/wifi-guard/sub"
( cd "$HERE" && PATH="$T/bin:$PATH" bash ./install.sh ) > "$T/inst.out" 2>&1; IRC=$?
check "install: exit 0 (a folder in the log folder does not stop it)" [ "$IRC" = 0 ]
check "install: a linked log, a hard-linked .out and a hard-linked pcap are removed" bash -c 'cd "$1"; [ ! -e wifi-guard.log ] && [ ! -L wifi-guard.log ] && [ ! -e wifi-guard.out ] && [ ! -e wifi-b.pcap ]' _ "$R/Users/Shared/wifi-guard"
check "install: the file behind them is untouched" [ "$(cat "$T/victim")" = V ]
check "install: a plain pcap stays" [ -f "$R/Users/Shared/wifi-guard/wifi-a.pcap" ]
check "install: /usr/local/bin is not made" [ ! -e "$R/usr/local/bin" ]
unset STUB_ROOT_ID SUDO_USER

echo "== the trust code in guard.sh and lib.sh is the same"
a=$(sed -n '/^# --- trust checks ---/,/^# --- end trust checks ---/p' "$HERE/guard.sh"); b=$(sed -n '/^# --- trust checks ---/,/^# --- end trust checks ---/p' "$HERE/lib.sh")
check "lib.sh equals guard.sh" [ -n "$a" ] && [ "$a" = "$b" ]

echo
echo "$((N - FAILS)) of $N passed"
[ "$FAILS" = 0 ]
