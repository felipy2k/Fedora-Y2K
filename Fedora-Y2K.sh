#!/usr/bin/env bash

set -uo pipefail

SCRIPT_VERSION="2026.12.11-r20"
if [[ "${1:-}" == --version ]]; then
  printf 'Fedora Y2K %s\n' "$SCRIPT_VERSION"
  exit 0
fi

# Setup logging — captures all output to a timestamped log file in $HOME
LOG_FILE="$HOME/fedora-y2k-$(date +%Y%m%d-%H%M%S).log"
# Keep the logger alive until the parent closes the pipe after cancellation.
exec > >(trap '' INT TERM; exec tee -i -a "$LOG_FILE") 2>&1
printf 'Fedora Y2K %s | Script: %s\nLog: %s\n' "$SCRIPT_VERSION" "$(readlink -f -- "${BASH_SOURCE[0]}")" "$LOG_FILE"
printf 'Script SHA-256: '
sha256sum -- "${BASH_SOURCE[0]}"

RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BLUE='\033[1;94m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "\n${GREEN}▶ $*${NC}"; }
step()    { echo -e "  ${CYAN}→ $*${NC}"; }
note()    { echo -e "  ${CYAN}ℹ $*${NC}"; }
warning() { echo -e "  ${YELLOW}⚠ $*${NC}"; ((WARN_COUNT++)) || true; }
fail()    { echo -e "${RED}✗ $*${NC}"; }
ok()      { echo -e "  ${GREEN}✓ $*${NC}"; }

# Counter to summarize warnings at the end
WARN_COUNT=0

# Robust try() — runs a command, logs a warning if it fails, and always
# returns 0 for ordinary failures. Cancellation (130/143) stops the script.
# NOTE: the script intentionally does NOT use `set -e`. The previous local
# `set +e / set -e` toggle was removed because it left `-e` ENABLED after
# every try() call, which could silently abort the script on the next
# unguarded command. With no global `-e`, the toggle was unnecessary.
try() {
  "$@"
  local rc=$?
  case "$rc" in
    130) handle_signal INT 130 ;;
    143) handle_signal TERM 143 ;;
  esac
  if [[ $rc -ne 0 ]]; then
    warning "Failed (exit $rc), continuing: $*"
  fi
  return 0
}

# ─────────────────────────────────────────────
# SUDO KEEPALIVE
# Validate sudo once and keep the timestamp fresh in the background so long
# install steps never pause to ask for the password again. Started lazily,
# only when a privileged action is actually chosen.
# ─────────────────────────────────────────────
SUDO_KEEPALIVE_PID=""
ensure_sudo() {
  if ! sudo -v; then
    fail "sudo authentication failed."
    return 1
  fi
  if [[ -z "$SUDO_KEEPALIVE_PID" ]]; then
    ( while kill -0 "$$" 2>/dev/null; do sudo -n true 2>/dev/null; sleep 60; done ) &>/dev/null &
    SUDO_KEEPALIVE_PID=$!
  fi
  return 0
}

