#!/usr/bin/env bash
# int-container.sh: sandboxed systemd-nspawn containers for LLM agents, integrated
# with the desktop. EARLY DEVELOPMENT, TESTING ONLY. See README.md.
#
# Usage (as your desktop user, inside your session):
#   sudo ./int-container.sh create                     build profiles + rootfs
#   sudo ./int-container.sh start [nspawn opts] [-- cmd]  e.g. --bind=SRC:DST:idmap
#   sudo ./int-container.sh shell [cmd]                second shell in running box
#   sudo ./int-container.sh stop                       stop the running box
#   sudo ./int-container.sh mic on|off|status          give/take the box a mic
#   sudo ./int-container.sh destroy                    remove box, profiles, rules
# Env: NAME=box  WITH_GPU=1  WAYLAND_SOCK=wayland-N
#      MIC_SOURCE=<node.name>  SECCTX_ENGINE=org.int-container
#      WITH_PROXY=0  ICON=native|sandbox (with the proxy)
#      NET=host|internet  DNS="9.9.9.9 149.112.112.112" (with NET=internet)
set -euo pipefail

NAME=${NAME:-box}
ROOT=/var/lib/machines/$NAME            # rootfs: /etc, home, a few symlinks
PROF_BASE=/srv/nixprof/$NAME-base       # your tools; read-only inside
PROF_USER=/srv/nixprof/$NAME            # agent's installs; writable inside
GCROOT=/nix/var/nix/gcroots/int-container-$NAME
# Profiles sit at the SAME path inside and out, so host GC sees live links.
# pipewire: pw-container/pw-loopback (host side), pipewire-pulse (inside).
BASE_PKGS=(bashInteractive coreutils util-linux nix cacert gnugrep gnused
           findutils less which procps pipewire)
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WLSC_SRC=$SRC/wl-security-context
NIXFLAGS=(--extra-experimental-features "nix-command flakes")
export PATH="$PATH:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"

die()  { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }

# nspawn needs root; sockets belong to the sudo caller, whose uid 'agent' gets.
[[ $EUID -eq 0 ]] || die "run with sudo"
HOST_UID=${SUDO_UID:-}; HOST_GID=${SUDO_GID:-}
[[ -n $HOST_UID && $HOST_UID != 0 ]] || die "run via sudo from your desktop user"
RT=/run/user/$HOST_UID
HOST_HOME=$(getent passwd "$HOST_UID" | cut -d: -f6)
FONTS=/usr/share/fonts
[[ -d $FONTS ]] || FONTS=/run/current-system/sw/share/X11/fonts

# Run as the desktop user (helpers must: compositor/PipeWire only accept you).
as_user() {
  setpriv --reuid="$HOST_UID" --regid="$HOST_GID" --init-groups \
    env HOME="$HOST_HOME" XDG_RUNTIME_DIR="$RT" "$@"
}
# Background variant; records the helper's own pid (not a subshell's).
as_user_bg() {
  setpriv --reuid="$HOST_UID" --regid="$HOST_GID" --init-groups \
    env HOME="$HOST_HOME" XDG_RUNTIME_DIR="$RT" "$@" &
  helper_pids+=($!)
}

for f in create wayland sound network; do
  # shellcheck source=/dev/null
  source "$SRC/lib/$f.sh"
done

start() {
  [[ -d $ROOT ]] || die "run '$0 create' first"
  # Held until we exit; a second start would delete the running box's sockets.
  local lock
  exec {lock}>"/run/int-container-$NAME.lock"
  flock -n "$lock" || die "$NAME is already running"

  warn "TOOL IN EARLY DEVELOPMENT, USE FOR TESTING PURPOSES ONLY!"

  local args=(
    --machine="$NAME" --directory="$ROOT"
    --private-users=pick --private-users-ownership=auto   # root inside != root
    --as-pid2                                              # tiny init as PID 1
    --bind-ro=/nix/store                                   # shared store
    --bind=/nix/var/nix/daemon-socket                      # installs via host daemon
    --bind-ro="$PROF_BASE"
    --bind="$PROF_USER:$PROF_USER:idmap"
  )
  if [[ -d $FONTS ]]; then args+=(--bind-ro="$FONTS:/usr/share/fonts")
  else warn "no system fonts found"; fi

  # Host-side helpers, as you, for the box's lifetime. Globals: the EXIT trap
  # runs after start() returns.
  sockdir=$RT/int-container/$NAME
  helper_pids=()
  as_user mkdir -p -m 700 "$RT/int-container"
  as_user rm -rf "$sockdir"
  as_user mkdir -m 700 "$sockdir"
  trap cleanup_helpers EXIT

  start_wayland
  start_sound
  start_network

  if [[ ${WITH_GPU:-1} == 1 && -d /dev/dri ]]; then
    args+=(--bind=/dev/dri --property="DeviceAllow=char-drm rw")   # needs renderD* 0666
  fi

  # Leading -options go to nspawn; the rest (after optional --) is the command.
  local extra=()
  while [[ $# -gt 0 && $1 == -* ]]; do
    if [[ $1 == -- ]]; then shift; break; fi
    extra+=("$1"); shift
  done
  # Not exec: cleanup must run after.
  systemd-nspawn "${args[@]}" "${extra[@]}" /usr/local/bin/enter "$@"
}

# ---------------------------------------------------------------------------
# Stop helpers (they remove their sockets on SIGTERM) and the mic, if on.
cleanup_helpers() {
  local p
  if [[ -f $sockdir/mic.pid ]]; then kill -TERM "$(cat "$sockdir/mic.pid")" 2>/dev/null || true; fi
  for p in "${helper_pids[@]}"; do kill -TERM "$p" 2>/dev/null || true; done
  for p in "${helper_pids[@]}"; do wait "$p" 2>/dev/null || true; done
  rm -rf "$sockdir" || true
}

# Wait up to 10 s for socket $1 while pid $2 lives.
wait_for() {
  for _ in $(seq 100); do
    [[ -S $1 ]] && return 0
    kill -0 "$2" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

shell() {
  local leader
  leader=$(machinectl show "$NAME" -p Leader --value 2>/dev/null) || die "$NAME is not running"
  [[ -n $leader ]] || die "$NAME is not running"
  # Join the cgroup too: the box's device and network limits are attached to it.
  exec nsenter -t "$leader" -a --join-cgroup -r -w /usr/local/bin/enter "$@"
}

# nspawn's own shortcut (Ctrl-] three times) is hard to type on some keyboards.
stop() {
  machinectl poweroff "$NAME" 2>/dev/null || die "$NAME is not running"
}

destroy() {
  machinectl terminate "$NAME" 2>/dev/null || true
  rm -rf "$ROOT" "$PROF_BASE" "$PROF_USER"
  rm -f "$GCROOT-base" "$GCROOT-user"
  remove_wp_rules
  echo ">> removed. 'sudo nix-collect-garbage' frees unused store paths."
}

# ---------------------------------------------------------------------------
cmd=${1:-}; shift || true
case $cmd in
  create|stop|destroy) [[ $# -eq 0 ]] || die "'$cmd' takes no options (did you mean 'start $*'?)"; "$cmd" ;;
  start|shell|mic) "$cmd" "$@" ;;
  *) echo "usage: sudo $0 {create|start|shell|stop|mic|destroy}" >&2; exit 1 ;;
esac
