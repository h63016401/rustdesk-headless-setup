#!/usr/bin/env bash
#
# setup_headless_display.sh
# Sets up a virtual display for headless Ubuntu / Raspberry Pi OS
# so that RustDesk works without a physical monitor.
# Also configures RustDesk permanent password for unattended access.
#
# Supports: Ubuntu 20.04+, Raspberry Pi OS (Bookworm+)
# One-liner install:
#   curl -fsSL https://raw.githubusercontent.com/h63016401/rustdesk-headless-setup/main/setup_headless_display.sh | sudo bash

set -euo pipefail

# ── defaults ────────────────────────────────────────────────────────
HDMI_PORT="${HDMI_PORT:-1}"
WIDTH="${WIDTH:-1920}"
HEIGHT="${HEIGHT:-1080}"
REFRESH="${REFRESH:-60}"
DISPLAY_MODE="${DISPLAY_MODE:-auto}"
RUSTDESK_PASSWORD="${RUSTDESK_PASSWORD:-}"
SKIP_RUSTDESK="${SKIP_RUSTDESK:-0}"

TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
SCRIPT_OWNER="${SUDO_USER:-${USER:-$(whoami)}}"
SCRIPT_HOME="$(getent passwd "${SCRIPT_OWNER}" | cut -d: -f6)"
PLATFORM=""  # "rpi" or "ubuntu"

# ── usage ───────────────────────────────────────────────────────────
usage() {
  cat <<'EOF'
Usage:
  sudo ./setup_headless_display.sh [options]

  Or one-liner install:
  curl -fsSL https://raw.githubusercontent.com/h63016401/rustdesk-headless-setup/main/setup_headless_display.sh | sudo bash

Options:
  --password <pwd>    Set RustDesk permanent password (required for unattended access)
  --skip-rustdesk     Skip RustDesk configuration
  --x11               Force X11 display server (RPi only)
  --wayland           Force Wayland display server (RPi only)
  --hdmi <1|2>        HDMI port to target (RPi only, default: 1)
  --width <pixels>    Width, default: 1920
  --height <pixels>   Height, default: 1080
  --refresh <hz>      Refresh rate, default: 60
  --help              Show this help

Environment variables:
  HDMI_PORT, WIDTH, HEIGHT, REFRESH, DISPLAY_MODE, RUSTDESK_PASSWORD, SKIP_RUSTDESK

Examples:
  # Ubuntu - basic setup
  sudo ./setup_headless_display.sh --password mypassword

  # Raspberry Pi - X11 mode
  sudo ./setup_headless_display.sh --x11 --password mypassword

  # Raspberry Pi - custom resolution
  sudo ./setup_headless_display.sh --hdmi 2 --width 1280 --height 720 --password mypassword
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

info() {
  echo "[INFO] $*"
}

warn() {
  echo "[WARN] $*"
}

# ── platform detection ──────────────────────────────────────────────
detect_platform() {
  if [[ -f /boot/firmware/config.txt ]] || [[ -f /boot/config.txt ]]; then
    if grep -qi "raspb\|raspberry" /proc/device-tree/model 2>/dev/null ||
       grep -qi "raspb\|raspberry" /proc/cpuinfo 2>/dev/null; then
      PLATFORM="rpi"
      info "Detected platform: Raspberry Pi OS"
      return
    fi
  fi

  if [[ -f /etc/os-release ]]; then
    local id
    id="$(. /etc/os-release && echo "${ID:-}")"
    case "${id}" in
      ubuntu|pop|linuxmint|elementary|zorin)
        PLATFORM="ubuntu"
        info "Detected platform: Ubuntu / Ubuntu-based (${id})"
        return
        ;;
      debian)
        # Debian on non-RPi hardware
        PLATFORM="ubuntu"
        info "Detected platform: Debian"
        return
        ;;
      raspbian)
        PLATFORM="rpi"
        info "Detected platform: Raspberry Pi OS (raspbian)"
        return
        ;;
    esac
  fi

  # fallback: check if it looks like Ubuntu-ish
  if command -v apt >/dev/null 2>&1; then
    PLATFORM="ubuntu"
    warn "Could not detect platform precisely, assuming Ubuntu-based"
  else
    die "Unsupported platform. This script supports Ubuntu 20.04+ and Raspberry Pi OS."
  fi
}

