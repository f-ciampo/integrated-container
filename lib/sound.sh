# Sound and mic for the box. Sourced by int-container.sh; adds to start()'s args.

# Sound: pw-loopback = the box's output device (plays on your speakers as
# "int-container: NAME"). pw-container = a socket whose clients carry a protected
# tag; WirePlumber rules for it hide everything else. Fail closed.
start_sound() {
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
