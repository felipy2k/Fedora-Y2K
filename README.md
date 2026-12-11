# 🐧 Fedora Y2K — Post-Install Setup Script

> An interactive post-installation script for **Fedora Workstation 44+** (reference machine: **Fedora 45 + GNOME 51**).  
> Automates everything from repositories and codecs to drivers, apps, extensions, and visual settings — through a clean modular menu.

---

## ⚠️ Before you start — Disable Secure Boot

**Secure Boot must be disabled in your BIOS/UEFI before running this script** (or the akmods signing key must already be enrolled).

The NVIDIA driver (`akmod-nvidia`) is a kernel module that requires signing to work with Secure Boot enabled. If Secure Boot is on and the key is not enrolled, the script pauses the NVIDIA step instead of installing a driver that would not load.

> 💡 **How to disable Secure Boot:**
> 1. Restart your computer and enter BIOS/UEFI (usually `F2`, `F10`, `F12` or `Del` during boot)
> 2. Navigate to the **Security** or **Boot** tab
> 3. Find **Secure Boot** and set it to **Disabled**
> 4. Save and exit (`F10`)
> 5. Boot into Fedora and run the script

> 🔵 **Don't have an NVIDIA GPU?** You can skip this step — Secure Boot won't affect the rest of the installation.

---

## 💾 Disk Space Requirements

> Sizes reflect **installed size on disk**, not download size.  
> Flatpak runtimes (GNOME, KDE) are shared between apps and counted once.

| 🗂️ Component | 💿 Size | 📝 Notes |
|---|---|---|
| 🎬 Codecs (ffmpeg + GStreamer + HEIC/DVD/VLC extras) | ~40 MB | |
| 🌐 Browsers (Chrome + Firefox + Tor) | ~350 MB | |
| 🎥 Multimedia apps (VLC, Audacity, Darktable, HandBrake, EasyEffects, OBS) | ~300 MB | |
| 🎨 Graphics / 3D (Inkscape, Blender) | ~400 MB | Blender alone is ~300 MB |
| 🖥️ GNOME apps + Utilities | ~300 MB | |
| 🖼️ Papirus icon theme | ~195 MB | Large — hundreds of icon variants |
| 📝 FreeOffice 2024 | ~700 MB | |
| 🤖 Third-party apps (ChatGPT, balenaEtcher, Ventoy, LACT, PXPlay, OpenLogi) | ~850 MB | Electron apps are the bulk of it |
| 🎮 Steam (RPM package) | ~2 MB | Tiny package — bootstraps on first launch |
| 🎮 Steam runtime (downloaded on first launch) | ~1.5 GB | Downloaded by Steam itself, not by the script |
| 📱 Flatpaks (27 apps + GNOME/KDE runtimes) | ~3.7 GB | Largest single component |
| 🟢 NVIDIA driver (akmod + libs) | ~250 MB | Only if NVIDIA GPU present |
| 🧪 CUDA Toolkit (nvcc, cuBLAS, headers) | ~4.0 GB | **Optional** — prompted during install |

### Totals

| 🗂️ Scenario | 💿 Disk Used | 💡 Recommended Free Space |
|---|---|---|
| Base (RPMs + third-party + FreeOffice + Flatpaks, no Steam runtime) | ~7 GB | **9 GB** |
| + Steam runtime (typical gaming setup) | ~8.5 GB | **11 GB** |
| + NVIDIA driver | ~8.8 GB | **11 GB** |
| + CUDA Toolkit | ~12.8 GB | **15 GB** |

> ⚠️ The script checks for **15 GB free** before running option **[1] Run EVERYTHING** — this safely covers the full scenario including CUDA. If you are skipping CUDA, 11 GB is sufficient.

---

## 🚀 Quick Start

```bash
git clone https://github.com/felipy2k/fedora-Y2K.git
cd fedora-Y2K
bash Fedora-Y2K.sh
```

> ⚠️ **Do not run as root.** The script uses `sudo` internally where needed.

---

## 🗂️ Menu

```
╔═══════════════════════════════════════════════════════════════╗
║          Fedora - Custom Post-Install Setup                   ║
║          Revision: 2026.12.11-r20 | User: <you>               ║
╠═══════════════════════════════════════════════════════════════╣
║  [1] Run EVERYTHING (recommended)                             ║
║  [2] Update system only                                       ║
║  [3] Remove bloatware only                                    ║
║  [4] Install RPM/third-party apps + FreeOffice                ║
║  [5] Install Flatpaks only                                    ║
║  [6] Install NVIDIA driver + CUDA only                        ║
║  [7] Install GNOME extensions only                            ║
║  [8] Apply visual settings only                               ║
║  [9] Final verification                                       ║
║  [0] Exit                                                     ║
║  [r] Exit and reboot the system                               ║
╚═══════════════════════════════════════════════════════════════╝
```