# ── arg parsing ─────────────────────────────────────────────────────
require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Please run this script with sudo"
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --x11)
        DISPLAY_MODE="x11"
        shift
        ;;
      --wayland)
        DISPLAY_MODE="wayland"
        shift
        ;;
      --hdmi)
        [[ $# -ge 2 ]] || die "--hdmi requires a value"
        HDMI_PORT="$2"
        shift 2
        ;;
      --width)
        [[ $# -ge 2 ]] || die "--width requires a value"
        WIDTH="$2"
        shift 2
        ;;
      --height)
        [[ $# -ge 2 ]] || die "--height requires a value"
        HEIGHT="$2"
        shift 2
        ;;
      --refresh)
        [[ $# -ge 2 ]] || die "--refresh requires a value"
        REFRESH="$2"
        shift 2
        ;;
      --password)
        [[ $# -ge 2 ]] || die "--password requires a value"
        RUSTDESK_PASSWORD="$2"
        shift 2
        ;;
      --skip-rustdesk)
        SKIP_RUSTDESK=1
        shift
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

validate_args() {
  [[ "${WIDTH}" =~ ^[0-9]+$ ]]   || die "--width must be numeric"
  [[ "${HEIGHT}" =~ ^[0-9]+$ ]]  || die "--height must be numeric"
  [[ "${REFRESH}" =~ ^[0-9]+$ ]] || die "--refresh must be numeric"
  [[ -n "${SCRIPT_HOME}" && -d "${SCRIPT_HOME}" ]] || die "Could not resolve home directory for ${SCRIPT_OWNER}"

  if [[ "${PLATFORM}" == "rpi" ]]; then
    [[ "${HDMI_PORT}" =~ ^[12]$ ]] || die "--hdmi must be 1 or 2"
    if [[ "${DISPLAY_MODE}" == "auto" ]]; then
      DISPLAY_MODE="x11"
    fi
    [[ "${DISPLAY_MODE}" == "x11" || "${DISPLAY_MODE}" == "wayland" ]] || die "DISPLAY_MODE must be x11 or wayland"
  fi
}

# ── Common: install X11 dependencies ────────────────────────────────
install_x11_deps() {
  info "Installing X11 dependencies..."
  apt-get update -qq
  if ! apt-get install -y -qq \
    xserver-xorg-video-dummy \
    x11-xserver-utils \
    xdg-utils 2>&1; then
    warn "Some X11 packages failed to install, continuing anyway..."
  fi
  info "X11 dependencies installed"
}

# ── Common: generate modeline ───────────────────────────────────────
generate_modeline() {
  local w="$1" h="$2" r="$3"
  if command -v cvt >/dev/null 2>&1; then
    cvt "${w}" "${h}" "${r}" 2>/dev/null | grep Modeline | sed 's/.*Modeline[[:space:]]*"[^"]*"[[:space:]]*//'
  else
    # Fallback: use approximate CVT formula for common resolutions
    case "${w}x${h}" in
      1920x1080) echo "172.80 1920 2040 2248 2576 1080 1081 1084 1118 -HSync +VSync" ;;
      1280x720)  echo "74.48 1280 1336 1472 1664 720 721 724 746 -HSync +VSync" ;;
      1600x900)  echo "118.25 1600 1696 1856 2112 900 901 904 934 -HSync +VSync" ;;
      2560x1440) echo "312.25 2560 2752 3024 3488 1440 1441 1444 1490 -HSync +VSync" ;;
      *)
        warn "cvt not available and no built-in modeline for ${w}x${h}, using 1920x1080 fallback"
        echo "172.80 1920 2040 2248 2576 1080 1081 1084 1118 -HSync +VSync"
        ;;
    esac
  fi
}

