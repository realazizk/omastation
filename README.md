# omastation

**Your [Omarchy](https://omarchy.org/) (Hyprland) or KDE Plasma Wayland desktop, from anywhere. It feels like Windows RDP.**

Open Remote Desktop on your laptop, type your password, and you're at your desk: the same
windows and workspaces, fitted to the screen in front of you, with a pointer that never lags.
Disconnect and the desk locks before its screens come back on. Sit down at it later and sign
in: everything is where you left it.

No permission prompts, no second desktop, no unlocked screen glowing at your desk.

- **Your real session**, not a copy. Workspaces and windows move to the client's screens and
  come back as they were; the desk goes dark, its keyboard and mouse fenced, its speakers muted.
- **A pointer that never lags.** Your client draws it, as with Windows.
- **Fits any screen.** Size, DPI and monitors follow your client live, as you resize the window
  or drag it to another display.
- **Built for Omarchy / Hyprland and KDE Plasma 6.4+ Wayland.** Auto-detects the running
  compositor (`--backend auto`, or force `--backend hyprland` / `--backend kde`), signs into
  your session's lock screen automatically with NLA, and locks it before restoring physical
  monitors on disconnect or after a crash. Sign in at the desk and the desk takes over.
- **Your keyboard, your bindings.** The client's layout is picked for you, compositor bindings
  and key repeat just work, and a Mac gets Option + drag for SUPER / Meta + drag.
- **Survives bad Wi-Fi.** Drop out and reconnect within 2 minutes: same session, desk still
  dark. Quality follows your bandwidth, and a still screen sharpens to pixel-perfect.
- **Windows clients just work**, because omastation speaks RDP the way Windows does.
- **And the rest:** sound and microphone, copy and paste with files, your client's drives in
  `~/RDP Drives`, RemoteApp, touch and pen.

## Get started

The latest release:

```sh
yay -S omastation-bin
```

Or the latest main:

```sh
yay -S omastation-git
```

Then:

```sh
omastation passwd                                        # your Linux login password
sudo systemctl enable --now omastation-helper@$(id -u)   # fences the desk's input
systemctl --user enable --now omastation                 # the server
sudo ufw allow omastation                                # port 3389, TCP and UDP
```

Then connect from any RDP client with your Linux user name and password.

## Compositor backends

With `--desktop`, omastation detects the active compositor automatically (`--backend auto`):

- **Hyprland / Omarchy** (`--backend hyprland`): selected when `HYPRLAND_INSTANCE_SIGNATURE` is
  set. Uses Hyprland IPC, `ext-image-copy-capture-v1`, virtual pointer/keyboard protocols, and
  omastation's Hyprland plugin (built automatically on install and Hyprland upgrades when
  Hyprland and its headers are present).
- **KDE Plasma 6.4+ Wayland** (`--backend kde`): selected when `KDE_FULL_SESSION`,
  `XDG_CURRENT_DESKTOP=KDE`, or `XDG_SESSION_DESKTOP=plasma` is set. Core KDE works without any
  C++ plugin, and an optional KWin C++ plugin (built automatically on install and KWin upgrades
  when `kwin` and its headers are present via `/usr/lib/omastation/omastation-kwin-plugin-build`)
  adds full parity for protected windows and system bell:
  - **Virtual displays & multi-monitor:** dynamic virtual outputs with live resize, fractional
    scaling, and console fencing via `zkde_screencast_unstable_v1` and `kde_output_management_v2`.
  - **Capture & cursor:** PipeWire DMA-BUF capture (with MemFd fallback) and client-drawn
    hardware cursor metadata (`SPA_META_Cursor`, excluded from video frames).
  - **Input:** keyboard, mouse, touch, and pen injection via KWin EIS
    (`org.kde.KWin.EIS.RemoteDesktop` / `libei`), client KLID layout switching (`org.kde.keyboard`),
    host key-repeat suppression, and Option + drag (`kwinrc` `CommandAllKey`).
  - **Locking & NLA unlock:** `org.freedesktop.ScreenSaver` lock monitoring/locking and automatic
    `kscreenlocker` unlock using the authenticated NLA session.
  - **Windows, privacy & RemoteApp:** floating window fitting, window placement restore,
    `excludeFromCapture` privacy, and RemoteApp (`MS-RDPERP`) via a lightweight KWin JS bridge.
  - **Optional KWin C++ plugin (`omastation.so`):** shows `excludeFromCapture` protected windows
    inside `omastation`'s own `Virtual-RDP-*` streams while keeping them hidden from every other
    screencast client (even capturing the same `Virtual-RDP-*` output concurrently), and forwards
    `xdg-system-bell-v1` rings to RDP `Play Sound`.
  - **Clipboard, audio, drives & crash recovery:** `ext-data-control-v1` clipboard with files,
    PipeWire speaker/microphone redirection, FUSE3 client drives, and fail-closed crash recovery
    (`omastation-recover` unloads the bridge, restores `kwinrc`/`kxkbrc`/`kcminputrc`, confirms
    the session is locked, and restores physical outputs via `omastation kde-recover-outputs`
    with `kscreen-doctor` fallback).
  - Ships `/usr/share/applications/omastation.desktop` (`NoDisplay=true`) for zero-prompt
    interface access on Plasma 6.0–6.5; unsandboxed native sessions work out-of-the-box on
    Plasma 6.6+ / 6.8+.

### Dependencies & cross-distro notes

- **Optional compositor dependencies:** `hyprland` (Hyprland backend), `kwin` (KDE Plasma
  Wayland backend), and `kscreen` (optional `kscreen-doctor` fallback for KDE crash recovery).
  Neither compositor is hard-required by the package, so KDE-only machines do not need Hyprland.
- **Required runtime libraries:** includes lightweight `libei` and `systemd-libs` alongside
  PipeWire (`libpipewire`), `fuse3`, VA-API / Vulkan / Mesa, `libxkbcommon`, OpenSSL, PAM,
  audio codecs (`opus`, `libfdk-aac`, `gsm`), and `jq`.
- **PAM service name (non-Arch distros):** `omastation` authenticates against the
  `system-remote-login` PAM service by default (shipped by Arch and Omarchy). When `--pam-service`
  is not passed and `/etc/pam.d/system-remote-login` does not exist, it automatically falls back
  to `/etc/pam.d/remote` (used on Fedora and similar distributions) when present. On distributions
  with another PAM service name, pass `--pam-service <name>` to both `omastation passwd` and
  `omastation --desktop` (for example in a `systemctl --user edit omastation` override).

## License

MIT, see [LICENSE](LICENSE).
