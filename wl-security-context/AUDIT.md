# Audit of wl-security-context (upstream `aa22e26`, github.com/OkamiW/wl-security-context)

Audited 2026-12-02. Tested against headless sway 1.9 (wlroots), as root and
as an unprivileged user.

## Project

- 323 lines of C, one file. Depends only on libwayland-client (and
  wayland-protocols / wayland-scanner at build time). No network, no setuid,
  no config files, no third-party code.
- 2 commits (2025-03-14/15), one author. No activity since: treat it as
  unmaintained.
- **No LICENSE file.** By default that means all rights reserved: fine to read
  and use privately, but this modified copy should not be redistributed
  without the author's permission.

## What it does

Connects to the compositor, creates a listening socket, registers it with
`wp_security_context_manager_v1` (engine `wl-security-context`, app id =
program name), then runs PROGRAM in a new user+mount namespace with the new
socket bind-mounted over `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY`. A forked child
keeps the "close" pipe open until PROGRAM exits, then removes the socket.

Protocol use is correct (commit, close_fd semantics, nested contexts are
refused by the compositor).

## Verified results (sway)

| Client | Globals |
|---|---|
| raw socket | 44 |
| through wl-security-context | 29 |

Hidden from restricted clients: data-control (clipboard), screencopy,
export-dmabuf, foreign-toplevel (window list), layer-shell (overlays),
virtual keyboard/pointer, input-method, keyboard-shortcuts-inhibit,
input-inhibit, session-lock, gamma, output management/power, and the
security-context manager itself (so no "looser" nested context).

## Findings

### Bugs (fixed in this copy)

1. **Absolute `WAYLAND_DISPLAY` broken** (confirmed): the path was built from
   `XDG_RUNTIME_DIR` instead of the display name, so connecting fails (or
   crashes if `XDG_RUNTIME_DIR` is unset).
2. **`pidfd_open()` failure path** (by reading): it jumps back to the cleanup
   label after cleanup already ran: double `close`, double
   `wp_security_context_manager_v1_destroy`, double `wl_display_disconnect`
   (use-after-free), then loops. Only reachable on kernels < 5.3.
3. **Socket in world-writable `/dev/shm`**: `mkstemp` → `close` → `unlink` →
   `bind` leaves a window where another local user can take the name (denial
   of service only; `bind` won't follow a planted file).
4. `listen(fd, 0)`: tiny backlog; harmless in practice.

### Security model (by design, documented, not "fixed")

5. **Wrap mode only tags the program; it is not a sandbox.** The program keeps
   your files, D-Bus session (e.g. could ask systemd to start something
   outside), etc. It is only protection against *cooperative* programs.
6. **As root, the wrapped program can `umount` the bind mount** and get the
   raw socket back (confirmed: 29 → 44). As a normal user this failed in my
   tests (no capabilities after exec; nested user namespaces get the mount
   locked), and reaching the raw socket via `/proc/<pid>/root` was denied.

Neither matters for this project: there the socket is created on the host and
bind-mounted into an nspawn container that never sees the raw socket.

## Changes in this copy

- **Listener mode** `-s PATH`: create a restricted socket at PATH and keep it
  until SIGINT/SIGTERM/SIGHUP. The socket is bound under a temporary name and
  renamed into place only after the compositor accepted the context, so
  "PATH exists" means "ready". Refuses to replace a non-socket or a live
  socket; replaces a stale one.
- `-e/--engine`, `-a/--app-id`, `-i/--instance-id` options.
- Fixes 1–4 above; wrap mode uses a private `0700` dir under
  `XDG_RUNTIME_DIR`; sockets are created owner-only (umask 077).
- Option parsing stops at PROGRAM, so its own flags pass through.

Tested (sway, unprivileged user): wrap mode 29 globals; absolute
`WAYLAND_DISPLAY` works; listener mode 29 globals for multiple clients;
"in use" / "not a socket" guards; socket removed on SIGTERM; no leftovers.
Builds with the project's `werror=true`, `warning_level=3` (gcc 13).

## Not verified

- KWin, GNOME (Mutter), Hyprland: what each hides depends on the compositor,
  and some might treat the engine name `org.flatpak` specially. Check with
  `wayland-info` through the socket.
