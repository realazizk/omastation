# Changelog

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