# ── Ubuntu: dummy display driver ────────────────────────────────────
setup_ubuntu_headless() {
  info "Setting up virtual display for Ubuntu (dummy driver)..."

  install_x11_deps

  local xorg_conf_dir="/etc/X11/xorg.conf.d"
  local xorg_conf="${xorg_conf_dir}/10-headless.conf"

  mkdir -p "${xorg_conf_dir}"

  # Backup existing config if present
  if [[ -f "${xorg_conf}" ]]; then
    cp "${xorg_conf}" "${xorg_conf}.bak.${TIMESTAMP}"
    info "Backed up existing ${xorg_conf}"
  fi

  cat > "${xorg_conf}" <<XORGEOF
# Auto-generated by setup_headless_display.sh
# Virtual display for headless RustDesk access

Section "Device"
    Identifier  "Configured Video Device"
    Driver      "dummy"
    VideoRam    256000
EndSection

Section "Monitor"
    Identifier  "Configured Monitor"
    HorizSync   28.0-80.0
    VertRefresh 48.0-75.0
    Modeline    "${WIDTH}x${HEIGHT}_${REFRESH}" $(generate_modeline "${WIDTH}" "${HEIGHT}" "${REFRESH}")
EndSection

Section "Screen"
    Identifier  "Default Screen"
    Monitor     "Configured Monitor"
    Device      "Configured Video Device"
    DefaultDepth 24
    SubSection "Display"
        Depth   24
        Modes   "${WIDTH}x${HEIGHT}_${REFRESH}"
    EndSubSection
EndSection
XORGEOF

  info "Created ${xorg_conf}"

  # For GDM (GNOME Display Manager) - enable automatic login to create session
  local gdm_conf="/etc/gdm3/custom.conf"
  if [[ -f "${gdm_conf}" ]]; then
    if ! grep -q "^WaylandEnable=false" "${gdm_conf}" 2>/dev/null; then
      # Force X11 for GDM so dummy driver works
      sed -i '/^\[daemon\]/a WaylandEnable=false' "${gdm_conf}" 2>/dev/null || true
      info "Disabled Wayland in GDM (X11 required for dummy driver)"
    fi
  fi

  # For LightDM
  local lightdm_conf="/etc/lightdm/lightdm.conf.d"
  if command -v lightdm >/dev/null 2>&1; then
    mkdir -p "${lightdm_conf}"
    cat > "${lightdm_conf}/10-headless.conf" <<LDMEOF
[Seat:*]
xserver-command=X -nocursor
LDMEOF
    info "Configured LightDM for headless"
  fi

  info "Ubuntu virtual display configured (${WIDTH}x${HEIGHT}@${REFRESH})"
}

# ── RPi: cmdline.txt + xrandr force script ──────────────────────────
setup_rpi_headless() {
  local cmdline_file=""
  if [[ -f /boot/firmware/cmdline.txt ]]; then
    cmdline_file="/boot/firmware/cmdline.txt"
  elif [[ -f /boot/cmdline.txt ]]; then
    cmdline_file="/boot/cmdline.txt"
  else
    die "Could not find cmdline.txt"
  fi

  info "Setting up headless display for Raspberry Pi..."

  install_x11_deps

  # Switch display server if raspi-config available
  if command -v raspi-config >/dev/null 2>&1; then
    if [[ "${DISPLAY_MODE}" == "x11" ]]; then
      info "Switching display server to X11"
      raspi-config nonint do_wayland W1
    else
      info "Switching display server to labwc/Wayland"
      raspi-config nonint do_wayland W3
    fi
  fi

  # Update cmdline.txt
  local video_arg="video=HDMI-A-${HDMI_PORT}:${WIDTH}x${HEIGHT}M@${REFRESH}"
  local hotplug_arg="vc4.force_hotplug=1"
  local backup_file="${cmdline_file}.bak.${TIMESTAMP}"

  cp "${cmdline_file}" "${backup_file}"
  info "Backup created: ${backup_file}"

  local current
  current="$(<"${cmdline_file}")"
  current="${current//$'\n'/ }"
  current="$(printf '%s' "${current}" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  current="$(printf '%s' "${current}" | sed -E 's#(^| )video=HDMI-A-[12]:[^ ]+##g')"
  current="$(printf '%s' "${current}" | sed -E 's#(^| )vc4\.force_hotplug=1##g')"
  current="$(printf '%s' "${current}" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"

  if [[ -n "${current}" ]]; then
    current="${current} ${video_arg} ${hotplug_arg}"
  else
    current="${video_arg} ${hotplug_arg}"
  fi

  printf '%s\n' "${current}" > "${cmdline_file}"
  info "Updated ${cmdline_file}: ${video_arg} ${hotplug_arg}"

  # Install X11 force script (for X11 mode)
  if [[ "${DISPLAY_MODE}" == "x11" ]]; then
    install_rpi_x11_force_script
  fi
}

install_rpi_x11_force_script() {
  local force_dir="${SCRIPT_HOME}/.local/bin"
  local force_path="${force_dir}/force-headless-1080p.sh"
  local xprofile_path="${SCRIPT_HOME}/.xprofile"

  mkdir -p "${force_dir}"

  cat > "${force_path}" <<'FORCEOF'
#!/usr/bin/env bash
set -euo pipefail

WIDTH="__WIDTH__"
HEIGHT="__HEIGHT__"
REFRESH="__REFRESH__"
MODE_NAME="${WIDTH}x${HEIGHT}"
LOG_FILE="${HOME}/.local/state/force-headless.log"

mkdir -p "${HOME}/.local/state"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "${LOG_FILE}"
}

