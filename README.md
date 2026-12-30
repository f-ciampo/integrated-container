# Desktop-integrated sandbox containers

> **⚠️ TOOL IN EARLY DEVELOPMENT, USE FOR TESTING PURPOSES ONLY!**

This project sets up sandboxed `systemd-nspawn` containers that integrate with the desktop like ordinary apps, showing their windows and sound normally, while the sandbox decides what they can reach. The main use case is running LLM agents and the GUI apps they use.

## Why not an existing tool?

The usual ways of sandboxing an agent come with different tradeoffs. Docker and Podman are built around reproducible images, which suits large teams and deployment more than a personal sandbox that keeps changing. Virtual machines have great isolation, but they are heavy (their own RAM, disk and OS updates) and only loosely attach to your desktop. Traditional persistent containers (LXC/Incus, plain nspawn) each carry a full copy of a distro, and usually need the raw host sockets for GUI and sound. Distrobox and toolbox blend nicely into the desktop but share your home folder and session, so they don't really work for isolation.

Because of these limitations, people often end up:

- Loosening the sandbox (sharing their home folder, D-Bus or raw desktop sockets) just to make things work.
- Running agents directly on their system.
- Keeping the sandbox at arm's length, running agents headless and only inspecting the results, or letting the agent configure and manage the sandbox, since working inside it is tedious.
- Treating a container meant to be rebuilt as permanent, then never updating it, because rebuilding would lose their changes or take too long.

This project instead combines persistent containers with a shared Nix store. Containers are long-lived systems you modify in place. Packages come from the host's store, so anything already there is neither stored nor downloaded again, which keeps container creation fast and stops the machine filling up with duplicate copies of the same packages. GUI apps and sound go through restricted sockets rather than the raw ones, and a container only gets a microphone while you switch it on.

It's also light, with little overhead. Containers share the host kernel, so programs run at essentially native speed, GPU included. A program used by several containers is loaded into memory only once, and windows and sound can reach the compositor and PipeWire directly.

This means you can work side by side with the model as if it were installed on your own system, and use the same windows it does as if they were native, while it only gets access to what you hand it.

## Requirements

- Linux with `systemd-nspawn`/`machinectl`, and a kernel with idmapped mounts
- Multi-user Nix (the daemon)
- A Wayland compositor with `security-context-v1` (KWin, GNOME, sway, Hyprland, ...)
- PipeWire with WirePlumber ≥ 0.5.19

## Usage

```sh
sudo NAME=box ./int-container.sh create
sudo NAME=box ./int-container.sh start --bind=$HOME/proj:/home/agent/proj:idmap
sudo NAME=box WITH_PROXY=1 ./int-container.sh start   # don't rely on the compositor's filtering
sudo NAME=box NET=internet ./int-container.sh start   # no access to this machine or the local network
sudo NAME=box ./int-container.sh shell                # second shell
sudo NAME=box ./int-container.sh stop                 # or press Ctrl-] three times in its terminal
sudo NAME=box ./int-container.sh mic on|off|status    # give the container a mic, or take it away
sudo NAME=box ./int-container.sh destroy
```

`NAME` picks the container, so you can run several. Inside the container, install software with `np add nixpkgs#firefox` (also `np list`, `np remove`, `np upgrade --all`).

## How it works

- **Files:** The container's rootfs is nearly empty, all programs come from the host's `/nix/store` (read-only). Installs go through the host Nix daemon into a per-container profile.
- **GUI:** The patched `wl-security-context` (in `wl-security-context/`, see `AUDIT.md`) creates a fresh Wayland socket with a security context attached. The compositor hides privileged protocols (screen capture, clipboard snooping, input injection) from clients of that socket.
- **GUI proxy (optional):** `WITH_PROXY=1` adds `wl-sandbox-proxy` (built on [wl-proxy](https://github.com/mahkoh/wl-proxy)) on top. It only lets allowlisted protocols through and prefixes window titles with the container's name. `ICON=sandbox` also gives its windows a shield icon (`ICON=native` keeps their own). Only messages are proxied; window contents are never copied. The first use builds it.
- **Sound:** `pw-container` creates a PipeWire socket whose clients carry a tag they can't change. A WirePlumber rule file for that tag hides everything except the container's own output and mic devices, and `start` refuses to run if that socket turns out to see anything else.
- **Network:** Shared with the host. `NET=internet` makes systemd block everything but the public internet, both for the container and for the host's Nix daemon, which could otherwise connect on its behalf. The container then uses a public DNS server (`DNS=...` to change it).
- **Also passed through:** GPU (render node) and host fonts (read-only).

## Known limitations

- Needs `sudo`. The `systemd-nspawn` features this relies on are only available when it is invoked with privileges (we are looking for a way around it).
- Without the proxy, what the compositor hides is the compositor's choice. KWin, for example, leaves display settings and overlays available.
- The proxy is a prototype and has not been audited. Apps that draw their own title bar (Firefox, GTK) only show the label in the taskbar and window switcher.
- Native icons only show if the app sends its own image or the host has an icon by that name.
- `NET=internet` has no IPv6 and can't reach local servers, even the container's own. It hides neither the host's network interfaces nor the addresses of devices it recently talked to. The Nix daemon stays filtered until reboot, and needs `systemd-resolved`.
- Tested on a single Fedora/KDE desktop and on a headless PipeWire/sway test rig. Expect rough edges.

## License note

The upstream `wl-security-context` has no license file. The patched copy here is for testing; don't redistribute it without the author's permission.