cleanup() {
  [[ -n "${SUDO_KEEPALIVE_PID:-}" ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
  return 0
}
handle_signal() {
  local signal="$1" status="$2"
  # A second Ctrl+C must not interrupt cancellation reporting or EXIT cleanup.
  trap '' INT TERM
  printf '\nInstallation cancelled (%s). No further stages will run. Log: %s\n' "$signal" "$LOG_FILE" >&2
  exit "$status"
}
trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM

# ─────────────────────────────────────────────
# GRAPHICAL SESSION DETECTION
# gsettings, dconf and `gext enable` all require a running user D-Bus session.
# Running over SSH or a bare TTY would otherwise produce a flood of confusing
# errors, so the visual steps are skipped (with a clear message) in that case.
# ─────────────────────────────────────────────
has_gui_session() {
  local desktop="${XDG_CURRENT_DESKTOP:-}"
  [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] &&
    [[ "${desktop,,}" == *gnome* ]] &&
    { [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || [[ -S "/run/user/${UID}/bus" ]]; }
}

if [[ "$EUID" -eq 0 ]]; then
  fail "Do not run as root. Run as a regular user."
  exit 1
fi

FEDORA_VER="$(rpm -E %fedora)"

# Numeric PCI IDs avoid language-dependent vendor names and false matches.
gpu_devices_from_sysfs() {
  local path class vendor device seen=0
  local -a records=()
  for path in /sys/bus/pci/devices/*; do
    [[ -d "$path" ]] || continue
    read -r class < "$path/class" || return 1
    seen=1
    [[ "${class,,}" == 0x03* ]] || continue
    read -r vendor < "$path/vendor" || return 1
    read -r device < "$path/device" || return 1
    records+=("${path##*/} ${class:2:4}: ${vendor:2}:${device:2}")
  done
  [[ "$seen" -eq 1 ]] || return 1
  if [[ ${#records[@]} -gt 0 ]]; then
    printf '%s\n' "${records[@],,}"
  fi
  return 0
}

gpu_devices() {
  local devices
  if command -v lspci >/dev/null && devices=$(LC_ALL=C lspci -Dn); then
    awk '$2 ~ /^03[[:xdigit:]][[:xdigit:]]:$/ {print tolower($0)}' <<< "$devices"
    return 0
  fi
  # PCI sysfs does not require pciutils or an installed NVIDIA driver.
  gpu_devices_from_sysfs
}

gpu_vendor_present() {
  awk -v vendor="$1" '$3 ~ ("^" vendor ":") {found=1} END {exit !found}' <<< "$GPU_DEVICES"
}

find_nvcc() {
  local candidate mode="${1:-any}"
  # Prefer the system-selected Toolkit over an older compiler in PATH.
  if [[ -x /usr/local/cuda/bin/nvcc ]]; then
    printf '%s\n' /usr/local/cuda/bin/nvcc
    return 0
  fi
  while IFS= read -r candidate; do
    if [[ -x "$candidate" ]]; then printf '%s\n' "$candidate"; return 0; fi
  done < <(printf '%s\n' /usr/local/cuda-*/bin/nvcc | sort -Vr)
  # A user/Conda compiler is useful for diagnostics but must never become a
  # system-wide PATH entry written by this installer.
  if [[ "$mode" != system ]] && command -v nvcc >/dev/null; then
    command -v nvcc
    return 0
  fi
  return 1
}

protect_cuda_driver_packages() {
  local guard_file
  guard_file=$(mktemp --suffix=.repo) || return 1
  # DNF5 reads override files after the original .repo file. Use a glob so
  # existing CUDA repositories and ones added later receive the same guard.
  # Apply the guard before any DNF transaction, including when an older
  # CUDA repository configuration is already present.
  if ! printf '%s\n' '[cuda*]' \
      'excludepkgs=nvidia* libnvidia* kmod-nvidia* akmod-nvidia* xorg-x11-drv-nvidia* cuda-drivers*' > "$guard_file" ||
     ! sudo install -d -m 0755 /etc/dnf/repos.override.d ||
     ! sudo install -m 0644 "$guard_file" /etc/dnf/repos.override.d/zz-fedora-y2k-cuda.repo; then
    rm -f -- "$guard_file"
    warning "Could not protect RPM Fusion drivers from CUDA repository replacements."
    return 1
  fi
  rm -f -- "$guard_file"
}

verify_nvidia() {
  local GPU_DEVICES smi nvcc_path failures=0
  if ! GPU_DEVICES=$(gpu_devices); then
    warning "Cannot inspect PCI GPUs; NVIDIA status is unknown."
    return 1
  fi
  if ! gpu_vendor_present 10de; then
    note "No NVIDIA GPU enumerated; no active NVIDIA driver expected."
    return 0
  fi
  if ! rpm -q akmod-nvidia xorg-x11-drv-nvidia-cuda &>/dev/null; then
    warning "NVIDIA GPU detected but required driver packages are missing."
    return 1
  fi
  if ! modinfo -k "$(uname -r)" nvidia &>/dev/null; then
    warning "NVIDIA module is missing for the running kernel. Check akmods logs."
    failures=$((failures + 1))
  fi
  if smi=$(nvidia-smi 2>&1); then
    ok "NVIDIA driver is responding on the running system."
    printf '%s\n' "$smi"
  else
    warning "NVIDIA packages are present, but the driver is not responding. A reboot may be required; check akmods and Secure Boot if it persists."
    printf '%s\n' "$smi"
    failures=$((failures + 1))
  fi
  if nvcc_path=$(find_nvcc); then
    if "$nvcc_path" --version; then
      ok "CUDA compiler found: $nvcc_path"
    else
      warning "CUDA compiler exists but could not run."
      failures=$((failures + 1))
    fi
  else
    note "CUDA compiler not found. The full Toolkit is optional; driver status is reported separately."
  fi
  [[ "$failures" -eq 0 ]]
}

show_menu() {
  clear
  local W=63
  local bar
  printf -v bar '%*s' "$W" ''
  bar=${bar// /═}
  echo -e "${BOLD}${BLUE}"
  echo "╔${bar}╗"
  printf "║%-${W}s║\n" "          Fedora - Custom Post-Install Setup"
  printf "║%-${W}s║\n" "          Revision: $SCRIPT_VERSION | User: ${USER}"
  echo "╠${bar}╣"
  printf "║%-${W}s║\n" "  [1] Run EVERYTHING (recommended)"
  printf "║%-${W}s║\n" "  [2] Update system only"
  printf "║%-${W}s║\n" "  [3] Remove bloatware only"
  printf "║%-${W}s║\n" "  [4] Install RPM/third-party apps + FreeOffice"
  printf "║%-${W}s║\n" "  [5] Install Flatpaks only"
  printf "║%-${W}s║\n" "  [6] Install NVIDIA driver + CUDA only"
  printf "║%-${W}s║\n" "  [7] Install GNOME extensions only"
  printf "║%-${W}s║\n" "  [8] Apply visual settings only"
  printf "║%-${W}s║\n" "  [9] Final verification"
  printf "║%-${W}s║\n" "  [0] Exit"
  printf "║%-${W}s║\n" "  [r] Exit and reboot the system"
  echo "╚${bar}╝"
  echo -e "${NC}"
  read -rp "  Choose an option: " CHOICE || return 1
}

# ─────────────────────────────────────────────
# REPOS
# ─────────────────────────────────────────────
# NVIDIA-only actions must not depend on Chrome, NordVPN or other app repos.
nvidia_dnf() {
  sudo dnf --repo=fedora --repo=updates \
    --repo=rpmfusion-free --repo=rpmfusion-free-updates \
    --repo=rpmfusion-nonfree --repo=rpmfusion-nonfree-updates "$@"
}

# The real requirement is that DNF sees the base and updates repositories.
# Ask DNF directly (no metadata download) instead of guessing file names:
# repo file paths and GPG key names change between Fedora/RPM Fusion releases.
rpmfusion_config_present() {
  local kind="$1" ids
  ids=$(LC_ALL=C dnf repo list --all 2>/dev/null | awk 'NR > 1 {print $1}') || ids=""
  if grep -qx "rpmfusion-${kind}" <<< "$ids" &&
     grep -qx "rpmfusion-${kind}-updates" <<< "$ids"; then
    return 0
  fi
  # Diagnostics for the log: what the package ships and what DNF reports.
  note "DNF does not list rpmfusion-${kind} and rpmfusion-${kind}-updates."
  note "Files shipped by rpmfusion-${kind}-release:"
  rpm -ql "rpmfusion-${kind}-release" 2>&1 | sed 's/^/      /'
  note "RPM Fusion repositories known to DNF:"
  grep -i rpmfusion <<< "$ids" | sed 's/^/      /' || echo "      (none)"
  return 1
}

ensure_rpmfusion() {
  local kind package installed temp_file identity base fetched action
  for kind in free nonfree; do
    package="rpmfusion-${kind}-release"
    installed=$(rpm -q --qf '%{VERSION}' "$package" 2>/dev/null) || installed=""
    if [[ "$installed" == "$FEDORA_VER" ]] && rpmfusion_config_present "$kind"; then
      note "$package for Fedora $FEDORA_VER is already installed."
      continue
    fi
    action=install
    [[ "$installed" != "$FEDORA_VER" ]] || action=reinstall
    temp_file=$(mktemp --suffix=.rpm) || return 1
    fetched=0
    for base in https://download1.rpmfusion.org https://mirrors.rpmfusion.org; do
      if curl --fail --location --proto '=https' --proto-redir '=https' \
          --connect-timeout 15 --max-time 90 --retry 1 \
          --output "$temp_file" "$base/$kind/fedora/$package-${FEDORA_VER}.noarch.rpm"; then
        identity=$(rpm -qp --qf '%{NAME} %{VERSION} %{ARCH}' "$temp_file" 2>/dev/null) || identity=""
        if [[ "$identity" == "$package $FEDORA_VER noarch" ]]; then
          fetched=1
          break
        fi
      fi
      warning "Could not obtain a valid $package from $base; trying the next source."
    done
    if [[ "$fetched" != 1 ]]; then
      rm -f "$temp_file"
      warning "RPM Fusion download failed (network/DNS or unavailable release). Repository setup stopped before driver installation. See $LOG_FILE"
      return 1
    fi
    if ! sudo dnf --repo=fedora --repo=updates "$action" -y "$temp_file"; then
      rm -f "$temp_file"
      warning "Could not install $package. See $LOG_FILE"
      return 1
    fi
    rm -f "$temp_file"
    installed=$(rpm -q --qf '%{VERSION}' "$package" 2>/dev/null) || installed=""
    if [[ "$installed" != "$FEDORA_VER" ]]; then
      warning "$package version is '${installed:-none}', expected '$FEDORA_VER'."
      return 1
    fi
    if ! rpmfusion_config_present "$kind"; then
      warning "$package installation did not produce the expected repository configuration."
      return 1
    fi
  done
}

prepare_nvidia_repos() {
  if [[ ! "$FEDORA_VER" =~ ^[0-9]+$ || -e /run/ostree-booted || "$(uname -m)" != x86_64 ]]; then
    warning "NVIDIA setup requires traditional Fedora x86_64 with DNF."
    return 1
  fi
  step "Preparing Fedora and RPM Fusion repositories for NVIDIA"
  protect_cuda_driver_packages || return 1
  if ! sudo dnf --repo=fedora --repo=updates install -y pciutils curl mokutil; then
    warning "NVIDIA repository setup failed. See the DNF error above and $LOG_FILE"
    return 1
  fi
  ensure_rpmfusion
}

add_repos() {
  info "[REPOS] Adding repositories"
  if [[ ! "$FEDORA_VER" =~ ^[0-9]+$ || -e /run/ostree-booted ]]; then
    warning "This installer requires traditional Fedora with DNF, not an Atomic desktop."
    return 1
  fi
  if [[ "$(uname -m)" != x86_64 ]]; then
    warning "The complete application catalog currently requires x86_64."
    return 1
  fi
  protect_cuda_driver_packages || return 1
  if ! sudo dnf --repo=fedora --repo=updates install -y dnf5-plugins pciutils curl; then
    warning "Could not install required repository/hardware tools."
    return 1
  fi

  step "RPM Fusion (free + nonfree)"
  ensure_rpmfusion || return 1

  # Existing release packages can have disabled base/update repositories.
  # General app installation needs these enabled, even when no RPM download
  # was needed during bootstrap.
  if ! sudo dnf config-manager setopt \
      rpmfusion-free.enabled=1 rpmfusion-free-updates.enabled=1 \
      rpmfusion-nonfree.enabled=1 rpmfusion-nonfree-updates.enabled=1; then
    warning "Could not enable the required RPM Fusion repositories."
    return 1
  fi

  step "Enabling RPM Fusion tainted repositories"
  try sudo dnf install -y rpmfusion-free-release-tainted rpmfusion-nonfree-release-tainted

  step "Enabling fedora-cisco-openh264 repo (required for Firefox/WebRTC)"
  try sudo dnf config-manager setopt fedora-cisco-openh264.enabled=1

  step "Google Chrome"
  if [[ ! -f /etc/yum.repos.d/google-chrome.repo ]]; then
    if ! sudo tee /etc/yum.repos.d/google-chrome.repo > /dev/null <<'EOF'
[google-chrome]
name=Google Chrome
baseurl=https://dl.google.com/linux/chrome/rpm/stable/x86_64
enabled=1
gpgcheck=1
gpgkey=https://dl.google.com/linux/linux_signing_key.pub
EOF
    then
      warning "Could not write the Google Chrome repository configuration."
      return 1
    fi
  fi

  sudo dnf makecache || { warning "Repository metadata refresh failed."; return 1; }
}

# ─────────────────────────────────────────────
# SYSTEM UPDATE
# ─────────────────────────────────────────────
# Installed packages that block an upgrade at the RPM stage, e.g.
#   "libreoffice-core = 1:26.8... is needed by (installed) libreoffice-help-pt-BR-1:26.8....noarch"
# Prints one package NAME per line (NEVRA stripped), deduplicated.
upgrade_blockers() {
  grep -oE '\((installed|instalado)\) [^[:space:]]+' "$1" |
    awk '{print $2}' |
    sed -E 's/-([0-9]+:)?[^-]+-[^-]+$//' |
    sort -u
}

# Only translation/help subpackages are removed automatically; they carry no
# functionality and are reinstalled afterwards when a matching build exists.
is_language_pack() {
  [[ "$1" == *-langpack* || "$1" == *-help-* || "$1" == *-l10n* || "$1" == *-i18n* ]]
}

update_system() {
  info "[SYSTEM] Updating system"
  # Keep three kernels in total, preserving fallback boot options.
  # Download more packages at once (DNF5 default: 3) — large speedup on the
  # first full run, which pulls several GB.
  try sudo dnf config-manager setopt installonly_limit=3 max_parallel_downloads=10

  local out attempt blocker rc
  local -a langpacks=() others=() removed=()
  out=$(mktemp) || return 1
  for attempt in 1 2 3; do
    # English messages so blockers can be parsed; output still shown live.
    sudo env LC_ALL=C dnf upgrade --refresh -y 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    case "$rc" in
      0)
        rm -f -- "$out"
        ok "System update completed${removed[*]:+ (after removing blocking language packs)}."
        if [[ "${#removed[@]}" -gt 0 ]]; then
          step "Reinstalling removed language packs where a matching build exists"
          try sudo dnf install -y --skip-unavailable "${removed[@]}"
        fi
        return 0 ;;
      130) rm -f -- "$out"; handle_signal INT 130 ;;
      143) rm -f -- "$out"; handle_signal TERM 143 ;;
    esac
    [[ "$attempt" -lt 3 ]] || break

    langpacks=() others=()
    while IFS= read -r blocker; do
      [[ -n "$blocker" ]] || continue
      if is_language_pack "$blocker"; then langpacks+=("$blocker"); else others+=("$blocker"); fi
    done < <(upgrade_blockers "$out")

    if [[ "${#others[@]}" -gt 0 ]]; then
      warning "Upgrade blocked by non-language packages: ${others[*]}"
      note "These are not removed automatically. Check the DNF error above."
      break
    fi
    if [[ "${#langpacks[@]}" -gt 0 ]]; then
      # A mirror caught mid-sync updates a package before its exact-version
      # language pack; removing the pack lets the rest of the system update.
      note "Removing language packs that block the upgrade: ${langpacks[*]}"
      if ! sudo dnf remove -y "${langpacks[@]}"; then
        warning "Could not remove the blocking language packs."
        break
      fi
      removed+=("${langpacks[@]}")
    else
      note "Update failed; refreshing metadata and retrying."
    fi
    try sudo dnf clean metadata
  done
  rm -f -- "$out"
  warning "System update failed. Resolve the DNF error before installing additional packages."
  [[ "${#removed[@]}" -eq 0 ]] || note "Removed language packs (reinstall later): ${removed[*]}"
  return 1
}

# Apply the chosen DNF solver preference after installation.
# Existing settings still apply during setup; best=False is not a conflict fix.
apply_dnf_safety_setting() {
  info "[DNF CONFIG] Applying best=False for future updates"
  if sudo dnf config-manager setopt best=False; then
    ok "DNF best=False configured. This does not guarantee conflict-free updates."
  else
    warning "Could not configure DNF best=False."
    return 1
  fi
}

# ─────────────────────────────────────────────
# CODECS — Official Fedora 43+ method (RPM Fusion)
# Based on: docs.fedoraproject.org + RPM Fusion
# ─────────────────────────────────────────────
install_codecs() {
  info "[CODECS] Installing multimedia codecs (official method)"
  local warnings_before=$WARN_COUNT

  step "Swapping ffmpeg-free for full ffmpeg (with proprietary codecs)"
  if rpm -q ffmpeg-free &>/dev/null; then
    try sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing
  else
    # Workstation ships libavcodec-free & co. without ffmpeg-free; the full
    # ffmpeg-libs conflicts with them, so erasing must be allowed here too.
    try install_rpm_apps --allowerasing -- ffmpeg
  fi

  # Use explicit codec packages instead of depending on a release-specific group.
  step "Installing GStreamer codec stack (DNF5-compatible individual packages)"
  try install_rpm_apps \
    --setopt="install_weak_deps=False" \
    --exclude=PackageKit-gstreamer-plugin -- \
    gstreamer1-plugins-base \
    gstreamer1-plugins-good \
    gstreamer1-plugins-bad-free \
    gstreamer1-plugins-bad-freeworld \
    gstreamer1-plugins-ugly \
    gstreamer1-plugins-ugly-free \
    gstreamer1-plugin-openh264 \
    gstreamer1-plugin-libav \
    lame \
    lame-libs \
    openh264 \
    mozilla-openh264

  # Extra proprietary codecs outside ffmpeg/GStreamer:
  #  - libheif-freeworld     : HEIC/HEIF photos (HEVC-based) in Loupe and thumbnails
  #  - libdvdcss             : encrypted DVD playback (RPM Fusion tainted)
  #  - vlc-plugins-freeworld : H.264/HEVC/AAC plugins for Fedora's VLC build
  step "Installing extra codecs (HEIC, DVD, VLC freeworld plugins)"
  # VLC is always in RPM_APP_PACKAGES; codecs run before that batch, so do not
  # gate its plugins on VLC already being installed.
  try install_rpm_apps libheif-freeworld libdvdcss vlc-plugins-freeworld

  step "Hardware video acceleration (VA-API/VDPAU)"
  # Inspect hardware once and distinguish query failure from absent hardware.
  local GPU_DEVICES
  if ! GPU_DEVICES=$(gpu_devices); then
    warning "Cannot inspect GPUs; skipping hardware-specific codec changes."
    return 1
  fi
  if gpu_vendor_present 1002; then
    step "AMD GPU detected — installing mesa freeworld drivers"
    if ! rpm -q mesa-va-drivers-freeworld &>/dev/null; then
      if rpm -q mesa-va-drivers &>/dev/null; then
        try sudo dnf swap -y mesa-va-drivers mesa-va-drivers-freeworld --allowerasing
      else
        try install_rpm_apps mesa-va-drivers-freeworld
      fi
    fi
    if rpm -q mesa-vdpau-drivers &>/dev/null && ! rpm -q mesa-vdpau-drivers-freeworld &>/dev/null; then
      try sudo dnf swap -y mesa-vdpau-drivers mesa-vdpau-drivers-freeworld --allowerasing
    fi
  fi

  try install_rpm_apps libva-utils

  if gpu_vendor_present 8086; then
    # Fedora ships libva-intel-media-driver with H.264/HEVC stripped out;
    # RPM Fusion nonfree's intel-media-driver is the full build and conflicts with it.
    step "Intel GPU detected — installing full intel-media-driver (RPM Fusion)"
    if ! rpm -q intel-media-driver &>/dev/null; then
      if rpm -q libva-intel-media-driver &>/dev/null; then
        try sudo dnf swap -y libva-intel-media-driver intel-media-driver --allowerasing
      else
        try install_rpm_apps intel-media-driver
      fi
    fi
    # Legacy i965 driver for pre-Broadwell iGPUs; harmless on newer chips.
    try sudo dnf install -y --skip-unavailable libva-intel-driver
  fi
  [[ "$WARN_COUNT" -eq "$warnings_before" ]]
}

# ─────────────────────────────────────────────
# RPMs
# Install EVERYTHING before removing anything
# to avoid breaking dependencies
# ─────────────────────────────────────────────
# RPM apps synced with the reference PC app grid (2026-12-08).
# Apps hidden in the "Sistema"/"Utilitários" folders (Files, Settings, Terminal,
# Calculator, Disks, Logs...) are GNOME core apps and are kept.
RPM_APP_PACKAGES=(
  dnf-plugins-core
  git
  wget
  curl
  flatpak
  fastfetch
  pipx
  papirus-icon-theme
  google-chrome-stable
  firefox
  torbrowser-launcher
  vlc
  audacity
  darktable
  HandBrake-gui
  easyeffects
  obs-studio
  obs-studio-plugin-distroav
  jellyfin
  inkscape
  blender
  steam
  bottles
  gnome-tweaks
  baobab
  nautilus
  deja-dup
  gnome-boxes
  gnome-calculator
  gnome-calendar
  snapshot
  gnome-characters
  gnome-abrt
  gnome-system-monitor
  gnome-contacts
  simple-scan
  gnome-disk-utility
  gnome-text-editor
  gnome-font-viewer
  gnome-color-manager
  gnome-software
  gnome-clocks
  gnome-logs
  evince
  loupe
  file-roller
  drawing
  papers
  papers-nautilus
  sushi
  timeshift
  dreamchess
  lm_sensors
  deskflow
  qbittorrent
  remmina
  remmina-plugins-rdp
  remmina-plugins-vnc
  calf
  rygel
  malcontent-control
  gnome-control-center
  ptyxis
  fuse-libs
)

FLATPAK_IDS=(
    # System utilities
    com.mattjakeman.ExtensionManager        # GNOME Extension Manager
    net.nokyan.Resources                    # Resource monitor
    com.github.tchx84.Flatseal              # Flatpak permissions manager
    com.github.ADBeveridge.Raider           # File Shredder
    org.localsend.localsend_app             # LocalSend (LAN file sharing)
    io.gitlab.adhami3310.Converter          # Switcheroo (image format converter)
    io.podman_desktop.PodmanDesktop         # Podman Desktop (container management)
    io.github.bytezz.IPLookup               # IP Lookup

    # Multimedia
    org.shotcut.Shotcut                     # Video editor
    org.gnome.gitlab.YaLTeR.VideoTrimmer    # Video trimmer
    hu.irl.cameractrls                      # Camera controls
    net.fasterland.converseen               # Batch image converter
    io.moonfin.moonfin                      # Moonfin (Jellyfin/Emby client)
    net.krafting.Playlifin                  # Jellyfin music client

    # Productivity / Creativity
    org.gimp.GIMP                          # GIMP (PhotoGIMP customization is separate)
    org.freecad.FreeCAD                     # 3D CAD
    org.upscayl.Upscayl                     # AI image upscaler
    io.github.nokse22.Exhibit               # 3D model viewer

    # Entertainment / Sound / Other
    org.telegram.desktop                   # Telegram
    com.discordapp.Discord                  # Discord
    com.rafaelmardojai.Blanket              # Ambient sounds
    de.haeckerfelix.Shortwave               # Internet radio
    org.gnome.Podcasts                      # Podcasts
    nl.hjdskes.gcolor3                      # Color picker
    com.vixalien.sticky                     # Sticky Notes
    com.jeffser.Alpaca                      # Alpaca (local LLM)
)

EXTENSIONS=(
    AlphabeticalAppGrid@stuarthayhurst                  # Alphabetical App Grid
    appindicatorsupport@rgcjonas.gmail.com              # AppIndicator (system tray support)
    blur-my-shell@aunetx                                # Blur my Shell (blur panel, dash, overview)
    BringOutSubmenuOfPowerOffLogoutButton@pratap.fastmail.fm  # Bring Out Submenu Of Power Off Button
    caffeine@patapon.info                               # Caffeine (prevent suspend)
    clipboard-indicator@tudmotu.com                     # Clipboard Indicator (clipboard manager)
    gsconnect@andyholmes.github.io                      # GSConnect (KDE Connect for GNOME)
    tilingshell@ferrarodomenico.com                     # Tiling Shell
    Vitals@CoreCoding.com                               # Vitals (CPU/RAM/temp/network monitor in panel)
)

# Installed but intentionally NOT enabled (matches the reference setup).
EXTENSIONS_INSTALL_ONLY=(
    gsconnect@andyholmes.github.io
)

# Third-party RPMs installed outside the main DNF transaction.
THIRD_PARTY_RPMS=(
  chatgpt openlogi balena-etcher ventoy lact
  nordvpn nordvpn-gui softmaker-freeoffice-2024
)
PXPLAY_APPIMAGE="$HOME/Applications/PXPlay.AppImage"

rpm_app_installed() {
  rpm -q --whatprovides "$1" &>/dev/null
}

install_rpm_apps() {
  local package failures=0 batch_failed=0
  local -a pending=() install_options=()
  # Optional DNF arguments precede --; use the same options for recovery.
  while [[ "$#" -gt 0 && "$1" == --* ]]; do
    if [[ "$1" == -- ]]; then shift; break; fi
    install_options+=("$1")
    shift
  done
  for package in "$@"; do
    if rpm_app_installed "$package"; then
      ok "$package already installed."
    else
      pending+=("$package")
    fi
  done
  [[ "${#pending[@]}" -gt 0 ]] || return 0
  step "Installing ${#pending[@]} missing RPM package(s) in one transaction"
  sudo dnf install -y "${install_options[@]}" "${pending[@]}" || batch_failed=1
  # A failed batch must not block unrelated applications. Also verify that
  # each requested capability really exists, even if DNF returned success.
  for package in "${pending[@]}"; do
    if rpm_app_installed "$package"; then
      ok "$package installation confirmed."
    elif [[ "${#pending[@]}" -gt 1 ]] &&
         sudo dnf install -y "${install_options[@]}" "$package" && rpm_app_installed "$package"; then
      ok "$package installation confirmed after individual retry."
    else
      warning "$package NOT installed successfully. See $LOG_FILE"
      failures=$((failures + 1))
    fi
  done
  if [[ "$batch_failed" -eq 1 && "$failures" -eq 0 ]]; then
    note "All requested packages are present after recovery from the batch failure."
  fi
  [[ "$failures" -eq 0 ]]
}

flatpak_app_installed() {
  flatpak info --user "$1" &>/dev/null || flatpak info --system "$1" &>/dev/null
}

remove_flatpak_app() {
  local app="$1" scope failures=0
  for scope in --user --system; do
    if flatpak info "$scope" "$app" &>/dev/null; then
      step "Removing $app ($scope)"
      if flatpak uninstall "$scope" -y "$app" &&
         ! flatpak info "$scope" "$app" &>/dev/null; then
        ok "$app removed ($scope)."
      else
        warning "$app removal failed ($scope). See $LOG_FILE"
        failures=$((failures + 1))
      fi
    fi
  done
  [[ "$failures" -eq 0 ]]
}

extension_install_only() {
  local item
  for item in "${EXTENSIONS_INSTALL_ONLY[@]}"; do
    [[ "$item" == "$1" ]] && return 0
  done
  return 1
}

# Remove only listed RPM names/globs that are actually installed, so absent
# packages never turn a cleanup step into a failed DNF transaction.
remove_installed_rpms() {
  local installed pattern name
  local -a targets=()
  installed=$(rpm -qa --qf '%{NAME}\n') || return 1
  for pattern in "$@"; do
    while IFS= read -r name; do
      # shellcheck disable=SC2053  # $pattern is an intentional glob
      [[ -n "$name" && "$name" == $pattern ]] && targets+=("$name")
    done <<< "$installed"
  done
  if [[ "${#targets[@]}" -eq 0 ]]; then
    note "Already absent: $*"
    return 0
  fi
  mapfile -t targets < <(printf '%s\n' "${targets[@]}" | sort -u)
  sudo dnf remove -y "${targets[@]}"
}

extension_installed() {
  [[ -f "${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions/$1/metadata.json" ||
     -f "/usr/share/gnome-shell/extensions/$1/metadata.json" ]]
}

verify_app_inventory() {
  local app missing=0
  for app in "${RPM_APP_PACKAGES[@]}" "${THIRD_PARTY_RPMS[@]}"; do
    if ! rpm_app_installed "$app"; then
      warning "Missing RPM: $app"
      missing=$((missing + 1))
    fi
  done
  for app in "${FLATPAK_IDS[@]}" org.gnome.Connections; do
    if ! flatpak_app_installed "$app"; then
      warning "Missing Flatpak: $app"
      missing=$((missing + 1))
    fi
  done
  for app in "${EXTENSIONS[@]}"; do
    if ! extension_installed "$app"; then
      warning "Missing GNOME extension: $app"
      missing=$((missing + 1))
    fi
  done
  if [[ ! -x "$PXPLAY_APPIMAGE" ]]; then
    warning "Missing AppImage: $PXPLAY_APPIMAGE"
    missing=$((missing + 1))
  fi
  if [[ "$missing" -eq 0 ]]; then
    ok "All expected RPM apps, Flatpaks and extensions are installed."
  else
    warning "$missing expected item(s) missing. Review the names above and $LOG_FILE"
  fi
  [[ "$missing" -eq 0 ]]
}

install_chatgpt() {
  step "ChatGPT"
  if rpm -q chatgpt &>/dev/null; then
    ok "ChatGPT already installed (skipping)."
    return 0
  fi

  # The official RPM includes its signing key and update repository.
  # https://learn.chatgpt.com/docs/linux/linux-app
  local chatgpt_arch chatgpt_rpm chatgpt_identity
  chatgpt_arch=$(uname -m)
  case "$chatgpt_arch" in
    x86_64|aarch64) ;;
    *) warning "ChatGPT NOT installed: unsupported architecture: $chatgpt_arch"; return 1 ;;
  esac

  chatgpt_rpm=$(mktemp --suffix=.rpm) || {
    warning "ChatGPT NOT installed: cannot create download file."
    return 1
  }
  if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL \
      --retry 2 --connect-timeout 15 --max-time 1800 \
      "https://persistent.oaistatic.com/codex-app-prod/linux/rpm/latest/chatgpt.${chatgpt_arch}.rpm" \
      -o "$chatgpt_rpm"; then
    warning "ChatGPT NOT installed: download failed. See $LOG_FILE"
    rm -f -- "$chatgpt_rpm"
    return 1
  fi

  # Reject invalid downloads or a package for a different architecture.
  if ! chatgpt_identity=$(rpm -qp --qf '%{NAME} %{ARCH}' "$chatgpt_rpm") ||
     [[ "$chatgpt_identity" != "chatgpt $chatgpt_arch" ]]; then
    warning "ChatGPT NOT installed: downloaded file is not the expected RPM. See $LOG_FILE"
    rm -f -- "$chatgpt_rpm"
    return 1
  fi

  # Do not use try() here: it deliberately discards the command's exit code.
  if sudo dnf install -y "$chatgpt_rpm" && rpm -q chatgpt &>/dev/null; then
    ok "ChatGPT installation confirmed."
    rm -f -- "$chatgpt_rpm"
    return 0
  fi

  warning "ChatGPT NOT installed successfully. Review the DNF error in $LOG_FILE"
  note "Downloaded RPM kept for retry: $chatgpt_rpm"
  printf '  Retry: sudo dnf install -y %q\n' "$chatgpt_rpm"
  return 1
}

install_openlogi() {
  step "OpenLogi"
  if rpm -q openlogi &>/dev/null; then
    ok "OpenLogi already installed (skipping)."
    return 0
  fi

  local arch rpm_arch checksum rpm_file identity
  rpm_arch=$(uname -m)
  case "$rpm_arch" in
    x86_64)
      arch=amd64
      checksum=23aff73ee8ab6a2f9d340ad259ea3935177ee81fcd6596b231288027098f2d09 ;;
    aarch64)
      arch=arm64
      checksum=9c5e18650682d5075e3f4feb84fee5c9e8caa6659ff604b1a8d7a0be25f9559d ;;
    *) warning "OpenLogi NOT installed: unsupported architecture: $rpm_arch"; return 1 ;;
  esac

  rpm_file=$(mktemp --suffix=.rpm) || {
    warning "OpenLogi NOT installed: cannot create download file."
    return 1
  }
  step "Downloading OpenLogi v0.8.1 ($arch)"
  if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL \
      --retry 2 --connect-timeout 15 --max-time 1800 \
      "https://github.com/AprilNEA/OpenLogi/releases/download/v0.8.1/openlogi-v0.8.1-linux-${arch}.rpm" \
      -o "$rpm_file"; then
    warning "OpenLogi NOT installed: download failed. See $LOG_FILE"
    rm -f -- "$rpm_file"
    return 1
  fi

  if ! printf '%s  %s\n' "$checksum" "$rpm_file" | sha256sum --check; then
    warning "OpenLogi NOT installed: SHA-256 verification failed. See $LOG_FILE"
    rm -f -- "$rpm_file"
    return 1
  fi
  if ! identity=$(rpm -qp --qf '%{NAME} %{ARCH}' "$rpm_file") ||
     [[ "$identity" != "openlogi $rpm_arch" ]]; then
    warning "OpenLogi NOT installed: downloaded file is not the expected RPM."
    rm -f -- "$rpm_file"
    return 1
  fi

  step "Installing OpenLogi"
  if sudo dnf install -y "$rpm_file" && rpm -q openlogi &>/dev/null; then
    ok "OpenLogi installation confirmed."
    note "Open the app from the applications menu or run: openlogi-desktop"
    note "Enable its background agent with: systemctl --user enable --now openlogi-agent.service"
    rm -f -- "$rpm_file"
    return 0
  fi

  warning "OpenLogi installation failed. Review the DNF error in $LOG_FILE"
  note "Downloaded RPM kept for retry: $rpm_file"
  printf '  Retry: sudo dnf install -y %q\n' "$rpm_file"
  return 1
}

