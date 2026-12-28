# Wayland for the box. Sourced by int-container.sh; adds to start()'s args.

# What the box may use with WITH_PROXY=1. Anything else, known or not, is hidden.
WL_ALLOW=(
  wl_compositor wl_subcompositor wl_shm wl_seat wl_output wl_fixes
  wl_data_device_manager zwp_primary_selection_device_manager_v1
  xdg_wm_base xdg_wm_dialog_v1 xdg_activation_v1 xdg_toplevel_icon_manager_v1
  zxdg_decoration_manager_v1 zxdg_output_manager_v1
  zwp_linux_dmabuf_v1 wp_linux_drm_syncobj_manager_v1
  wp_viewporter wp_fractional_scale_manager_v1 wp_presentation wp_fifo_manager_v1
  wp_tearing_control_manager_v1 wp_content_type_manager_v1
  wp_single_pixel_buffer_manager_v1 wp_alpha_modifier_v1
  wp_cursor_shape_manager_v1 zwp_relative_pointer_manager_v1
  zwp_pointer_constraints_v1 zwp_pointer_gestures_v1
  zwp_tablet_manager_v2 zwp_text_input_manager_v3 zwp_idle_inhibit_manager_v1
)

# A NEW socket with a security context (not a proxy): the compositor hides
# privileged protocols from its clients. WITH_PROXY=1 filters on top of that.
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
  if [[ ${WITH_PROXY:-0} == 1 ]]; then start_proxy; fi
  args+=(--bind-ro="$sock:/run/user/$HOST_UID/wayland-0:idmap")
}

# box -> wl-sandbox-proxy -> $sock. Messages only: buffers are passed by handle,
# never copied. Points start_wayland's $sock at it.
start_proxy() {
  local cmd dir=$sockdir/proxy
  cmd=("$PROF_BASE/proxy/bin/wl-sandbox-proxy" "$NAME" "$(IFS=,; echo "${WL_ALLOW[*]}")")
  case ${ICON:-native} in
    native) ;;
    sandbox) cmd+=(security-high) ;;
    *) die "ICON must be native or sandbox" ;;
  esac
  # Build on first use, and again when the source or the wl-proxy version changes.
  diff -rq -x target "$SRC/wl-sandbox-proxy" "$PROF_BASE/proxy/src" &>/dev/null || build_proxy

  as_user mkdir -m 700 "$dir"
  as_user_bg env XDG_RUNTIME_DIR="$dir" WAYLAND_DISPLAY="$sock" "${cmd[@]}" >"$sockdir/proxy.log" 2>&1
  sock=$dir/wayland-1                      # the first free name in its runtime dir
  wait_for "$sock" "${helper_pids[-1]}" || die "Wayland proxy failed: $(cat "$sockdir/proxy.log")"
}

build_proxy() {
  echo ">> building the Wayland proxy"
  rm -f "$PROF_BASE/proxy"
  nix "${NIXFLAGS[@]}" build --impure --out-link "$PROF_BASE/proxy" --expr "
    let pkgs = (builtins.getFlake \"nixpkgs\").legacyPackages.\${builtins.currentSystem}; in
    pkgs.rustPlatform.buildRustPackage {
      pname = \"wl-sandbox-proxy\"; version = \"int-container\";
      src = builtins.path {
        path = /. + \"$SRC/wl-sandbox-proxy\"; name = \"wl-sandbox-proxy-src\";
        filter = p: t: baseNameOf p != \"target\";
      };
      cargoLock.lockFile = /. + \"$SRC/wl-sandbox-proxy/Cargo.lock\";
      postInstall = \"cp -r \$src \$out/src\";   # to notice changes
    }"
}
