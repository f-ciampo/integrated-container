# Network for the box. Sourced by int-container.sh; adds to start()'s args.

# Everything that isn't the public internet. All of IPv6 is included, since local
# devices often have public IPv6 addresses.
LOCAL_NETS=(0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
            192.168.0.0/16 224.0.0.0/4 240.0.0.0/4 ::/0)

# NET=host shares the host's network. NET=internet shares it too, but filters out
# this machine and the local network.
start_network() {
  case ${NET:-host} in
    host) return ;;
    internet) ;;
    *) die "NET must be host or internet" ;;
  esac
  # A public resolver, since the host's knows the names of local devices.
  # shellcheck disable=SC2086
  printf 'nameserver %s\n' ${DNS:-9.9.9.9 149.112.112.112} >"$sockdir/resolv.conf"
  args+=(--property="IPAddressDeny=${LOCAL_NETS[*]}"
         --resolv-conf=off --bind-ro="$sockdir/resolv.conf:/etc/resolv.conf")

  # The box can have the host's Nix daemon run builds that use the network, so filter
  # it too (except systemd-resolved). Until reboot: other boxes may depend on it.
  echo ">> blocking the local network for the host's Nix daemon until reboot"
  systemctl set-property --runtime nix-daemon.service \
    "IPAddressDeny=${LOCAL_NETS[*]}" IPAddressAllow=127.0.0.53
}