# Print "<download-url> <sha256-or-empty>" for the newest stable GitHub release
# asset whose name fully matches the Python regex in $2. Scans recent releases
# because some projects publish platform-specific releases (e.g. Android-only).
github_release_asset() {
  local repo="$1" pattern="$2" json
  json=$(curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 \
      --connect-timeout 15 --max-time 60 -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/${repo}/releases?per_page=30") || return 1
  python3 -I -c '
import json, re, sys
pattern = re.compile(sys.argv[1])
for release in json.load(sys.stdin):
    if release.get("draft") or release.get("prerelease"):
        continue
    for asset in release.get("assets", []):
        if pattern.fullmatch(asset.get("name", "")):
            digest = asset.get("digest") or ""
            sha = digest[7:] if digest.startswith("sha256:") else ""
            print(asset["browser_download_url"], sha)
            sys.exit(0)
sys.exit(1)
' "$pattern" <<< "$json"
}

# Download a release asset; verify SHA-256 when GitHub publishes a digest.
download_release_asset() {
  local url="$1" sha="$2" out="$3"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL --retry 2 \
      --connect-timeout 15 --max-time 1800 -o "$out" "$url" || return 1
  [[ -s "$out" ]] || return 1
  if [[ -n "$sha" ]] && ! printf '%s  %s\n' "$sha" "$out" | sha256sum --check --status; then
    warning "SHA-256 mismatch for ${url##*/}; file rejected."
    return 1
  fi
}

install_ventoy() {
  step "Ventoy (COPR karlisk/ventoy)"
  if rpm_app_installed ventoy; then
    ok "Ventoy already installed (skipping)."
    return 0
  fi
  if sudo dnf copr enable -y karlisk/ventoy && install_rpm_apps ventoy; then
    return 0
  fi
  warning "Ventoy NOT installed (the COPR may not have a build for Fedora $FEDORA_VER yet)."
  return 1
}

# LACT (GPU control: clocks, fans, power limits, undervolt) needs a root
# daemon. Flatpak cannot run services, so the RPM from the developer's own
# COPR (ilyaz = Ilya Zlobintsev) is used. A Flathub copy leaves its own
# lactd.service in /etc that points into the Flatpak and overrides the RPM's
# unit, so it is migrated: unit removed, Flatpak uninstalled.
LACT_FLATPAK=io.github.ilya_zlobintsev.LACT

install_lact_github() {
  local ver asset url sha work identity
  for ver in "$FEDORA_VER" $((FEDORA_VER - 1)) $((FEDORA_VER - 2)); do
    asset=$(github_release_asset ilya-zlobintsev/LACT \
      "lact-[0-9][0-9.]*-[0-9]+\.x86_64\.fedora-${ver}\.rpm") || continue
    read -r url sha <<< "$asset"
    [[ -n "$url" ]] || continue
    [[ "$ver" == "$FEDORA_VER" ]] || note "No Fedora $FEDORA_VER build yet; using the Fedora $ver RPM."
    work=$(mktemp -d) || return 1
    if download_release_asset "$url" "$sha" "$work/lact.rpm" &&
       identity=$(rpm -qp --qf '%{NAME} %{ARCH}' "$work/lact.rpm" 2>/dev/null) &&
       [[ "$identity" == "lact x86_64" ]] &&
       sudo dnf install -y "$work/lact.rpm" < /dev/null && rpm_app_installed lact; then
      rm -rf -- "$work"
      ok "LACT installed from the official GitHub release."
      return 0
    fi
    rm -rf -- "$work"
    return 1
  done
  return 1
}

install_lact() {
  step "LACT (developer's COPR ilyaz/LACT)"
  if ! rpm_app_installed lact; then
    if ! { sudo dnf copr enable -y ilyaz/LACT && install_rpm_apps lact; }; then
      # New Fedora releases often get COPR builds late. The project also
      # publishes per-release Fedora RPMs on GitHub: use the newest one for
      # this release, or the closest older release if not out yet.
      note "COPR install failed; trying the official GitHub release RPM."
      try sudo dnf copr disable ilyaz/LACT
      if ! install_lact_github; then
        warning "LACT NOT installed (no COPR build and no GitHub RPM for Fedora $FEDORA_VER)."
        return 1
      fi
    fi
  else
    ok "LACT already installed."
  fi

  local unit=/etc/systemd/system/lactd.service
  if [[ -f "$unit" ]] && grep -q flatpak "$unit"; then
    note "Removing the Flatpak LACT daemon unit that overrides the RPM's."
    try sudo systemctl disable --now lactd.service
    try sudo rm -f -- "$unit"
    try sudo systemctl daemon-reload
  fi
  if flatpak_app_installed "$LACT_FLATPAK"; then
    note "Removing the Flatpak copy of LACT (replaced by the RPM)."
    try flatpak uninstall -y --noninteractive "$LACT_FLATPAK"
  fi

  if sudo systemctl enable --now lactd.service && systemctl is-active --quiet lactd.service; then
    ok "LACT daemon (lactd) enabled and running."
    return 0
  fi
  warning "LACT installed, but lactd.service is not running. Check: systemctl status lactd"
  return 1
}

install_balena_etcher() {
  step "balenaEtcher (official GitHub RPM)"
  if rpm_app_installed balena-etcher; then
    ok "balenaEtcher already installed (skipping)."
    return 0
  fi
  local asset url sha work identity
  if ! asset=$(github_release_asset balena-io/etcher 'balena-etcher-[0-9][0-9.]*-[0-9]+\.x86_64\.rpm'); then
    warning "balenaEtcher NOT installed: could not locate the latest x86_64 RPM."
    return 1
  fi
  read -r url sha <<< "$asset"
  work=$(mktemp -d) || return 1
  if download_release_asset "$url" "$sha" "$work/etcher.rpm" &&
     identity=$(rpm -qp --qf '%{NAME} %{ARCH}' "$work/etcher.rpm" 2>/dev/null) &&
     [[ "$identity" == "balena-etcher x86_64" ]] &&
     sudo dnf install -y "$work/etcher.rpm" && rpm_app_installed balena-etcher; then
    rm -rf -- "$work"
    ok "balenaEtcher installation confirmed."
    return 0
  fi
  rm -rf -- "$work"
  warning "balenaEtcher NOT installed. See $LOG_FILE"
  return 1
}

# PXPlay (PlayStation Remote Play) ships for Linux only as an AppImage.
# Installed per user in ~/Applications with its own launcher; needs fuse-libs.
install_pxplay() {
  step "PXPlay (AppImage, per-user)"
  local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
  local desktop="$data_home/applications/pxplay.desktop"
  local icon=applications-games asset url sha work src
  if [[ -x "$PXPLAY_APPIMAGE" && -f "$desktop" ]]; then
    ok "PXPlay already installed (skipping)."
    return 0
  fi
  if ! asset=$(github_release_asset streamingdv/PSPlay-Application-Hosting 'PXPlay_Linux_v[0-9][0-9.]*\.AppImage'); then
    warning "PXPlay NOT installed: could not locate the latest Linux AppImage."
    return 1
  fi
  read -r url sha <<< "$asset"
  work=$(mktemp -d) || return 1
  if ! download_release_asset "$url" "$sha" "$work/PXPlay.AppImage" ||
     ! mkdir -p "${PXPLAY_APPIMAGE%/*}" "$data_home/applications" "$data_home/icons" ||
     ! chmod 755 "$work/PXPlay.AppImage" ||
     ! mv -f -- "$work/PXPlay.AppImage" "$PXPLAY_APPIMAGE"; then
    rm -rf -- "$work"
    warning "PXPlay NOT installed. See $LOG_FILE"
    return 1
  fi
  # Best effort: reuse the icon embedded in the AppImage (no FUSE needed).
  ( cd "$work" && "$PXPLAY_APPIMAGE" --appimage-extract '.DirIcon' &&
    "$PXPLAY_APPIMAGE" --appimage-extract '*.png' ) >/dev/null 2>&1
  src=$(readlink -f -- "$work/squashfs-root/.DirIcon" 2>/dev/null) || src=""
  [[ -s "$src" ]] || src=$(find "$work/squashfs-root" -maxdepth 1 -name '*.png' -type f 2>/dev/null | head -1)
  if [[ -s "$src" ]] && cp -f -- "$src" "$data_home/icons/pxplay.png"; then
    icon="$data_home/icons/pxplay.png"
  fi
  rm -rf -- "$work"
  if ! printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=PXPlay' \
      'Comment=PlayStation Remote Play client' "Exec=\"$PXPLAY_APPIMAGE\" %U" \
      "Icon=$icon" 'Terminal=false' 'Categories=Game;' > "$desktop"; then
    warning "PXPlay installed, but its launcher could not be created."
    return 1
  fi
  update-desktop-database "$data_home/applications" >/dev/null 2>&1 || true
  ok "PXPlay installed: $PXPLAY_APPIMAGE (a license key is required on first launch)."
}

install_third_party_apps() {
  local failures=0
  install_chatgpt || failures=$((failures + 1))
  install_openlogi || failures=$((failures + 1))
  install_balena_etcher || failures=$((failures + 1))
  install_ventoy || failures=$((failures + 1))
  install_lact || failures=$((failures + 1))
  install_pxplay || failures=$((failures + 1))
  [[ "$failures" -eq 0 ]]
}

install_rpms() {
  info "[RPM] Installing RPM packages"
  local warnings_before=$WARN_COUNT

  try install_codecs

  # Install missing apps together, then recover unresolved packages individually.

  try install_rpm_apps "${RPM_APP_PACKAGES[@]}"

  try install_third_party_apps

  try install_nordvpn
  [[ "$WARN_COUNT" -eq "$warnings_before" ]]
}

nordvpn_repo_present() {
  LC_ALL=C dnf repo list --all 2>/dev/null | awk 'NR > 1 {print $1}' | grep -qx nordvpn
}

install_nordvpn() {
  step "NordVPN"
  local nord_installer warnings_before=$WARN_COUNT
  if ! rpm_app_installed nordvpn || ! rpm_app_installed nordvpn-gui; then
    # The official installer is used only to configure NordVPN's repository and
    # key: its own `dnf install` asks [y/N] and aborts when run unattended.
    # Packages are then installed here with -y and verified.
    if ! nordvpn_repo_present; then
      nord_installer=$(mktemp) || { warning "Cannot prepare NordVPN download."; return 1; }
      if ! curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 \
          --connect-timeout 15 --max-time 180 \
          https://downloads.nordcdn.com/apps/linux/install.sh -o "$nord_installer" ||
         [[ ! -s "$nord_installer" ]]; then
        rm -f -- "$nord_installer"
        warning "NordVPN installer download failed. See $LOG_FILE"
        return 1
      fi
      sh "$nord_installer" -p nordvpn-gui < /dev/null || true
      rm -f -- "$nord_installer"
      if ! nordvpn_repo_present; then
        warning "NordVPN repository could not be configured. See $LOG_FILE"
        return 1
      fi
    fi
    install_rpm_apps nordvpn nordvpn-gui || return 1
  fi
  if ! rpm_app_installed nordvpn || ! rpm_app_installed nordvpn-gui; then
    warning "NordVPN CLI and GUI packages could not both be confirmed."
    return 1
  fi
  # Also repair service/group setup when packages were already installed.
  try sudo systemctl enable --now nordvpnd
  try sudo usermod -aG nordvpn "$USER"
  note "Log out and back in after group changes. Log in with: nordvpn login"
  if [[ "$WARN_COUNT" -eq "$warnings_before" ]]; then
    ok "NordVPN CLI, GUI and service configuration confirmed."
  else
    return 1
  fi
}

# ─────────────────────────────────────────────
# FREEOFFICE
# Replaces LibreOffice (removed afterwards)
# ─────────────────────────────────────────────
# Official Fedora method (freeoffice.com/en/support/installation/linux):
# SoftMaker's .repo file + `dnf install`. DNF handles retries, resume, the
# GPG key import (-y) and always picks the newest build, so nothing is pinned.
FREEOFFICE_PKG=softmaker-freeoffice-2024

setup_softmaker_repo() {
  local work
  work=$(mktemp -d) || return 1
  if curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
       --connect-timeout 15 --max-time 120 \
       https://shop.softmaker.com/repo/softmaker.repo -o "$work/softmaker.repo" &&
     grep -q '^\[' "$work/softmaker.repo" &&
     grep -q 'shop\.softmaker\.com' "$work/softmaker.repo"; then
    note "Using SoftMaker's official repository definition."
  else
    note "Official .repo file unavailable; writing an equivalent definition."
    cat > "$work/softmaker.repo" <<'REPO'
[softmaker]
name=SoftMaker Software GmbH
baseurl=https://shop.softmaker.com/repo/rpm
enabled=1
gpgcheck=1
gpgkey=https://shop.softmaker.com/repo/rpm/softmaker-repo.asc
REPO
  fi
  sudo install -m 644 "$work/softmaker.repo" /etc/yum.repos.d/softmaker.repo
  local rc=$?
  rm -rf -- "$work"
  return "$rc"
}

# SoftMaker's servers are slow and stall for minutes (seen: 30-40 KB/s, then
# <1 KB/s). DNF aborts a stalled download after 30 s and restarts it from zero,
# so the RPM is fetched here with resume: each stall only costs a retry, and the
# partial file is kept in ~/.cache, so re-running the script continues it.
download_resumable() {  # <out> <url>...
  local out="$1" url attempt rc
  shift
  for attempt in $(seq 1 30); do
    for url in "$@"; do
      note "FreeOffice download (attempt $attempt): $url"
      curl --proto '=https' --proto-redir '=https' -fL -C - \
          --connect-timeout 20 --speed-limit 1 --speed-time 120 \
          -o "$out" "$url"
      rc=$?
      case "$rc" in
        0) return 0 ;;
        130) handle_signal INT 130 ;;
        143) handle_signal TERM 143 ;;
        23) warning "Cannot write $out. Check disk space."; return 1 ;;
        22) rpm -qp "$out" &>/dev/null && return 0 ;;  # 416: file already complete
        33) rm -f -- "$out" ;;                          # server refuses resume
      esac
    done
    sleep 5
  done
  return 1
}

