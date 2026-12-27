# create: build the profiles and the rootfs. Sourced by int-container.sh.

create() {
  command -v systemd-nspawn >/dev/null || die "systemd-nspawn not found (install systemd-container)"
  command -v nix >/dev/null            || die "nix not found in PATH"
  [[ -S /nix/var/nix/daemon-socket/socket ]] || die "nix-daemon socket missing (need multi-user Nix)"
  [[ -f $WLSC_SRC/meson.build ]] || die "missing $WLSC_SRC (patched wl-security-context source)"
  [[ -e $ROOT ]] && die "$ROOT exists; run '$0 destroy' first"

  echo ">> building base profile in $PROF_BASE"
  mkdir -p "$PROF_BASE" "$PROF_USER"
  chown "$HOST_UID:$HOST_GID" "$PROF_USER"
  nix "${NIXFLAGS[@]}" profile add --profile "$PROF_BASE/base" "${BASE_PKGS[@]/#/nixpkgs#}"

  echo ">> building wl-security-context"    # runs on the host, see start()
  local wlsc
  wlsc=$(nix "${NIXFLAGS[@]}" build --impure --no-link --print-out-paths --expr "
    let pkgs = (builtins.getFlake \"nixpkgs\").legacyPackages.\${builtins.currentSystem}; in
    pkgs.stdenv.mkDerivation {
      pname = \"wl-security-context\"; version = \"int-container\";
      src = builtins.path {
        path = /. + \"$WLSC_SRC\"; name = \"wl-security-context-src\";
        filter = p: t: baseNameOf p != \"build\" && baseNameOf p != \".git\";
      };
      nativeBuildInputs = with pkgs; [ meson ninja pkg-config wayland-scanner ];
      buildInputs = with pkgs; [ wayland wayland-protocols ];
      mesonFlags = [ \"-Dwerror=false\" ];
    }")
  nix "${NIXFLAGS[@]}" profile add --profile "$PROF_BASE/base" "$wlsc"

  if [[ ${WITH_GPU:-1} == 1 ]]; then       # Nix apps load drivers from /run/opengl-driver
    echo ">> building GPU driver profile (mesa)"
    nix "${NIXFLAGS[@]}" profile add --profile "$PROF_BASE/gpu" nixpkgs#mesa
  fi

  echo ">> creating rootfs in $ROOT"
  mkdir -p "$ROOT"/{etc/nix,etc/fonts,etc/ssl/certs,usr/bin,usr/local/bin,bin,root,tmp,var/tmp,home/agent} \
           "$ROOT"/etc/pipewire/{client.conf.d,pipewire-pulse.conf.d}
  chmod 1777 "$ROOT/tmp" "$ROOT/var/tmp"; chmod 700 "$ROOT/root"

  printf 'ID=int-container\nNAME="int-container"\nPRETTY_NAME="int-container (%s)"\n' "$NAME" >"$ROOT/etc/os-release"
  cat >"$ROOT/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/sh
agent:x:$HOST_UID:$HOST_GID:agent:/home/agent:/bin/bash
nobody:x:65534:65534:nobody:/:/bin/false
EOF
  printf 'root:x:0:\nagent:x:%s:\nnogroup:x:65534:\n' "$HOST_GID" >"$ROOT/etc/group"
  echo "experimental-features = nix-command flakes" >"$ROOT/etc/nix/nix.conf"

  # Host fonts only (bound read-only at start); cache in agent's home.
  cat >"$ROOT/etc/fonts/fonts.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>/usr/share/fonts</dir>
  <cachedir>~/.cache/fontconfig</cachedir>
</fontconfig>
EOF

  # Route all streams to the box's own devices (it can't see yours); the tag
  # lets it see/control its own streams (wp_rules). Also for pipewire-pulse.
  cat >"$ROOT/etc/pipewire/client.conf.d/90-int-container.conf" <<EOF
stream.rules = [
  { matches = [ { media.class = "Stream/Output/Audio" } ]
    actions = { update-props = { target.object = "int-container-$NAME-out" int-container.name = "$NAME" } } }
  { matches = [ { media.class = "Stream/Input/Audio" } ]
    actions = { update-props = { target.object = "int-container-$NAME-mic" int-container.name = "$NAME" } } }
]
EOF
  cp "$ROOT/etc/pipewire/client.conf.d/90-int-container.conf" "$ROOT/etc/pipewire/pipewire-pulse.conf.d/"
  install_wp_rules

  # Trust store: Nix NSS (Firefox) reads roots from this exact path.
  ln -s "$PROF_BASE/base/etc/ssl/certs/ca-bundle.crt" "$ROOT/etc/ssl/certs/ca-certificates.crt"
  ln -s "$PROF_BASE/base/bin/bash" "$ROOT/bin/sh"
  ln -s "$PROF_BASE/base/bin/bash" "$ROOT/bin/bash"
  ln -s "$PROF_BASE/base/bin/env"  "$ROOT/usr/bin/env"

  # Entry script: runs as box root, prepares /run, drops to 'agent'.
  # $VAR expands now; \$VAR expands inside the box.
  cat >"$ROOT/usr/local/bin/enter" <<EOF
#!/bin/bash
set -e
export PATH=$PROF_BASE/base/bin          # all tools live in the base profile

# XDG_RUNTIME_DIR must be the user's, mode 700 (nspawn made it as root).
mkdir -p /run/user/$HOST_UID
chown $HOST_UID:$HOST_GID /run/user/$HOST_UID
chmod 700 /run/user/$HOST_UID
if [ -e $PROF_BASE/gpu ]; then ln -sfn $PROF_BASE/gpu /run/opengl-driver; fi

# pipewire-pulse for PulseAudio apps, on the restricted socket. Once per box.
# Fully detached (setsid -f); agent opens its own log (protected_regular).
R=/run/user/$HOST_UID
if [ -S \$R/pipewire-0 ] && [ ! -S \$R/pulse/native ]; then
  setpriv --reuid=$HOST_UID --regid=$HOST_GID --init-groups \\
    env -i HOME=/home/agent XDG_RUNTIME_DIR=\$R PATH=$PROF_BASE/base/bin \\
    $PROF_BASE/base/bin/setsid -f sh -c 'exec </dev/null >/tmp/pipewire-pulse.log 2>&1; pipewire-pulse; echo "[int-container] pipewire-pulse exited, status \$?"'
fi

T="\${TERM:-xterm-256color}"
[ \$# -eq 0 ] && set -- /bin/bash
# Become 'agent' with a clean env. NIX_REMOTE=daemon: install via host daemon.
exec setpriv --reuid=$HOST_UID --regid=$HOST_GID --init-groups \\
  env -i \\
    HOME=/home/agent USER=agent LOGNAME=agent SHELL=/bin/bash TERM="\$T" LANG=C.UTF-8 \\
    PATH=$PROF_USER/user/bin:$PROF_BASE/base/bin \\
    XDG_DATA_DIRS=$PROF_USER/user/share:$PROF_BASE/base/share \\
    XDG_RUNTIME_DIR=/run/user/$HOST_UID \\
    WAYLAND_DISPLAY=wayland-0 \\
    PULSE_SERVER=unix:/run/user/$HOST_UID/pulse/native \\
    FONTCONFIG_FILE=/etc/fonts/fonts.conf \\
    NIX_REMOTE=daemon \\
    NIX_SSL_CERT_FILE=$PROF_BASE/base/etc/ssl/certs/ca-bundle.crt \\
    SSL_CERT_FILE=$PROF_BASE/base/etc/ssl/certs/ca-bundle.crt \\
    "\$@"
EOF
  chmod 755 "$ROOT/usr/local/bin/enter"

  # np = nix profile on the agent's profile: np add|list|remove|upgrade ...
  cat >"$ROOT/home/agent/.bashrc" <<EOF
PS1='[int-container:$NAME \\w]\\\$ '
np() { local sub=\$1; shift; nix profile "\$sub" --profile $PROF_USER/user "\$@"; hash -r; }
EOF
  chown -R "$HOST_UID:$HOST_GID" "$ROOT/home/agent"

  ln -sfn "$PROF_BASE" "$GCROOT-base"      # keep profiles from host GC
  ln -sfn "$PROF_USER" "$GCROOT-user"
  echo ">> done. Now: sudo NAME=$NAME $0 start"
}
