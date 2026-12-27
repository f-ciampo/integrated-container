#!/usr/bin/env bash
# int-container.sh: sandboxed systemd-nspawn containers for LLM agents, integrated
# with the desktop. EARLY DEVELOPMENT, TESTING ONLY. See README.md.
#
# Usage (as your desktop user, inside your session):
#   sudo ./int-container.sh create                     build profiles + rootfs
#   sudo ./int-container.sh start [nspawn opts] [-- cmd]  e.g. --bind=SRC:DST:idmap
#   sudo ./int-container.sh shell [cmd]                second shell in running box
#   sudo ./int-container.sh mic on|off|status          give/take the box a mic
#   sudo ./int-container.sh destroy                    remove box, profiles, rules
# Env: NAME=box  WITH_GPU=1  WAYLAND_SOCK=wayland-N
#      MIC_SOURCE=<node.name>  SECCTX_ENGINE=org.int-container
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

for f in create; do
  # shellcheck source=/dev/null
  source "$SRC/lib/$f.sh"
done

start() {
  [[ -d $ROOT ]] || die "run '$0 create' first"
  local wl=${WAYLAND_SOCK:-} s
  if [[ -z $wl ]]; then
    for s in "$RT"/wayland-[0-9]*; do [[ -S $s ]] && { wl=${s##*/}; break; }; done
  fi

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

  # Wayland: a NEW socket with a security context (not a proxy). The
  # compositor hides privileged protocols from its clients.
  if [[ -n $wl && -S $RT/$wl ]]; then
    as_user_bg env WAYLAND_DISPLAY="$wl" "$PROF_BASE/base/bin/wl-security-context" \
      -s "$sockdir/wayland-0" -e "${SECCTX_ENGINE:-org.int-container}" -a "int-container.$NAME" -i "$NAME"
    wait_for "$sockdir/wayland-0" "${helper_pids[-1]}" \
      || die "no restricted Wayland socket (compositor lacks security-context-v1?)"
    args+=(--bind-ro="$sockdir/wayland-0:/run/user/$HOST_UID/wayland-0:idmap")
  else
    warn "no Wayland socket in $RT (set WAYLAND_SOCK=...); no GUI"
  fi

  # Sound: pw-loopback = the box's output device (plays on your speakers as
  # "int-container: NAME"). pw-container = a socket whose clients carry a protected
  # tag; WirePlumber rules for it hide everything else. Fail closed.
  if [[ -S $RT/pipewire-0 ]]; then
    install_wp_rules
    as_user_bg "$PROF_BASE/base/bin/pw-loopback" \
      --capture-props="{ media.class=Audio/Sink node.name=int-container-$NAME-out node.description=\"int-container: $NAME\" audio.position=[FL FR] }" \
      --playback-props="{ node.name=int-container-$NAME-out.playback node.description=\"int-container: $NAME\" media.name=\"int-container: $NAME\" }" \
      >"$sockdir/out.log" 2>&1
    # Released pw-container prints "new socket: PATH"; stdbuf flushes it.
    as_user_bg "$PROF_BASE/base/bin/stdbuf" -oL "$PROF_BASE/base/bin/pw-container" \
      -P "{ \"pipewire.sec.engine\": \"org.int-container\", \"pipewire.sec.app-id\": \"int-container.$NAME\", \"pipewire.access\": \"restricted\" }" \
      >"$sockdir/pw-container.out" 2>&1
    local pwsock="" seen
    for _ in $(seq 100); do
      pwsock=$(sed -n 's/^new socket: //p' "$sockdir/pw-container.out" 2>/dev/null)
      [[ -n $pwsock ]] && break
      kill -0 "${helper_pids[-1]}" 2>/dev/null || break
      sleep 0.1
    done
    [[ -n $pwsock && -S $pwsock ]] \
      || die "no PipeWire socket for the box: $(cat "$sockdir/pw-container.out")"
    for _ in $(seq 50); do
      pw_nodes | grep -qx "int-container-$NAME-out" && break; sleep 0.1
    done
    seen=$(PIPEWIRE_REMOTE=$pwsock pw_nodes)
    [[ $seen == "int-container-$NAME-out" ]] \
      || die "box's PipeWire socket sees [$(echo $seen)], expected only int-container-$NAME-out; refusing to start"
    args+=(--bind-ro="$pwsock:/run/user/$HOST_UID/pipewire-0:idmap")
  else
    warn "no PipeWire socket in $RT; no sound"
  fi

  if [[ ${WITH_GPU:-1} == 1 && -d /dev/dri ]]; then
    args+=(--bind=/dev/dri --property="DeviceAllow=char-drm rw")   # needs renderD* 0666
  fi

  # Leading -options go to nspawn; the rest (after optional --) is the command.
  local extra=()
  while [[ $# -gt 0 && $1 == -* ]]; do
    if [[ $1 == -- ]]; then shift; break; fi
    extra+=("$1"); shift
  done
  # Host network is shared (Nix needs it). Not exec: cleanup must run after.
  systemd-nspawn "${args[@]}" "${extra[@]}" /usr/local/bin/enter "$@"
}

# Node names visible on PIPEWIRE_REMOTE (default: your own socket).
pw_nodes() {
  as_user env ${PIPEWIRE_REMOTE:+PIPEWIRE_REMOTE="$PIPEWIRE_REMOTE"} timeout 5 \
    "$PROF_BASE/base/bin/pw-cli" ls Node 2>/dev/null \
    | sed -n 's/^[[:space:]]*node.name = "\(.*\)"/\1/p' || true
}

# WirePlumber rules (~/.config/wireplumber/wireplumber.conf.d/90-int-container-NAME.conf).
# Clients tagged pipewire.sec.app-id=int-container.NAME (settable only by
# pw-container) see nothing except: the box's out/mic devices, its own clients
# and tagged streams, links (ids only; pipewire-pulse needs them), and the
# client-node factory. Unseen nodes can't be linked, so nothing else records.
wp_rules() {
  cat <<EOF
# Written by int-container.sh for '$NAME'. Removed by 'int-container.sh destroy'.
access.permission-managers = [
  {
    name = "int-container-$NAME"
    default_permissions = ""
    core_permissions = "rx"
    rules = [
      { matches = [ { node.name = "int-container-$NAME-out" } ]        actions = { set-permissions = "rwx" } }
      { matches = [ { node.name = "int-container-$NAME-mic" } ]        actions = { set-permissions = "rx" } }
      { matches = [ { pipewire.sec.app-id = "int-container.$NAME" } ]  actions = { set-permissions = "rx" } }
      { matches = [ { int-container.name = "$NAME" } ]            actions = { set-permissions = "rwx" } }
      { matches = [ { link.output.node = "~.*" } ]               actions = { set-permissions = "r" } }
      { matches = [ { factory.name = "client-node" } ]           actions = { set-permissions = "rx" } }
    ]
  }
]
access.rules = [
  { matches = [ { pipewire.sec.app-id = "int-container.$NAME" } ]
    actions = { update-props = { permission_manager_name = "int-container-$NAME" } } }
]
EOF
}

wp_file() { echo "$HOST_HOME/.config/wireplumber/wireplumber.conf.d/90-int-container-$NAME.conf"; }

# WirePlumber reads rules only at startup (sound may blip).
restart_wireplumber() {
  echo ">> restarting WirePlumber for '$NAME' rules (sound may blip)"
  as_user env DBUS_SESSION_BUS_ADDRESS="unix:path=$RT/bus" systemctl --user restart wireplumber.service \
    || die "could not restart WirePlumber (systemctl --user restart wireplumber)"
  sleep 2
}

# Install/update rules; restart only on change. Needs WirePlumber >= 0.5.19
# (permission managers; fix for restricted clients getting link rights).
install_wp_rules() {
  local v f; f=$(wp_file)
  v=$(wireplumber --version 2>/dev/null | sed -n 's/.*libwireplumber \([0-9.]*\).*/\1/p' | tail -1)
  [[ -n $v ]] || die "can't find WirePlumber"
  [[ $(printf '%s\n' 0.5.19 "$v" | sort -V | head -1) == 0.5.19 ]] \
    || die "WirePlumber $v is too old; need 0.5.19+"
  if [[ -f $f ]] && cmp -s "$f" <(wp_rules); then return 0; fi
  as_user mkdir -p "$(dirname "$f")"
  wp_rules | as_user tee "$f" >/dev/null
  restart_wireplumber
}

remove_wp_rules() {
  local f; f=$(wp_file)
  if [[ -f $f ]]; then rm -f "$f"; restart_wireplumber; fi
}

# ---------------------------------------------------------------------------
# mic on: device int-container-NAME-mic, fed from your default source or MIC_SOURCE;
# shows in your mixer as "int-container: NAME (mic)". off: device gone, no mic.
mic() {
  sockdir=$RT/int-container/$NAME
  local pidf=$sockdir/mic.pid pid target=""
  [[ -d $sockdir ]] || die "$NAME is not running"
  pid=$(cat "$pidf" 2>/dev/null || true)
  case ${1:-status} in
    on)
      if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then die "mic already on"; fi
      [[ -n ${MIC_SOURCE:-} ]] && target="target.object=\"$MIC_SOURCE\""
      helper_pids=()
      as_user_bg setsid "$PROF_BASE/base/bin/pw-loopback" \
        --capture-props="{ node.name=int-container-$NAME-mic.capture node.description=\"int-container: $NAME (mic)\" $target }" \
        --playback-props="{ media.class=Audio/Source node.name=int-container-$NAME-mic node.description=\"int-container: $NAME mic\" audio.position=[FL FR] }" \
        >"$sockdir/mic.log" 2>&1
      echo "${helper_pids[0]}" >"$pidf"
      echo "mic ON for $NAME (${MIC_SOURCE:-default source})"
      ;;
    off)
      if [[ -n $pid ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done
      fi
      rm -f "$pidf"
      echo "mic OFF for $NAME"
      ;;
    status)
      if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then echo "mic ON"; else echo "mic OFF"; fi
      ;;
    *) die "usage: $0 mic on|off|status" ;;
  esac
}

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
  exec nsenter -t "$leader" -a -r -w /usr/local/bin/enter "$@"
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
  create|destroy) [[ $# -eq 0 ]] || die "'$cmd' takes no options (did you mean 'start $*'?)"; "$cmd" ;;
  start|shell|mic) "$cmd" "$@" ;;
  *) echo "usage: sudo $0 {create|start|shell|mic|destroy}" >&2; exit 1 ;;
esac