# The official softmaker.repo enables repo_gpgcheck: the first DNF call on it
# asks (on the keyboard) to import SoftMaker's key. Import every gpgkey= URL
# from the installed .repo file explicitly, so no DNF call can stop and wait.
import_softmaker_keys() {
  local repo=/etc/yum.repos.d/softmaker.repo key_url work n=0
  work=$(mktemp -d) || return 1
  while IFS= read -r key_url; do
    [[ "$key_url" == https://* ]] || continue
    n=$((n + 1))
    if curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
         --connect-timeout 15 --max-time 60 "$key_url" -o "$work/key$n.asc" &&
       grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$work/key$n.asc"; then
      if command -v gpg &>/dev/null; then
        note "SoftMaker key from $key_url:"
        gpg --show-keys --with-fingerprint "$work/key$n.asc" 2>/dev/null | sed 's/^/      /'
      fi
      sudo rpm --import "$work/key$n.asc" || { rm -rf -- "$work"; return 1; }
    else
      warning "Could not fetch SoftMaker signing key: $key_url"
      rm -rf -- "$work"
      return 1
    fi
  done < <(sed -nE 's/^[[:space:]]*gpgkey[[:space:]]*=[[:space:]]*//p' "$repo" | tr -s ', ' '\n')
  rm -rf -- "$work"
  (( n > 0 ))
}

install_freeoffice() {
  info "[FREEOFFICE] Installing FreeOffice 2024"
  if rpm_app_installed "$FREEOFFICE_PKG"; then
    ok "FreeOffice already installed."
    try remove_installed_rpms 'libreoffice*'
    return 0
  fi
  if [[ "$(uname -m)" != x86_64 ]]; then
    warning "FreeOffice requires x86_64. LibreOffice will be kept."
    return 1
  fi
  ensure_sudo || return 1

  # Repository first: it supplies future updates through `dnf upgrade`.
  if ! setup_softmaker_repo; then
    warning "Could not configure the SoftMaker repository. LibreOffice will be kept."
    return 1
  fi
  if ! import_softmaker_keys; then
    warning "Could not import SoftMaker's signing key. LibreOffice will be kept."
    return 1
  fi

  # Newest build as published in the repository; pinned build as fallback.
  # -y, no stdin and a time limit: this query can never wait for the keyboard.
  local repo_id repo_url base cache file identity installed=0
  repo_id=$(sed -nE 's/^\[([^]]+)\].*/\1/p' /etc/yum.repos.d/softmaker.repo | head -n 1)
  repo_url=$(timeout 180 sudo dnf -y --repo="${repo_id:-softmaker}" \
               download --url "$FREEOFFICE_PKG" < /dev/null |
             grep -Eo 'https://[^[:space:]]+\.rpm' | head -n 1)
  base=${repo_url##*/}
  [[ "$base" == "${FREEOFFICE_PKG}-"*.x86_64.rpm ]] || base="${FREEOFFICE_PKG}-1238.x86_64.rpm"
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/fedora-y2k"
  mkdir -p -- "$cache" || { warning "Cannot create $cache."; return 1; }
  file="$cache/$base"

  if download_resumable "$file" \
       "https://www.softmaker.net/down/$base" \
       ${repo_url:+"$repo_url"} &&
     identity=$(rpm -qp --qf '%{NAME} %{ARCH}' "$file" 2>/dev/null) &&
     [[ "$identity" == "$FREEOFFICE_PKG x86_64" ]]; then
    sudo dnf install -y "$file" < /dev/null && rpm_app_installed "$FREEOFFICE_PKG" && installed=1
  else
    warning "FreeOffice download did not complete; trying DNF with stall tolerance."
    # Last resort: let DNF wait out stalls instead of aborting after 30 s.
    sudo dnf install -y --setopt=minrate=1 --setopt=timeout=300 "$FREEOFFICE_PKG" < /dev/null &&
      rpm_app_installed "$FREEOFFICE_PKG" && installed=1
  fi

  if (( installed )); then
    rm -f -- "$file"
    ok "FreeOffice installation confirmed."
    step "Removing LibreOffice (replaced by FreeOffice)"
    try remove_installed_rpms 'libreoffice*'
    return 0
  fi
  warning "FreeOffice installation failed. LibreOffice will be kept. See $LOG_FILE"
  note "Partial download kept at $file — re-run option [4] to continue it."
  return 1
}

# ─────────────────────────────────────────────
# FLATPAKS
# ─────────────────────────────────────────────
install_flatpaks() {
  info "[FLATPAK] Installing apps from Flathub"
  local app failures=0
  local -a pending=()
  if ! command -v flatpak >/dev/null; then
    if ! ensure_sudo || ! sudo dnf install -y flatpak || ! command -v flatpak >/dev/null; then
      warning "Flatpak is unavailable. Cannot install Flatpak applications."
      return 1
    fi
  fi
  for app in "${FLATPAK_IDS[@]}"; do
    if flatpak_app_installed "$app"; then
      ok "$app already installed."
    else
      pending+=("$app")
    fi
  done
  if [[ "${#pending[@]}" -gt 0 ]]; then
    if flatpak remote-add --system --if-not-exists flathub \
        https://flathub.org/repo/flathub.flatpakrepo; then
      # One transaction resolves shared runtimes once; a missing ref aborts the
      # whole batch, so anything still absent is retried individually.
      step "Installing ${#pending[@]} Flatpak(s) in one transaction"
      flatpak install --system -y --noninteractive flathub "${pending[@]}" || true
      for app in "${pending[@]}"; do
        if flatpak_app_installed "$app"; then
          ok "$app installation confirmed."
        elif flatpak install --system -y --noninteractive flathub "$app" && flatpak_app_installed "$app"; then
          ok "$app installation confirmed after individual retry."
        else
          warning "$app NOT installed successfully. See $LOG_FILE"
          failures=$((failures + 1))
        fi
      done
    else
      warning "Could not configure Flathub. Flathub applications were not installed."
      failures=$((failures + 1))
    fi
  fi
  # An existing app in either scope needs no remote/network modification.
  if flatpak_app_installed org.gnome.Connections; then
    ok "Connections already installed."
  elif flatpak remote-add --system --if-not-exists fedora oci+https://registry.fedoraproject.org &&
       flatpak install --system -y fedora org.gnome.Connections &&
       flatpak_app_installed org.gnome.Connections; then
    ok "Connections installation confirmed."
  else
    warning "Connections NOT installed successfully. Check its Fedora remote. See $LOG_FILE"
    failures=$((failures + 1))
  fi
  [[ "$failures" -eq 0 ]]
}

# ─────────────────────────────────────────────
# NVIDIA — internal install logic
# Called by install_nvidia() after detection/confirmation
# ─────────────────────────────────────────────
_nvidia_do_install() {
  local sb_state target_kernel module_signer CUDA_CONFIRM nvcc_path repo_file repo_id
  # Unknown Secure Boot state must not be mistaken for disabled.
  if [[ -d /sys/firmware/efi ]]; then
    if ! command -v mokutil >/dev/null; then
      nvidia_dnf install -y mokutil || { warning "Cannot check Secure Boot."; return 1; }
    fi
    sb_state=$(LC_ALL=C mokutil --sb-state 2>&1) || { warning "Cannot determine Secure Boot state: $sb_state"; return 1; }
    if [[ "$sb_state" == *enabled* ]]; then
      if ! sudo mokutil --test-key /etc/pki/akmods/certs/public_key.der >/dev/null 2>&1; then
        warning "Secure Boot is enabled and the akmods signing key is not enrolled. NVIDIA setup paused."
        note "Follow https://rpmfusion.org/Howto/Secure%20Boot to generate/enroll the akmods key, reboot to confirm enrollment, then run option [6]."
        return 1
      fi
    elif [[ "$sb_state" != *disabled* ]]; then
      warning "Unrecognized Secure Boot state: $sb_state"
      return 1
    fi
  else
    sb_state=disabled
  fi

  # Build for the newest installed kernel, which may differ after an upgrade.
  if ! target_kernel=$(rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V | tail -1); then
    warning "Cannot query installed kernels."
    return 1
  fi
  if [[ -z "$target_kernel" || ! -d "/usr/lib/modules/$target_kernel" ]]; then
    warning "Cannot determine the installed target kernel."
    return 1
  fi
  step "Installing NVIDIA driver from RPM Fusion for kernel $target_kernel"
  if ! nvidia_dnf install -y \
      "kernel-devel-$target_kernel" akmod-nvidia xorg-x11-drv-nvidia \
      xorg-x11-drv-nvidia-cuda xorg-x11-drv-nvidia-cuda-libs \
      xorg-x11-drv-nvidia-power nvidia-settings; then
    warning "NVIDIA package installation failed. Stopping this stage."
    return 1
  fi
  if ! rpm -q akmod-nvidia xorg-x11-drv-nvidia-cuda &>/dev/null; then
    warning "Required NVIDIA packages are still missing."
    return 1
  fi
  if ! sudo akmods --force --kernels "$target_kernel" ||
     ! modinfo -k "$target_kernel" nvidia &>/dev/null; then
    warning "NVIDIA module build failed for $target_kernel. Check /var/cache/akmods/."
    return 1
  fi
  if [[ "$sb_state" == *enabled* ]]; then
    module_signer=$(modinfo -k "$target_kernel" -F signer nvidia)
    if [[ -z "$module_signer" ]]; then
      warning "NVIDIA module is unsigned; Secure Boot would reject it."
      return 1
    fi
  fi
  if ! sudo dracut --force --kver "$target_kernel"; then
    warning "Could not regenerate initramfs for $target_kernel."
    return 1
  fi
  try sudo systemctl enable nvidia-hibernate nvidia-resume nvidia-suspend
  try nvidia_dnf install -y libva-nvidia-driver libva-utils vdpauinfo
  ok "NVIDIA packages and module installed for $target_kernel; runtime validation follows after reboot."
  note "The GPU model must be supported by this driver branch; older cards may require a legacy branch."

  echo
  note "The full CUDA Toolkit adds the nvcc compiler and development libraries."
  read -rp "  Install the optional NVIDIA CUDA Toolkit? [y/N]: " CUDA_CONFIRM || return 0
  [[ "${CUDA_CONFIRM,,}" == y ]] || return 0
  if [[ "$(uname -m)" != x86_64 ]]; then
    warning "This Fedora CUDA repository path is supported here only for x86_64."
    return 1
  fi
  repo_id="cuda-fedora${FEDORA_VER}-x86_64"
  repo_file=$(mktemp --suffix=.repo) || return 1
  if ! curl --proto '=https' --proto-redir '=https' -fL --retry 2 \
      --connect-timeout 15 --max-time 60 \
      "https://developer.download.nvidia.com/compute/cuda/repos/fedora${FEDORA_VER}/x86_64/cuda-fedora${FEDORA_VER}.repo" -o "$repo_file"; then
    rm -f -- "$repo_file"
    warning "CUDA repository unavailable for this Fedora version; Toolkit was not installed."
    return 1
  fi
  # Install a validated repo file with exclusions already applied, avoiding a
  # window where the NVIDIA repository could replace RPM Fusion's driver.
  if ! grep -qxF "[$repo_id]" "$repo_file" || [[ $(grep -c '^\[' "$repo_file") != 1 ]]; then
    rm -f -- "$repo_file"
    warning "Unexpected CUDA repository configuration."
    return 1
  fi
  if ! sed -i '/^[[:space:]]*exclude[[:space:]]*=/d; /^[[:space:]]*excludepkgs[[:space:]]*=/d' "$repo_file" ||
     ! printf '\nexcludepkgs=nvidia* libnvidia* kmod-nvidia* akmod-nvidia* xorg-x11-drv-nvidia* cuda-drivers*\n' >> "$repo_file"; then
    rm -f -- "$repo_file"
    warning "Could not prepare CUDA repository protections."
    return 1
  fi
  if [[ -f "/etc/yum.repos.d/cuda-fedora${FEDORA_VER}.repo" ]] &&
     ! sudo cp -p -- "/etc/yum.repos.d/cuda-fedora${FEDORA_VER}.repo" "/etc/yum.repos.d/cuda-fedora${FEDORA_VER}.repo.backup-$(date +%Y%m%d-%H%M%S)"; then
    rm -f -- "$repo_file"
    warning "Could not back up the existing CUDA repository configuration."
    return 1
  fi
  if ! sudo install -m 0644 "$repo_file" "/etc/yum.repos.d/cuda-fedora${FEDORA_VER}.repo"; then
    rm -f -- "$repo_file"
    warning "Could not configure CUDA repository."
    return 1
  fi
  rm -f -- "$repo_file"
  if ! nvidia_dnf --repo="$repo_id" install -y --refresh cuda-toolkit || ! rpm -q cuda-toolkit &>/dev/null; then
    warning "CUDA Toolkit installation failed. NVIDIA driver status is separate."
    return 1
  fi
  if ! nvcc_path=$(find_nvcc system) || ! "$nvcc_path" --version; then
    warning "Toolkit package is present, but nvcc could not be verified."
    return 1
  fi
  # shellcheck disable=SC2016  # $PATH must stay literal in the profile script
  if ! printf 'export PATH=%q${PATH:+:${PATH}}\n' "${nvcc_path%/*}" |
      sudo tee /etc/profile.d/fedora-y2k-cuda.sh >/dev/null; then
    warning "Could not configure CUDA PATH. Compiler: $nvcc_path"
    return 1
  fi
  ok "CUDA compiler verified. Open a new login shell to use nvcc from PATH."
  note "GPU execution and host-compiler compatibility still require a CUDA program test."
}

# ─────────────────────────────────────────────
# NVIDIA + CUDA
# Detection informs the user; both full setup and option [6] always ask.
# A missing PCI device or failed query must not silently decide for the user.
# ─────────────────────────────────────────────
install_nvidia() {
  info "[NVIDIA] Detecting GPU"
  local GPU_DEVICES GPU_CONFIRM mode="${1:-manual}" detection_ok=1
  if ! GPU_DEVICES=$(gpu_devices); then
    detection_ok=0
    warning "GPU query failed; this does not mean that no NVIDIA card is present."
  fi
  if [[ "$detection_ok" -eq 1 ]] && gpu_vendor_present 10de; then
    note "NVIDIA display device(s):"
    awk '$3 ~ /^10de:/ {print}' <<< "$GPU_DEVICES"
  else
    note "No NVIDIA GPU was identified. You can still request driver installation for supported hardware."
    note "A VM may not expose the physical GPU. Installing a driver alone does not expose it."
    [[ -z "$GPU_DEVICES" ]] || printf 'Detected PCI display devices:\n%s\n' "$GPU_DEVICES"
  fi
  read -rp "  Install NVIDIA driver? [yes/sim/N]: " GPU_CONFIRM || return 0
  case "${GPU_CONFIRM,,}" in
    yes|y|sim|s) ;;
    *) note "NVIDIA installation skipped."; return 0 ;;
  esac
  if [[ "$mode" == manual ]]; then
    prepare_nvidia_repos || return 1
  fi
  if ! _nvidia_do_install; then
    warning "NVIDIA/CUDA stage stopped before completion. Review the exact error above. Log: $LOG_FILE"
    return 1
  fi
}

# ─────────────────────────────────────────────
# GNOME EXTENSIONS
# ─────────────────────────────────────────────
install_gnome_extensions() {
  info "[EXTENSIONS] Installing GNOME extensions"
  local ext warnings_before=$WARN_COUNT

  if ! has_gui_session; then
    warning "No graphical session detected (no D-Bus session bus)."
    warning "GNOME extensions need a running GNOME session to install and enable."
    warning "Run option [7] from inside your GNOME session (not over SSH/TTY). Skipping."
    return 1
  fi

  export PATH="$HOME/.local/bin:$PATH"

  if ! command -v gext &>/dev/null; then
    step "Installing gnome-extensions-cli via pipx"
    if ! command -v pipx >/dev/null; then
      ensure_sudo && install_rpm_apps pipx || return 1
    fi
    pipx install gnome-extensions-cli || { warning "Could not install extension manager CLI."; return 1; }
    export PATH="$HOME/.local/bin:$PATH"
  fi

  if command -v gext &>/dev/null; then
    local extension_failures=0
    for ext in "${EXTENSIONS[@]}"; do
      ext="${ext%%#*}"
      ext="${ext//[[:space:]]/}"
      [[ -z "$ext" ]] && continue
      step "$ext"
      if extension_installed "$ext" || { gext install "$ext" && extension_installed "$ext"; }; then
        ok "$ext installation confirmed."
        if extension_install_only "$ext"; then
          note "$ext left disabled (enable it in Extension Manager when needed)."
        else
          try gext enable "$ext"
        fi
      else
        warning "$ext installation failed. See $LOG_FILE"
        extension_failures=$((extension_failures + 1))
      fi
    done
    if [[ "$extension_failures" -eq 0 ]]; then
      ok "All requested extensions are installed."
    else
      warning "$extension_failures extension(s) failed to install."
    fi
    note "Log out and back in (or reboot) to activate them — on Wayland, GNOME Shell does not reload extensions live."
    note "After a GNOME upgrade, some extensions may need a compatibility update before they load."
  else
    warning "gext not available. Install manually via Extension Manager."
    echo "  Required extensions:"
    printf '    - %s\n' "${EXTENSIONS[@]}"
  fi
  [[ "$WARN_COUNT" -eq "$warnings_before" ]]
}

# ─────────────────────────────────────────────
# BLOATWARE REMOVAL
# Run AFTER installing everything to avoid
# breaking dependencies during installation
# ─────────────────────────────────────────────
remove_bloat() {
  info "[CLEANUP] Removing bloatware"
  note "Only removing replaced apps when their replacements are installed."
  local warnings_before=${WARN_COUNT:-0}

  # Backup the package list before removing anything (recovery aid)
  BACKUP_FILE="$HOME/fedora-y2k-packages-before-cleanup-$(date +%Y%m%d-%H%M%S).txt"
  step "Backing up current package list to $BACKUP_FILE"
  if rpm -qa | sort > "$BACKUP_FILE" 2>/dev/null; then
    ok "Package inventory saved for recovery review: $BACKUP_FILE"
  else
    warning "Failed to write the package inventory; cleanup was not started."
    return 1
  fi

  step "Removing LibreOffice (replaced by FreeOffice)"
  if rpm_app_installed softmaker-freeoffice-2024; then
    try remove_installed_rpms 'libreoffice*'
  else
    warning "Keeping LibreOffice: FreeOffice installation is not confirmed."
  fi

  step "Removing default GNOME media players (replaced by VLC)"
  # Covers both: Fedora ≤42 (Totem) and Fedora ≥43 (Showtime/Decibels)
  if rpm_app_installed vlc; then
    try remove_installed_rpms showtime decibels totem totem-video-thumbnailer gnome-music rhythmbox
  else
    warning "Keeping media players: VLC is not installed."
  fi

  step "Removing duplicate terminal (keeping Ptyxis, default since Fedora 41)"
  if rpm_app_installed ptyxis; then
    try remove_installed_rpms gnome-terminal
  else
    warning "Keeping GNOME Terminal: Ptyxis is not installed."
  fi

  step "Removing RPM Extensions app (replaced by Extension Manager Flatpak)"
  if flatpak_app_installed com.mattjakeman.ExtensionManager; then
    try remove_installed_rpms gnome-extensions-app
  else
    warning "Keeping Extensions app: Extension Manager is not installed."
  fi

  step "Removing unnecessary apps"
  try remove_installed_rpms gnome-tour gnome-weather gnome-maps yelp dconf-editor htop \
    'jack-audio-connection-kit*' qjackctl

  step "Removing Fedora Media Writer (replaced by balenaEtcher/Ventoy)"
  if rpm_app_installed balena-etcher || rpm_app_installed ventoy; then
    try remove_installed_rpms mediawriter
  else
    warning "Keeping Media Writer: neither balenaEtcher nor Ventoy is installed."
  fi

  step "Removing Cheese (replaced by Snapshot)"
  if rpm_app_installed snapshot; then
    try remove_installed_rpms cheese
  else
    warning "Keeping Cheese: Snapshot is not installed."
  fi

  step "Removing Piper (replaced by OpenLogi)"
  if rpm_app_installed openlogi; then
    try remove_installed_rpms piper
  else
    warning "Keeping Piper: OpenLogi is not installed."
  fi

  step "Removing unnecessary Flatpaks"
  local obsolete_app
  for obsolete_app in \
    org.gnome.Showtime org.gnome.Decibels org.gnome.Totem org.gnome.Music \
    org.freedesktop.Piper org.gnome.Help com.usebruno.Bruno; do
    case "$obsolete_app" in
      org.freedesktop.Piper)
        rpm_app_installed openlogi || continue ;;
      org.gnome.Showtime|org.gnome.Decibels|org.gnome.Totem|org.gnome.Music)
        rpm_app_installed vlc || continue ;;
    esac
    remove_flatpak_app "$obsolete_app"
  done

  # Keep unrelated orphan packages; this cleanup targets the explicit app list.

  if [[ "${WARN_COUNT:-0}" -gt "$warnings_before" ]]; then
    note "Cleanup finished with warnings. Review failed removals and retained applications above."
    return 1
  fi
  ok "Cleanup complete."
}