if ! command -v xrandr >/dev/null 2>&1; then
  log "xrandr not found"
  exit 0
fi

for _ in $(seq 1 20); do
  if xrandr >/dev/null 2>&1; then break; fi
  sleep 1
done

XRANDR_OUTPUT="$(xrandr --query 2>/dev/null || true)"
if [[ -z "${XRANDR_OUTPUT}" ]]; then
  log "xrandr query returned no output"
  exit 0
fi

OUTPUT_NAME="$(
  printf '%s\n' "${XRANDR_OUTPUT}" |
    awk '/ connected/{print $1; exit} /^(HDMI-1|HDMI-2|HDMI-A-1|HDMI-A-2) /{print $1; exit}'
)"

if [[ -z "${OUTPUT_NAME}" ]]; then
  log "no display output found"
  exit 0
fi

if ! printf '%s\n' "${XRANDR_OUTPUT}" | grep -qE "(^|[[:space:]])${MODE_NAME}([[:space:]]|$)"; then
  MODELINE="$(
    if command -v cvt >/dev/null 2>&1; then
      cvt "${WIDTH}" "${HEIGHT}" "${REFRESH}" | awk '/Modeline /{$1=""; sub(/^ /, ""); print; exit}'
    else
      printf '"1920x1080_60.00" 172.80 1920 2040 2248 2576 1080 1081 1084 1118 -hsync +vsync'
    fi
  )"

  if [[ -n "${MODELINE}" ]]; then
    MODE_ID="$(printf '%s\n' "${MODELINE}" | awk '{print $1}' | tr -d '"')"
    xrandr --newmode ${MODELINE} 2>/dev/null || true
    xrandr --addmode "${OUTPUT_NAME}" "${MODE_ID}" 2>/dev/null || true
    xrandr --output "${OUTPUT_NAME}" --mode "${MODE_ID}" --rate "${REFRESH}" 2>/dev/null || true
    log "added custom mode ${MODE_ID} to ${OUTPUT_NAME}"
  fi
fi

xrandr --output "${OUTPUT_NAME}" --primary --mode "${MODE_NAME}" --rate "${REFRESH}" 2>/dev/null && {
  log "set ${OUTPUT_NAME} to ${MODE_NAME}@${REFRESH}"
  exit 0
}

MODE_ID="${WIDTH}x${HEIGHT}_${REFRESH}.00"
xrandr --output "${OUTPUT_NAME}" --primary --mode "${MODE_ID}" --rate "${REFRESH}" 2>/dev/null && {
  log "set ${OUTPUT_NAME} to ${MODE_ID}"
  exit 0
}

log "failed to set ${OUTPUT_NAME} to ${WIDTH}x${HEIGHT}@${REFRESH}"
exit 0
FORCEOF

  # Replace placeholders
  sed -i "s/__WIDTH__/${WIDTH}/g; s/__HEIGHT__/${HEIGHT}/g; s/__REFRESH__/${REFRESH}/g" "${force_path}"

  chmod 755 "${force_path}"

  cat > "${xprofile_path}" <<'XPEOF'
#!/usr/bin/env bash
if [[ -x "${HOME}/.local/bin/force-headless-1080p.sh" ]]; then
  "${HOME}/.local/bin/force-headless-1080p.sh" &
fi
XPEOF

  chmod 755 "${xprofile_path}"
  chown "${SCRIPT_OWNER}:${SCRIPT_OWNER}" "${force_path}" "${xprofile_path}"
  info "Installed X11 force script: ${force_path}"
}