**Option [1] Run EVERYTHING** — correct execution order guaranteed:

```
repos → update → RPMs/3rd-party → FreeOffice → Flatpaks → NVIDIA → Extensions → Remove bloat → Settings → best=False → Verify
```

Run `bash Fedora-Y2K.sh --version` to print the revision.

---

## ✨ What gets installed

### 📦 Repositories
| | |
|---|---|
| 🔴 | RPM Fusion Free + Nonfree + Tainted |
| 🌐 | Google Chrome |
| 🔓 | fedora-cisco-openh264 (H.264 for Firefox/WebRTC) |
| 📝 | SoftMaker (FreeOffice updates, signed) |
| 💿 | COPR `karlisk/ventoy` |
| 🎛️ | COPR `ilyaz/LACT` (LACT's own developer) |
| 🛡️ | NordVPN (added by its official installer) |

---

### 🎬 Multimedia Codecs
- 🔄 Swaps `ffmpeg-free` → full `ffmpeg` (H.264, H.265, AAC, MP3…) — **idempotent**
- 🎛️ Full GStreamer stack — **DNF5 compatible** (individual packages, no broken group commands)
- 🔐 OpenH264 (Cisco) for Firefox/WebRTC
- 🖼️ `libheif-freeworld` → HEIC/HEIF photos (iPhone) in Loupe and thumbnails
- 💿 `libdvdcss` → encrypted DVD playback (RPM Fusion tainted)
- 🎞️ `vlc-plugins-freeworld` → H.264/HEVC/AAC in Fedora's VLC build
- ⚡ Hardware acceleration auto-detected by GPU (numeric PCI vendor IDs):
  - 🔴 **AMD** → `mesa-va-drivers-freeworld` + `mesa-vdpau-drivers-freeworld`
  - 🔵 **Intel** → full `intel-media-driver` (swapped in for Fedora's stripped `libva-intel-media-driver`) + `libva-intel-driver` for older chips
  - 🟢 **NVIDIA** → `libva-nvidia-driver`, installed by the dedicated driver section
- ✅ Final verification `[9]` checks every codec package and the hardware decode driver for your GPU

---

### 🖥️ NVIDIA Driver + CUDA
- 🔍 GPU detection via PCI class/vendor IDs, with a sysfs fallback when `lspci` is missing
- 🔐 Secure Boot check — pauses if the akmods key is not enrolled
- 📦 RPM Fusion: `akmod-nvidia`, `xorg-x11-drv-nvidia-cuda`, `nvidia-settings`, `libva-nvidia-driver`
- 🔨 Builds the module for the **newest installed kernel** and regenerates its initramfs
- ⚡ Enables power services: `nvidia-hibernate`, `nvidia-resume`, `nvidia-suspend`
- 🧪 Optional: full CUDA Toolkit (`nvcc`, cuBLAS, headers) via official NVIDIA repo — RPM Fusion drivers are protected from replacement
- 🟢 **GPU detected** → shows the device and asks to confirm
- 🟡 **GPU not detected** → explains why and still lets you install (onboard GPU active, or card not yet inserted)

---

### 📥 RPM Packages

| 🗂️ Category | 📦 Apps |
|---|---|
| 🌐 Browsers | Firefox, Google Chrome, Tor Browser |
| 🎬 Multimedia | VLC, Audacity, Darktable, HandBrake, EasyEffects, OBS Studio (+ DistroAV plugin), Calf |
| 🎨 Graphics / 3D | Inkscape, Blender, Drawing |
| 🎮 Gaming | Steam, Bottles, DreamChess |
| 🖥️ GNOME Apps | Tweaks, Settings, Files, Ptyxis, Software, Backups (Déjà Dup), Boxes, Camera (Snapshot), Calculator, Calendar, Characters, Clocks, Contacts, Disks, Disk Usage, Document Scanner, Evince, Papers, Loupe, File Roller, Fonts, Color, Logs, System Monitor, Parental Controls, Problem Reporting |
| 🔧 Utilities | Timeshift, Deskflow, qBittorrent, Remmina (RDP/VNC), lm_sensors, fastfetch, pipx, git, wget, fuse-libs |
| 📺 Media server | Jellyfin (server) + Rygel |

### 🤖 Third-party apps

| App | Source | Updates |
|---|---|---|
| **ChatGPT** | Official OpenAI RPM (signed repo added on install) | `dnf upgrade` |
| **OpenLogi** | GitHub release v0.8.1, SHA-256 pinned | Manual |
| **balenaEtcher** | Latest official GitHub RPM | Manual (re-run `[4]`) |
| **Ventoy** | COPR `karlisk/ventoy` | `dnf upgrade` |
| **LACT** | Developer's COPR `ilyaz/LACT` (fallback: official GitHub Fedora RPM) + `lactd` daemon enabled (GPU clocks, fans, power limit, undervolt; replaces a Flathub copy if present) | `dnf upgrade` |
| **PXPlay** | Latest official AppImage → `~/Applications` + menu launcher | Manual (license key required) |
| **NordVPN** | Official installer — CLI + GUI | `dnf upgrade` |
| **FreeOffice 2024** | SoftMaker repo + resumable download (survives SoftMaker's slow/stalling servers; re-running continues it); LibreOffice removed right after | `dnf upgrade` |

---

### 📱 Flatpaks (Flathub)

| 🗂️ Category | 📦 Apps |
|---|---|
| 🔧 System | Extension Manager, Resources, Flatseal, File Shredder, LocalSend, Switcheroo, Podman Desktop, IP Lookup, Connections* |
| 🎬 Multimedia | Shotcut, Video Trimmer, Cameractrls, Converseen, Moonfin, Playlifin |
| 🧠 Productivity | GIMP, FreeCAD, Upscayl, Exhibit |
| 🎵 Entertainment / Social | Telegram, Discord, Blanket, Shortwave, Podcasts, Color Picker (Gcolor3), Sticky Notes, Alpaca |

\* Connections is installed from the Fedora Flatpak registry.

---

### 🧩 GNOME Extensions

| 🔌 Extension | 📋 Purpose |
|---|---|
| Alphabetical App Grid | Sorts app grid alphabetically |
| AppIndicator Support | System tray icons |
| Blur my Shell | Blur effect on panel, dash and overview |
| Bring Out Submenu Of Power Off Button | Expands power menu options |
| Caffeine | Prevent sleep/suspend |
| Clipboard Indicator | Clipboard history manager |
| GSConnect | KDE Connect integration — **installed but left disabled** |
| Tiling Shell | Window tiling manager |
| Vitals | CPU, RAM, temp, fan, network in panel (uses `lm_sensors`) |

---

### 🎯 Default Apps & Settings

| ⚙️ Setting | 🎯 Value |
|---|---|
| 🌐 Web browser | Google Chrome |
| 🎬 Video player | VLC (10 MIME types, verified after setting) |
| 🎵 Audio player | VLC (9 MIME types, verified after setting) |
| 🪟 Title bar | Minimize + Maximize + Close (right side) |
| 🚀 Dash favorites | Chrome · Files · Text Editor · Ptyxis · Calculator |
| 👆 Chrome touchpad | Two-finger swipe back/forward (Wayland sessions only) |

---

### 🧹 Bloatware Removed

Each replacement is checked first — if the replacement failed to install, the original app is **kept**.

| ❌ Removed | 🔁 Only if installed |
|---|---|
| LibreOffice | FreeOffice |
| Showtime, Totem, GNOME Music, Rhythmbox, Decibels | VLC |
| GNOME Terminal | Ptyxis |
| Extensions app (`gnome-extensions-app`) | Extension Manager |
| Fedora Media Writer | balenaEtcher or Ventoy |
| Cheese | Snapshot |
| Piper | OpenLogi |
| GNOME Tour, Weather, Maps, Yelp, dconf-editor, htop, JACK | — (always) |

---

### 🎨 Visual Settings

| 🎨 | |
|---|---|
| 🖼️ | Icon theme: **Papirus** |
| 🌑 | Color scheme: **Dark mode** |
| 🕐 | Clock with date and seconds |
| 🪟 | Minimize + Maximize buttons on title bar |
| 🚀 | Dash favorites configured |
| 👆 | Chrome Wayland touchpad gestures |
| 🌌 | Wallpaper applied automatically |

![Wallpaper Preview](https://raw.githubusercontent.com/felipy2k/Fedora-Y2K/main/Y2K_Wallpaper.jpeg)

---

## ⚙️ Requirements

| | |
|---|---|
| 🐧 | Fedora Workstation **44 or later**, traditional (not Atomic), **x86_64** |
| 🖥️ | GNOME session for options `[7]` and `[8]` (not SSH/TTY) |
| 🌐 | Internet connection |
| 🔑 | User account with `sudo` access |
| 💾 | ~15 GB free disk space (Steam + Blender + CUDA) |

---

## 📝 Important Notes

<details>
<summary>⚠️ RPM Fusion update conflicts</summary>

When Fedora publishes an update before RPM Fusion rebuilds the matching freeworld package, DNF can report dependency errors. After everything is installed, the script runs `dnf config-manager setopt best=False` so future updates skip packages that cannot be resolved yet instead of aborting. It is applied last so it never makes the initial installation silently skip packages.
</details>

<details>
<summary>🟢 NVIDIA + Secure Boot</summary>

With Secure Boot on, the script checks whether the akmods signing key is enrolled. If it is not, the NVIDIA step stops with instructions instead of installing an unsigned module. See: [RPM Fusion — Secure Boot](https://rpmfusion.org/Howto/Secure%20Boot)

**GPU not detected?** This happens when booting with the onboard GPU, inside a VM, or when pre-installing before the card is inserted. Confirm the prompt and the driver installs normally. Typical workflow: install driver → reboot → switch to NVIDIA in BIOS.
</details>

<details>
<summary>🧪 CUDA Toolkit</summary>

The RPM Fusion driver already includes the CUDA runtime for apps (Blender, OBS, etc.). The full Toolkit is optional and comes from the official NVIDIA repo. A DNF override blocks that repo from replacing RPM Fusion driver packages, and `nvcc` is added to `PATH` via `/etc/profile.d`.
</details>

<details>
<summary>🤖 Third-party sources</summary>

- **Ventoy**: community COPR. If it has no build for your Fedora version yet, the step fails with a warning and everything else continues.
- **LACT**: RPM from the developer's own COPR, because its root daemon (`lactd`) cannot run as a Flatpak. A Flathub copy is uninstalled and its leftover `lactd.service` removed so it does not override the RPM's.
- **balenaEtcher / PXPlay**: the newest stable GitHub release is resolved at run time; the SHA-256 published by GitHub is verified when available. PXPlay needs a paid license key on first launch.
- Every downloaded RPM is checked for the expected package name and architecture before installation.
</details>

<details>
<summary>🛡️ NordVPN</summary>

Installed via the official NordVPN installer (`downloads.nordcdn.com`) — handles repo, GPG key, and packages in one step. Both **CLI and GUI** are installed (`-p nordvpn-gui`). The `nordvpnd` daemon is enabled and your user is added to the `nordvpn` group. After install: `nordvpn login`. Log out and back in for the group change.
</details>

<details>
<summary>🎬 VLC as default player</summary>

The script sets VLC with `xdg-mime` and `gio mime`, then reads each MIME type back and warns about any that did not stick. Native tools are used so unrelated entries in `~/.config/mimeapps.list` are preserved.
</details>

<details>
<summary>👆 Chrome touchpad gestures</summary>

In Wayland sessions, the script makes a user-level copy of Chrome's launcher and adds `--ozone-platform=wayland` and `TouchpadOverscrollHistoryNavigation` to its `Exec` lines, preserving any flags you already have. A backup is saved before changing an existing launcher.
</details>

<details>
<summary>🛡️ Reliability & recovery</summary>

- 📋 **Logging** — timestamped log at `~/fedora-y2k-YYYYMMDD-HHMMSS.log`, with script revision and SHA-256
- 📦 **Batch + retry installs** — RPMs and Flatpaks install in one transaction; anything that fails is retried individually and every app is verified
- 🧹 **Safe cleanup** — only packages that are actually installed are passed to `dnf remove`
- 💾 **Package backup** — full RPM list saved before bloat removal
- 💿 **Disk space check** — warns if less than 15 GB free
- ⛔ **Clean cancellation** — Ctrl+C stops all further stages
- 🔄 **Idempotent** — safe to re-run; already-installed items are skipped
- ✅ **Option [9]** — full inventory check of RPMs, third-party apps, Flatpaks, extensions, defaults and NVIDIA status
</details>

---

*Made with ❤️ for Fedora users*