# ─────────────────────────────────────────────
# VISUAL SETTINGS & DEFAULT APPS
# ─────────────────────────────────────────────

configure_chrome_launcher() {
  local source="$1" destination="$2" temporary
  [[ -f "$source" ]] || { warning "Chrome launcher not found."; return 1; }
  mkdir -p "${destination%/*}" || return 1
  # Keep user customizations and modify only Chrome Exec entries.
  [[ ! -f "$destination" ]] || source="$destination"
  if ! grep -qE '^Exec=/usr/bin/google-chrome-stable([[:space:]]|$)' "$source"; then
    warning "Custom Chrome launcher uses an unexpected executable; keeping it unchanged."
    return 1
  fi
  temporary=$(mktemp "${destination}.XXXXXX") || return 1
  if ! awk '
    /^Exec=\/usr\/bin\/google-chrome-stable([[:space:]]|$)/ {
      if ($0 !~ /--ozone-platform=/)
        sub(/^Exec=\/usr\/bin\/google-chrome-stable/, "& --ozone-platform=wayland")
      if ($0 !~ /TouchpadOverscrollHistoryNavigation/) {
        if (match($0, /--enable-features=[^[:space:]]+/))
          $0=substr($0,1,RSTART+RLENGTH-1) ",TouchpadOverscrollHistoryNavigation" substr($0,RSTART+RLENGTH)
        else
          sub(/^Exec=\/usr\/bin\/google-chrome-stable/, "& --enable-features=TouchpadOverscrollHistoryNavigation")
      }
    }
    {print}
  ' "$source" > "$temporary"; then
    rm -f -- "$temporary"
    return 1
  fi
  if [[ -f "$destination" ]] && ! cmp -s "$temporary" "$destination"; then
    cp -p -- "$destination" "${destination}.backup-$(date +%Y%m%d-%H%M%S)" || {
      rm -f -- "$temporary"; return 1;
    }
  fi
  if ! chmod 644 "$temporary" || ! mv -f -- "$temporary" "$destination"; then
    rm -f -- "$temporary"
    return 1
  fi
}