# ── RustDesk configuration ──────────────────────────────────────────
setup_rustdesk() {
  if [[ "${SKIP_RUSTDESK}" -eq 1 ]]; then
    info "Skipping RustDesk configuration (--skip-rustdesk)"
    return
  fi

  # Check if RustDesk is installed
  if ! command -v rustdesk >/dev/null 2>&1; then
    warn "RustDesk is not installed. Installing..."
    install_rustdesk
  fi

  if ! command -v rustdesk >/dev/null 2>&1; then
    warn "RustDesk installation failed or not found. Skipping configuration."
    return
  fi

  # Set permanent password
  if [[ -n "${RUSTDESK_PASSWORD}" ]]; then
    info "Setting RustDesk permanent password..."
    rustdesk --password "${RUSTDESK_PASSWORD}" 2>/dev/null || true
    info "RustDesk permanent password set"
  else
    warn "No RustDesk password specified. Use --password <pwd> to set one."
    warn "Without a password, you will need to approve each connection manually."
  fi

  # Enable RustDesk service
  if systemctl is-active --quiet rustdesk 2>/dev/null; then
    info "RustDesk service is already running"
  else
    systemctl enable rustdesk 2>/dev/null || true
    systemctl start rustdesk 2>/dev/null || true
    info "RustDesk service enabled and started"
  fi

  # Get RustDesk ID for user reference
  local rustdesk_id=""
  rustdesk_id="$(rustdesk --get-id 2>/dev/null || true)"
  if [[ -n "${rustdesk_id}" ]]; then
    info "Your RustDesk ID: ${rustdesk_id}"
  fi
}

install_rustdesk() {
  local raw_arch
  raw_arch="$(uname -m)"

  # Map to RustDesk release filename architecture names
  local arch
  case "${raw_arch}" in
    x86_64)  arch="x86_64" ;;
    aarch64) arch="aarch64" ;;
    armv7l)  arch="armhf" ;;
    *)
      # Try dpkg as fallback
      local dpkg_arch
      dpkg_arch="$(dpkg --print-architecture 2>/dev/null || true)"
      case "${dpkg_arch}" in
        amd64)  arch="x86_64" ;;
        arm64)  arch="aarch64" ;;
        armhf)  arch="armhf" ;;
        *)
          warn "Unsupported architecture: ${raw_arch} (${dpkg_arch})"
          return 1
          ;;
      esac
      ;;
  esac

  info "Detecting latest RustDesk version..."

  # Try to get latest version from GitHub API
  local latest_ver=""
  if command -v curl >/dev/null 2>&1; then
    latest_ver="$(curl -fsSL https://api.github.com/repos/rustdesk/rustdesk/releases/latest 2>/dev/null \
      | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' || true)"
  fi

  if [[ -z "${latest_ver}" ]]; then
    latest_ver="1.3.9"
    warn "Could not detect latest version, using ${latest_ver}"
  fi

  # Strip leading 'v' if present for download URL
  local ver_num="${latest_ver#v}"

  info "Installing RustDesk ${ver_num} (${arch})..."

  local deb_url="https://github.com/rustdesk/rustdesk/releases/download/${ver_num}/rustdesk-${ver_num}-${arch}.deb"
  local tmp_deb="/tmp/rustdesk-${ver_num}-${arch}.deb"

  if ! curl -fsSL -o "${tmp_deb}" "${deb_url}"; then
    warn "Failed to download RustDesk from ${deb_url}"
    warn "Please install RustDesk manually: https://rustdesk.com/download"
    return 1
  fi

  info "Installing deb package..."
  dpkg -i "${tmp_deb}" 2>/dev/null || true
  apt-get install -f -y -qq 2>/dev/null || true
  rm -f "${tmp_deb}"

  if command -v rustdesk >/dev/null 2>&1; then
    info "RustDesk ${ver_num} installed successfully"
  else
    warn "RustDesk installation may have failed, please check manually"
  fi
}

# ── main ────────────────────────────────────────────────────────────
main() {
  require_root
  parse_args "$@"
  detect_platform
  validate_args

  echo ""
  echo "============================================"
  echo "  Headless Display + RustDesk Setup"
  echo "============================================"
  echo ""

  # Platform-specific display setup
  if [[ "${PLATFORM}" == "rpi" ]]; then
    setup_rpi_headless
  else
    setup_ubuntu_headless
  fi

  # RustDesk configuration
  setup_rustdesk

  # Summary
  echo ""
  echo "============================================"
  echo "  Setup Complete!"
  echo "============================================"
  echo ""
  echo "  Platform:        ${PLATFORM}"
  if [[ "${PLATFORM}" == "rpi" ]]; then
    echo "  Display server:  ${DISPLAY_MODE}"
    echo "  Virtual display: HDMI-A-${HDMI_PORT} ${WIDTH}x${HEIGHT}@${REFRESH}"
  else
    echo "  Virtual display: ${WIDTH}x${HEIGHT}@${REFRESH} (dummy driver)"
  fi
  if [[ -n "${RUSTDESK_PASSWORD}" ]]; then
    echo "  RustDesk:        password set (unattended access enabled)"
  fi
  echo ""
  echo "  Reboot to apply:  sudo reboot"
  echo ""
}

main "$@"
