# Desktop-integrated sandbox containers

> **⚠️ TOOL IN EARLY DEVELOPMENT, USE FOR TESTING PURPOSES ONLY!**

Scripts to start sandboxed environments for LLM agents and interact with their graphical apps as if they were native, while restricting access to the host system and its files.

It uses `systemd-nspawn` containers with a read-only Nix store and restricted connections to the host's Wayland (optionally through [wl-proxy](https://github.com/mahkoh/wl-proxy)) and PipeWire sockets. Sandboxed agents can install packages without redownloading them or duplicating space on drive, and spawn native windows, without direct access to the host's display or microphone/sound card.

This is meant for personal sandboxes that get modified on the fly. For declarative/reproducible environments, Docker or Podman are a better fit. For stronger isolation, use a virtual machine.

## Requirements

- Linux with `systemd-nspawn`/`machinectl`, and a kernel with idmapped mounts
- Multi-user Nix (the daemon)
- A Wayland compositor with `security-context-v1` (KWin, GNOME, sway, Hyprland, ...)
- PipeWire with WirePlumber ≥ 0.5.19

## Usage

```sh
sudo NAME=box ./int-container.sh create
sudo NAME=box ./int-container.sh start --bind=$HOME/proj:/home/agent/proj:idmap
sudo NAME=box ./int-container.sh shell
sudo NAME=box ./int-container.sh mic on|off|status #(off by default)
sudo NAME=box ./int-container.sh stop
sudo NAME=box ./int-container.sh destroy
```

Options for `start`, set like `NAME`:

- `WITH_PROXY=1`: only let allowlisted Wayland protocols through, and label windows with the container's name (`ICON=sandbox` adds a shield icon).
- `NET=internet`: block this machine and the local network (`DNS=...` changes the DNS server).
- `WITH_GPU=0`: no GPU access.
- ICON=sandbox: with the proxy, give the container's windows a shield icon (ICON=native, the default, keeps their own).

Inside the container, install software with `np add nixpkgs#firefox` (also `np list`, `np remove`, `np upgrade --all`).

## How it works

- **Files:** Programs come from the host's `/nix/store` (read-only). Installs go through the host's Nix daemon into the agent's own mutable profile.
- **Wayland:** A patched `wl-security-context` ([audit](wl-security-context/AUDIT.md)) creates a restricted socket, and the compositor decides what to hide from it. `WITH_PROXY=1` filters on top of that using wl-proxy.
- **Sound:** The container only sees its own output and mic devices. `start` refuses to run if it can see anything else.
- **Network:** Shared with the host, unless `NET=internet` is set. That also filters the host's Nix daemon, which could otherwise connect on the container's behalf.
- **Window labels and icons**: The proxy prefixes window titles with the container's name and can replace their icon, so they can be told apart from the host's windows. Without the proxy, windows are not marked.

## Known limitations / TO-DO

- Needs `sudo`.
- The container shares the host's kernel, can talk to its Nix daemon, and can read everything in `/nix/store`. By default it also gets the GPU and the host's network.
- Without the proxy, KDE lets sandboxed apps cover the screen with overlays and change display settings by default.
- `NET=internet` has no IPv6 and can't reach local servers, even the container's own. It still shows the host's network interfaces and the addresses of devices it recently talked to. The Nix daemon stays filtered until reboot, and needs `systemd-resolved`.
- Tested on a single Fedora/KDE desktop and on a headless PipeWire/sway test rig.

## License note

The upstream [wl-security-context](https://github.com/OkamiW/wl-security-context) has no license file. The patched copy here is for testing; don't redistribute it without the author's permission.