set_media_defaults() {
  local mime actual failures=0
  for mime in "$@"; do
    # Native tools preserve unrelated Added/Removed Associations sections.
    xdg-mime default vlc.desktop "$mime" || true
    gio mime "$mime" vlc.desktop >/dev/null 2>&1 || true
    actual=$(xdg-mime query default "$mime") || actual=""
    if [[ "$actual" != vlc.desktop ]]; then
      warning "Could not confirm VLC as the default for $mime."
      failures=$((failures + 1))
    fi
  done
  [[ "$failures" -eq 0 ]]
}

apply_settings() {
  info "[SETTINGS] Applying GNOME settings and default apps"
  local warnings_before=$WARN_COUNT wallpaper_tmp
  local DESKTOP_SRC DESKTOP_DEST WALLPAPER_URL WALLPAPER_PATH
  local -a MEDIA_TYPES
  local data_home="${XDG_DATA_HOME:-$HOME/.local/share}"

  if ! has_gui_session; then
    warning "No graphical session detected (no D-Bus session bus)."
    warning "Visual settings rely on gsettings/gio and must run inside your GNOME session."
    warning "Run option [8] from a terminal inside GNOME (not over SSH/TTY). Skipping."
    return 1
  fi

  # ── Appearance ──
  try gsettings set org.gnome.desktop.interface icon-theme         'Papirus'
  try gsettings set org.gnome.desktop.interface color-scheme       'prefer-dark'
  try gsettings set org.gnome.desktop.interface clock-show-date    true
  try gsettings set org.gnome.desktop.interface clock-show-seconds true

  # ── Title bar buttons: add Minimize and Maximize (right side) ──
  try gsettings set org.gnome.desktop.wm.preferences button-layout 'appmenu:minimize,maximize,close'

  # ── Dock favorites (Chrome, Files, Text Editor, Terminal, Calculator) ──
  # GNOME's own dash always shows the App Grid button — no config needed
  step "Setting dock shortcuts"
  try gsettings set org.gnome.shell favorite-apps \
    "['google-chrome.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.TextEditor.desktop', 'org.gnome.Ptyxis.desktop', 'org.gnome.Calculator.desktop']"

  # ── Default browser: Google Chrome ──
  step "Setting Google Chrome as default web browser"
  if [[ -f /usr/share/applications/google-chrome.desktop ]]; then
    try xdg-settings set default-web-browser google-chrome.desktop
  else
    warning "Chrome is absent; keeping the current default browser."
  fi

  # ── Default media player: VLC ──
  step "Setting VLC as default audio and video player"

  if [[ ! -f /usr/share/applications/vlc.desktop ]]; then
    warning "VLC is not installed yet — skipping default media player setup."
    warning "Re-run option [8] after installing VLC (RPM: vlc)."
  else
    MEDIA_TYPES=(
    video/mp4
    video/x-matroska
    video/webm
    video/avi
    video/quicktime
    video/x-msvideo
    video/mpeg
    video/x-flv
    video/3gpp
    video/ogg
    audio/mpeg
    audio/ogg
    audio/flac
    audio/x-wav
    audio/aac
    audio/mp4
    audio/x-m4a
    audio/opus
    audio/webm
  )

  if set_media_defaults "${MEDIA_TYPES[@]}"; then
    ok "VLC defaults confirmed for the requested media types."
  fi
  fi

  # Apply Wayland flags only in a Wayland session. Preserve existing launchers.
  if [[ "${XDG_SESSION_TYPE:-}" == wayland || -n "${WAYLAND_DISPLAY:-}" ]]; then
    step "Configuring Chrome for Wayland touchpad gestures"
    DESKTOP_SRC="/usr/share/applications/google-chrome.desktop"
    DESKTOP_DEST="$data_home/applications/google-chrome.desktop"
    if configure_chrome_launcher "$DESKTOP_SRC" "$DESKTOP_DEST"; then
      ok "Chrome launcher configured; existing arguments preserved."
    else
      warning "Chrome launcher configuration was not completed."
    fi
  fi

  # ── Wallpaper ──
  step "Downloading and applying wallpaper"
  WALLPAPER_URL="https://raw.githubusercontent.com/felipy2k/Fedora-Y2K/main/Y2K_Wallpaper.jpeg"
  WALLPAPER_PATH="$HOME/Pictures/Y2K_Wallpaper.jpeg"
  if mkdir -p "$HOME/Pictures" && wallpaper_tmp=$(mktemp "$HOME/Pictures/.y2k-wallpaper.XXXXXX"); then
    if curl --proto '=https' --proto-redir '=https' -fL --retry 2 \
        --connect-timeout 15 --max-time 180 "$WALLPAPER_URL" -o "$wallpaper_tmp" &&
        [[ -s "$wallpaper_tmp" ]] && mv -f -- "$wallpaper_tmp" "$WALLPAPER_PATH"; then
      if gsettings set org.gnome.desktop.background picture-uri "file://$WALLPAPER_PATH" &&
         gsettings set org.gnome.desktop.background picture-uri-dark "file://$WALLPAPER_PATH" &&
         gsettings set org.gnome.desktop.background picture-options zoom; then
        ok "Wallpaper applied."
      else
        warning "Wallpaper downloaded, but desktop settings could not be applied."
      fi
    else
      rm -f -- "$wallpaper_tmp"
      warning "Wallpaper download failed; previous image preserved."
    fi
  else
    warning "Cannot create the wallpaper download file."
  fi

  if [[ "$WARN_COUNT" -eq "$warnings_before" ]]; then
    ok "Settings applied."
  else
    warning "Some settings could not be applied; review the messages above."
    return 1
  fi
}

