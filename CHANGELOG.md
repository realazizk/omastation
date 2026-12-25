# Changelog

## 0.1.3

- Fixed: RDP connections failing with `BadResponse` on Hyprland 0.57.2 when a special or named workspace has no numeric `id` (such as `special:minimized`) (#24)
- Fixed: RemoteApp window tracking and placement checks for open special workspaces and named workspaces without numeric IDs, non-numeric `movewindowv2` events, and special workspace selectors on Hyprland 0.57.2
- Fixed: headless fallback Lua commands when an active named workspace has `w.id == nil` on Hyprland 0.57.2
- Fixed: use-after-free of hotplugged monitor descriptions in `Desktop.recordMonitor`, submap isolation in Option + drag (`altdrag`), non-UTF-8 sanitization in Hyprland JSON parsers, and non-positive monitor scale guards in `console.rdpBaseX`

## 0.1.2

- Packaging: build release packages for all x86-64 microarchitecture levels (`x86_64`, `x86_64_v2`, `x86_64_v3`, `x86_64_v4`); `omastation-bin` now automatically selects the highest level supported by the target CPU at install time (override with `OMASTATION_CPU`)
- Packaging: align `omastation-git` CPU detection with `x86_64_v4` and `OMASTATION_CPU`, and harden AUR auto-publish SSH setup in the release workflow

## 0.1.1

- Fixed: Omarchy 4.6.1's moved workspace blocks state file (`~/.local/state/omarchy/monitors/workspaces`, with fallback to `~/.local/state/omarchy/monitor-workspaces`)
- Fixed: Option + drag mouse bindings for macOS clients on Hyprland 0.57.2 (`HL.Dispatcher(...)` / `function:...` and `mouse = true`)
- Packaging: remind to restart `omastation.service` (and `omastation-helper`) after an upgrade

## 0.1.0

The first release, published on the AUR as `omastation-bin` and `omastation-git`.

- GPU capture and software H.264 (#5)
- Client-drawn pointer through the plugin (#7)
- Floating windows stay on screen after an RDP resize (#9)
- A machine without a monitor is locked before omastation listens (#12)
- `--lock-at-start` locks the session before listening, even with a monitor lit (#15)
- Fixed: VA-API odd sizes, clipboard format names, decoder fuzzing, transparent pointer (#8)
- Fixed: the desk's workspaces keep their numbers over RDP under Omarchy (#10, #14)
- Fixed: a client that stops answering for its clipboard no longer stalls the desktop (#11)
- Fixed: packages are built for the machine's x86-64 level, not its exact CPU (#13)
- Fixed: Omarchy's bar shows the right workspace after a connect (#16)
- Fixed: builds against OpenSSL 4 (#17)
- Supports Hyprland 0.57.2 (#20)
