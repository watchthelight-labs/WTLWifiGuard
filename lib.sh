# <wtl> project: wifi-guard | file: lib.sh | author: watchthelight </wtl>
# Shared by install.sh and stage.sh (sourced, not run). guard.sh carries a copy of the block below, because the daemon
# is installed alone; tests/run.sh checks that the two copies are the same.
# GUARD_ROOT (a folder that stands in for /) and GUARD_TRUST_UID (the owner that counts as root) exist for tests only.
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