# ─────────────────────────────────────────────
# FINAL VERIFICATION
# ─────────────────────────────────────────────
verify_final() {
  info "[VERIFICATION] Checking final system state"
  local warnings_before=$WARN_COUNT installed_names
  local REMOVED_CHECK BROWSER VIDEO_DEFAULT AUDIO_DEFAULT BUTTONS

  echo
  echo -e "${BOLD}── Packages that should have been REMOVED ──${NC}"
  if installed_names=$(rpm -qa --qf '%{NAME}\n'); then
    REMOVED_CHECK=$(grep -E \
      '^(libreoffice.*|showtime|decibels|totem|totem-video-thumbnailer|gnome-music|rhythmbox|gnome-tour|gnome-weather|gnome-maps|yelp|dconf-editor|htop|piper|gnome-terminal|gnome-extensions-app|mediawriter|cheese)$' \
      <<< "$installed_names" || true)
    if [[ -z "$REMOVED_CHECK" ]]; then
      ok "No unwanted packages found."
    else
      warning "Still present (some may have been retained because their replacements failed):"
      printf '%s\n' "$REMOVED_CHECK"
    fi
  else
    warning "Cannot query installed RPMs; cleanup status is unknown."
  fi

  echo
  echo -e "${BOLD}── Expected app inventory ──${NC}"
  try verify_app_inventory

  echo
  echo -e "${BOLD}── Essential codecs ──${NC}"
  if rpm -q ffmpeg &>/dev/null && ! rpm -q ffmpeg-free &>/dev/null; then
    ok "Full ffmpeg installed (ffmpeg-free replaced)."
  else
    warning "Full ffmpeg is missing or ffmpeg-free remains installed."
  fi
  local codec_pkg codec_missing=0 GPU_DEVICES=""
  GPU_DEVICES=$(gpu_devices 2>/dev/null) || GPU_DEVICES=""
  for codec_pkg in gstreamer1-plugins-bad-freeworld gstreamer1-plugins-ugly \
      gstreamer1-plugin-libav gstreamer1-plugin-openh264 mozilla-openh264 \
      libheif-freeworld libdvdcss; do
    if ! rpm -q "$codec_pkg" &>/dev/null; then
      warning "Missing codec package: $codec_pkg"
      codec_missing=$((codec_missing + 1))
    fi
  done
  if rpm -q vlc &>/dev/null && ! rpm -q vlc-plugins-freeworld &>/dev/null; then
    warning "Missing codec package: vlc-plugins-freeworld"
    codec_missing=$((codec_missing + 1))
  fi
  if gpu_vendor_present 8086 && ! rpm -q intel-media-driver &>/dev/null; then
    warning "Intel GPU without full intel-media-driver (H.264/HEVC hardware decode limited)."
    codec_missing=$((codec_missing + 1))
  fi
  if gpu_vendor_present 1002 && ! rpm -q mesa-va-drivers-freeworld &>/dev/null; then
    warning "AMD GPU without mesa-va-drivers-freeworld (H.264/HEVC hardware decode disabled)."
    codec_missing=$((codec_missing + 1))
  fi
  if [[ "$codec_missing" -eq 0 ]]; then
    ok "Codec packages and hardware decode drivers present."
  fi

  echo
  echo -e "${BOLD}── Default applications ──${NC}"
  BROWSER=$(xdg-settings get default-web-browser 2>/dev/null || echo "not set")
  echo "  Default browser : $BROWSER"
  VIDEO_DEFAULT=$(xdg-mime query default video/mp4 2>/dev/null || echo "not set")
  echo "  Default video   : $VIDEO_DEFAULT"
  AUDIO_DEFAULT=$(xdg-mime query default audio/mpeg 2>/dev/null || echo "not set")
  echo "  Default audio   : $AUDIO_DEFAULT"
  BUTTONS=$(gsettings get org.gnome.desktop.wm.preferences button-layout 2>/dev/null || echo "not set")
  echo "  Title bar btns  : $BUTTONS"
  if [[ "$BROWSER" == *"google-chrome"* ]]; then ok "Chrome is default browser."; else warning "Chrome is NOT the default browser."; fi
  if [[ "$VIDEO_DEFAULT" == *"vlc"* ]];     then ok "VLC is default video player."; else warning "VLC is NOT the default video player."; fi
  if [[ "$AUDIO_DEFAULT" == *"vlc"* ]];     then ok "VLC is default audio player."; else warning "VLC is NOT the default audio player."; fi
  if [[ "$BUTTONS" == *"minimize,maximize"* ]]; then ok "Minimize/Maximize buttons active."; else warning "Minimize/Maximize buttons not set."; fi

  echo
  echo -e "${BOLD}── NVIDIA GPU ──${NC}"
  try verify_nvidia

  echo
  echo -e "${BOLD}── GNOME Extensions ──${NC}"
  if command -v gnome-extensions &>/dev/null; then
    if ! gnome-extensions list --enabled; then
      warning "Could not query enabled GNOME extensions."
    fi
  else
    warning "gnome-extensions not available."
  fi
  [[ "$WARN_COUNT" -eq "$warnings_before" ]]
}

