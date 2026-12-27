# Wayland for the box. Sourced by int-container.sh; adds to start()'s args.

# A NEW socket with a security context (not a proxy): the compositor hides
# privileged protocols from its clients.
start_wayland() {
  local wl=${WAYLAND_SOCK:-} s sock=$sockdir/wayland-0
  if [[ -z $wl ]]; then
    for s in "$RT"/wayland-[0-9]*; do [[ -S $s ]] && { wl=${s##*/}; break; }; done
  fi
  if [[ -z $wl || ! -S $RT/$wl ]]; then
    warn "no Wayland socket in $RT (set WAYLAND_SOCK=...); no GUI"
    return
  fi

  as_user_bg env WAYLAND_DISPLAY="$wl" "$PROF_BASE/base/bin/wl-security-context" \
    -s "$sock" -e "${SECCTX_ENGINE:-org.int-container}" -a "int-container.$NAME" -i "$NAME"
  wait_for "$sock" "${helper_pids[-1]}" \
    || die "no restricted Wayland socket (compositor lacks security-context-v1?)"
  args+=(--bind-ro="$sock:/run/user/$HOST_UID/wayland-0:idmap")
}
