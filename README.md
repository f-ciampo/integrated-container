# Desktop-integrated sandbox containers

> **⚠️ Very early development. Use it for testing only.**

This project creates sandboxed `systemd-nspawn` containers that integrate with your desktop: their windows and sound appear on your desktop like native apps, while the sandbox controls what they can reach. Its main use case is running LLM agents and the GUI apps they use.

## Why not an existing tool?

The usual ways to sandbox an agent each come with a trade-off. Docker and Podman are built around reproducible images, which suits teams and deployment more than a personal sandbox you keep changing. Virtual machines isolate well, but they're heavy (each one has its own RAM, disk and OS updates) and only loosely connected to your desktop. Traditional persistent containers (LXC/Incus, plain nspawn) each carry a full copy of a distro and usually need the raw host sockets for GUI and sound. distrobox and toolbox integrate nicely with the desktop, but share your home folder and session, so they don't really isolate.

Because of this friction, people often end up:

- Loosening the sandbox (sharing their home folder, D-Bus or raw desktop sockets) to get things working.
- Running agents directly on their system.
- Keeping the sandbox at arm's length: running agents headless and only looking at the results, or letting the agent set up and manage the sandbox, because working inside it themselves is tedious.
- Treating a container meant to be rebuilt as permanent, and then not updating it because rebuilding would lose their changes or take too long.

This project combines persistent containers with a shared Nix store. Containers are long-lived systems you modify in place. Packages come from the host's store, so anything already there is neither stored nor downloaded again, which keeps container creation fast and puts less load on package servers. GUI apps and sound go through restricted sockets rather than the raw ones, and a container only gets a microphone while you switch it on.

It's also light. Containers share the host kernel, so programs run at essentially native speed, GPU included. A program used in several containers is loaded into memory once, and windows and sound reach the compositor and PipeWire directly, with no proxy in between. None of this has been benchmarked yet.

The result: you can work alongside the model as if it were installed on your system and interact with the same windows it does as if they were native, while it only gets access to what you give it.

## Requirements

- Linux with `systemd-nspawn`/`machinectl`, and a kernel with idmapped mounts
- Multi-user Nix (the daemon)
- A Wayland compositor with `security-context-v1` (KWin, GNOME, sway, Hyprland, …)
- PipeWire with **WirePlumber ≥ 0.5.19**

## Usage

`<script>` is the script in this repository.

```sh
sudo NAME=box ./<script> create
sudo NAME=box ./<script> start --bind=$HOME/proj:/home/agent/proj:idmap
sudo NAME=box ./<script> shell                # second shell
sudo NAME=box ./<script> mic on|off|status    # give the container a mic, or take it away
sudo NAME=box ./<script> destroy
```

Inside the container, install software with `np add nixpkgs#firefox` (also `np list`, `np remove`, `np upgrade --all`).

## How it works (short)

- **Files:** the container's rootfs is nearly empty; all programs come from the host's `/nix/store` (read-only). Installs go through the host Nix daemon into a per-container profile.
- **GUI:** the patched `wl-security-context` (in `wl-security-context/`; see `AUDIT.md`) creates a fresh Wayland socket with a security context attached. The compositor hides privileged protocols (screen capture, clipboard snooping, input injection) from its clients.
- **Sound:** `pw-container` creates a PipeWire socket whose clients carry a tag they can't change. A WirePlumber rule file for that tag hides everything except the container's own output and mic devices, and `start` refuses to run if the container's socket can see anything else.
- **Also passed through:** GPU (render node), host fonts (read-only), and the host network (shared).

## Known limitations

- Needs `sudo`. Running it without root isn't solved yet.
- What the compositor hides is the compositor's choice. Future versions will use a full proxy that also makes it clear which windows are from the sandbox.
- Apps that only use PipeWire directly need its config; PulseAudio apps work through an in-container `pipewire-pulse`.
- Tested on a single Fedora/KDE desktop and on a headless PipeWire/sway test rig. Expect rough edges.

## License note

The upstream `wl-security-context` has no license file. The patched copy here is for testing; don't redistribute it without the author's permission.