# ─────────────────────────────────────────────
# RUN EVERYTHING
# Correct order: install everything → remove bloat
# ─────────────────────────────────────────────
run_all() {
  local AVAIL_GB DISK_CONFIRM="" CONFIRM=""
  echo
  echo -e "${YELLOW}This will run all steps in the correct order.${NC}"
  echo -e "${CYAN}Order: repos → update → RPMs/3rd-party → FreeOffice → Flatpaks → NVIDIA → Extensions → Remove bloat → Settings → Verify${NC}"
  echo

  # Disk space check — full install needs roughly 15+ GB free
  AVAIL_GB=$(df -BG --output=avail / 2>/dev/null | tail -1 | tr -dc '0-9')
  if [[ -n "$AVAIL_GB" ]]; then
    echo -e "${BOLD}Free space on /: ${AVAIL_GB} GB${NC}"
    if [[ "$AVAIL_GB" -lt 15 ]]; then
      warning "Less than 15 GB free — full install may run out of space (Steam + Blender + CUDA can easily exceed this)."
      read -rp "Continue anyway? [y/N]: " DISK_CONFIRM || return 0
      [[ "${DISK_CONFIRM,,}" != "y" ]] && { warning "Cancelled."; return; }
    fi
  fi

  read -rp "Confirm? [y/N]: " CONFIRM || return 0
  [[ "${CONFIRM,,}" != "y" ]] && { warning "Cancelled."; return; }

  # Authenticate sudo up front (and keep it alive) so the long install
  # never pauses for a password halfway through.
  ensure_sudo || { warning "Cannot proceed without sudo authentication."; return 1; }

  # Reset warning counter for clean final summary
  WARN_COUNT=0

  add_repos || return 1
  update_system || return 1
  try install_rpms    # Installs everything (including codecs)
  try install_freeoffice # FreeOffice before removing LibreOffice
  try install_flatpaks
  try install_nvidia auto
  try install_gnome_extensions
  remove_bloat        # Removes LibreOffice and bloat AFTER installing everything
  apply_settings      # Visual settings + default apps
  apply_dnf_safety_setting  # best=False — only AFTER everything is installed
  verify_final

  echo
  echo -e "${BOLD}════════════════════════════════════════${NC}"
  echo -e "${BOLD}   SETUP SUMMARY${NC}"
  echo -e "${BOLD}════════════════════════════════════════${NC}"
  if [[ "$WARN_COUNT" -eq 0 ]]; then
    ok "Setup complete with no warnings!"
  else
    note "Setup complete with $WARN_COUNT warning(s) — review the log above."
  fi
  echo "  Full log saved to: $LOG_FILE"
  echo -e "${YELLOW}⚠ Reboot the system to activate all drivers and settings.${NC}"
  [[ "$WARN_COUNT" -eq 0 ]]
}

# ─────────────────────────────────────────────
# MAIN LOOP
# ─────────────────────────────────────────────
while true; do
  show_menu || break

  case "$CHOICE" in
    1) run_all ;;
    2) ensure_sudo && { protect_cuda_driver_packages && update_system; } ;;
    3) ensure_sudo && remove_bloat ;;
    4) ensure_sudo && {
      if add_repos; then
        rpm_status=0
        install_rpms || rpm_status=1
        install_freeoffice || rpm_status=1
        [[ "$rpm_status" -eq 0 ]]
      else
        false
      fi
    } ;;
    5) install_flatpaks ;;
    6) ensure_sudo && install_nvidia manual ;;
    7) install_gnome_extensions ;;
    8) apply_settings ;;
    9) verify_final ;;
    0) echo "Exiting."; exit 0 ;;
    r|R) echo "Rebooting..."; sudo reboot ;;
    *) warning "Invalid option." ;;
  esac

  action_status=$?
  if [[ "$action_status" -ne 0 ]]; then
    warning "Option $CHOICE finished with errors (status $action_status). Review: $LOG_FILE"
  fi
  echo
  read -rp "Press ENTER to return to the menu..." _ || break
done
