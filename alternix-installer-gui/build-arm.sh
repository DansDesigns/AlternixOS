#!/bin/bash
# ═══════════════════════════════════════════════════════════════
# build-arm.sh — Alternix SBC image builder (arm64)
#
# Board selector: Raspberry Pi, Compute Modules, Waveshare CM4 carriers,
# Orange Pi, Radxa; other families listed but guarded until verified.
# Board-specific firmware, DTBs and bootloader setup are required.
#
# Single-board computers do not boot ISOs. This builds a disk image
# that is written straight onto an SD card (or a CM4's eMMC). On first
# boot the root filesystem grows to fill the card.
#
# ARM64 Devuan/Alternix desktop image: kernel, XLibre, Qtile, Alacritty,
# and (by default) ARM-native builds of AlternixDE selected from
# the same project layout as build-iso.sh (local source or standard clone).
# First start creates the desktop user and recovery password; later boots
# use non-root autologin + startx on tty1. No factory passwords.
#
# Approach follows Debian's own Raspberry Pi images (raspi-team
# image-specs): Debian's standard arm64 kernel plus the raspi-firmware
# package, which generates config.txt and cmdline.txt. Everything comes
# from Devuan's repositories except XLibre, which comes from XLibre's
# Debian trixie arm64 repository because the Devuan one is amd64-only.
#
# Run as root on an x86 Debian/Devuan machine (including WSL2):
#     sudo bash build-arm.sh
#     sudo bash build-arm.sh --board cm4  # beside build-iso.sh
#     sudo WITH_ALTERNIXDE=0 bash build-arm.sh --board cm4  # Qtile-only
#     bash build-arm.sh --list-boards
#
# Host packages needed:
#     debootstrap qemu-user-static binfmt-support dosfstools
#     e2fsprogs fdisk xz-utils curl gnupg devuan-keyring
#
# Settings (environment variables, all optional):
#     DEVUAN_MIRROR   package mirror for the build
#     IMG_SIZE        image size before growth (default 8G full desktop, 3G minimal)
#     WITH_ALTERNIXDE 1 (default) native ARM compile from AlternixDE, 0 skip
#     ALTERNIX_SOURCE optional local AlternixDE checkout (not required)
#     ALTERNIXDE_REPO optional repository URL (same as build-iso.sh)
#     ALTERNIXOS_SOURCE optional local AlternixOS checkout (for system assets)
#     ALTERNIXOS_REPO optional AlternixOS repository URL
#     ROUNDED_CORNERS_SOURCE optional local rounded_corners checkout
#     FETCH_SOURCE optional local areofyl/fetch checkout
#     ROUNDED_CORNERS_REPO and FETCH_REPO override their upstream URLs
#     QTILE_VERSION  Qtile and Qtile-Extras version (default 0.37.1)
#     WITH_WAVESHARE_625 1 (default) set Waveshare 6.25-inch HDMI mode, 0 disable
#     WAVESHARE_HDMI_CONNECTOR primary DRM HDMI output (default HDMI-A-1)
#     On first boot: ~/.cache/Alternix/startx.log and qtile-session.log
#     IMG_LOCALE      default en_GB.UTF-8
#     IMG_KEYMAP      default gb
#     IMG_TIMEZONE    default Europe/London
#     WITH_XLIBRE     1 (default) or 0 for a console-only image (no Qtile)
#     COMPRESS        1 (default) writes .img.xz, 0 keeps the raw .img
# ═══════════════════════════════════════════════════════════════

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build-arm"
MNT="${BUILD_DIR}/rootfs"
LOG="${BUILD_DIR}/arm-build.log"
IMG=""

SUITE="excalibur"
DEVUAN_MIRROR="${DEVUAN_MIRROR:-http://deb.devuan.org/merged}"
DEVUAN_KEYRING="/usr/share/keyrings/devuan-archive-keyring.gpg"
WITH_ALTERNIXDE="${WITH_ALTERNIXDE:-1}"
WITH_XLIBRE="${WITH_XLIBRE:-1}"
IMG_SIZE="${IMG_SIZE:-$(if [[ "$WITH_ALTERNIXDE" == 1 ]]; then echo 8G; else echo 3G; fi)}"
ALTERNIX_SOURCE="${ALTERNIX_SOURCE:-}"
ALTERNIXDE_REPO="${ALTERNIXDE_REPO:-https://github.com/DansDesigns/AlternixDE}"
ALTERNIXOS_SOURCE="${ALTERNIXOS_SOURCE:-}"
ALTERNIXOS_REPO="${ALTERNIXOS_REPO:-https://github.com/DansDesigns/AlternixOS}"
ROUNDED_CORNERS_SOURCE="${ROUNDED_CORNERS_SOURCE:-}"
ROUNDED_CORNERS_REPO="${ROUNDED_CORNERS_REPO:-https://github.com/DansDesigns/rounded_corners}"
FETCH_SOURCE="${FETCH_SOURCE:-}"
FETCH_REPO="${FETCH_REPO:-https://github.com/areofyl/fetch}"
OS_SRC=""
ROUNDED_SRC=""
FETCH_SRC=""
BRAVE_INSTALLED=0
# Pin matching Qtile/Qtile-Extras versions; override deliberately if needed.
QTILE_VERSION="${QTILE_VERSION:-0.37.1}"
QTILE_SDIST_PATH=""
QTILE_EXTRAS_WHEEL_PATH=""
WITH_WAVESHARE_625="${WITH_WAVESHARE_625:-1}"
WAVESHARE_HDMI_CONNECTOR="${WAVESHARE_HDMI_CONNECTOR:-HDMI-A-1}"
WAVESHARE_EDID_NAME="waveshare-625-720x1560.bin"
WAVESHARE_EDID_FIRMWARE="edid/${WAVESHARE_EDID_NAME}"
# Raspberry Pi firmware profiles use the panel's own HDMI EDID; do not
# force the synthetic EDID preset on their VC4/KMS path. Non-Pi U-Boot
# profiles retain the generated EDID fallback because they do not use
# raspi-firmware's HDMI timing handoff.
WAVESHARE_PI_ARGS="video=${WAVESHARE_HDMI_CONNECTOR}:D consoleblank=0"
WAVESHARE_KMS_ARGS="drm.edid_firmware=${WAVESHARE_HDMI_CONNECTOR}:${WAVESHARE_EDID_FIRMWARE} video=${WAVESHARE_HDMI_CONNECTOR}:D consoleblank=0"
ALT_SRC=""
ALT_CHECKOUT=""
BOOT_SIZE_MIB=512
IMG_LOCALE="${IMG_LOCALE:-en_GB.UTF-8}"
IMG_KEYMAP="${IMG_KEYMAP:-gb}"
IMG_TIMEZONE="${IMG_TIMEZONE:-Europe/London}"
IMG_HOSTNAME="alternix-pi"
COMPRESS="${COMPRESS:-1}"

# Official Excalibur release signing key, full fingerprint published by Devuan.
# The host key is explicitly copied into the ARM64 root BEFORE apt update.
DEVUAN_EXCALIBUR_FPR="9F8D6C74DE661075FD171BE3B3982868D104092C"
DEVUAN_EXCALIBUR_HOST_KEY="/etc/apt/trusted.gpg.d/devuan-keyring-excalibur-archive.asc"
DEVUAN_ARM_KEY="/usr/share/keyrings/alternix-devuan-excalibur.asc"

BOARD_ID=""
BOARD_NAME=""
BOOT_SCHEME=""
UBOOT_VARIANT=""
UBOOT_PACKAGE=""
BOARD_DTB=""
FIRST_START_MIB=4


# XLibre's Debian repository. Its Devuan repository publishes amd64
# only; the Debian trixie arm64 build has the same version and its
# dependencies are all satisfied on Devuan excalibur.
XLIBRE_REPO="https://xlibre-deb.github.io/debian/"
XLIBRE_KEY="https://xlibre-deb.github.io/key.asc"

LOOP=""

_info() { echo "  · $*"; }
_ok()   { echo "  ✓ $*"; }
_warn() { echo "  ! $*"; }
_err()  { echo "  ✗ $*" >&2; }
_die()  { _err "$*"; exit 1; }
_step() { echo ""; echo "  ══  $*  ══"; echo ""; }


# Download pinned Python source distributions on the BUILD HOST, then install
# them offline inside the ARM64 chroot. The chroot may not be able to use the
# host's DNS resolver (especially under WSL/QEMU), even when host-side curl and
# APT downloads work. This also prevents pip from selecting an x86 wheel.
fetch_pypi_sdist() { # package version output_variable
    local package="$1" version="$2" output_variable="$3"
    local cache_dir="${BUILD_DIR}/pypi-sdists"
    local metadata="${cache_dir}/${package}-${version}.json"
    local filename url sha256 archive record
    mkdir -p "$cache_dir" || _die "Could not create PyPI source cache: $cache_dir"

    if [[ ! -s "$metadata" ]]; then
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 \
            "https://pypi.org/pypi/${package}/${version}/json" \
            -o "${metadata}.tmp" || {
                rm -f "${metadata}.tmp"
                _die "Could not retrieve ${package} ${version} metadata from PyPI on the build host. Check host DNS/network connectivity."
            }
        mv -f "${metadata}.tmp" "$metadata"
    fi

    record=$(python3 - "$metadata" <<'PYPI_SDIST_METADATA'
import json
import sys
from pathlib import Path

metadata = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
files = [item for item in metadata.get("urls", []) if item.get("packagetype") == "sdist"]
if not files:
    raise SystemExit("PyPI release has no source distribution")
item = files[0]
filename = item.get("filename", "")
url = item.get("url", "")
sha256 = item.get("digests", {}).get("sha256", "")
if not filename or not url.startswith("https://files.pythonhosted.org/") or len(sha256) != 64:
    raise SystemExit("PyPI source distribution metadata is incomplete or unexpected")
print(filename, url, sha256)
PYPI_SDIST_METADATA
    ) || _die "Could not parse the PyPI source distribution metadata for ${package} ${version}"
    read -r filename url sha256 <<< "$record"
    [[ -n "$filename" && -n "$url" && -n "$sha256" ]] ||
        _die "PyPI source distribution details are missing for ${package} ${version}"
    archive="${cache_dir}/${filename}"

    if [[ ! -s "$archive" ]] || ! printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check --status; then
        rm -f "$archive"
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 \
            "$url" -o "${archive}.tmp" || {
                rm -f "${archive}.tmp"
                _die "Could not download ${package} ${version} source distribution from PyPI"
            }
        printf '%s  %s\n' "$sha256" "${archive}.tmp" | sha256sum --check --status || {
            rm -f "${archive}.tmp"
            _die "SHA256 verification failed for ${package} ${version} source distribution"
        }
        mv -f "${archive}.tmp" "$archive"
    fi

    printf -v "$output_variable" '%s' "$archive"
    _ok "Cached verified ${package} ${version} source distribution on the build host."
}

# qtile-extras publishes a universal py3-none-any wheel. Prefer it to an sdist
# so the ARM chroot does not need to run a second packaging backend.
fetch_pypi_py3_wheel() { # package version output_variable
    local package="$1" version="$2" output_variable="$3"
    local cache_dir="${BUILD_DIR}/pypi-wheels"
    local metadata="${cache_dir}/${package}-${version}.json"
    local filename url sha256 archive record
    mkdir -p "$cache_dir" || _die "Could not create PyPI wheel cache: $cache_dir"

    if [[ ! -s "$metadata" ]]; then
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 \
            "https://pypi.org/pypi/${package}/${version}/json" \
            -o "${metadata}.tmp" || {
                rm -f "${metadata}.tmp"
                _die "Could not retrieve ${package} ${version} metadata from PyPI on the build host. Check host DNS/network connectivity."
            }
        mv -f "${metadata}.tmp" "$metadata"
    fi

    record=$(python3 - "$metadata" <<'PYPI_WHEEL_METADATA'
import json
import sys
from pathlib import Path

metadata = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
files = [item for item in metadata.get("urls", [])
         if item.get("packagetype") == "bdist_wheel"
         and item.get("filename", "").endswith("-py3-none-any.whl")]
if not files:
    raise SystemExit("PyPI release has no universal py3-none-any wheel")
item = files[0]
filename = item.get("filename", "")
url = item.get("url", "")
sha256 = item.get("digests", {}).get("sha256", "")
if not filename or not url.startswith("https://files.pythonhosted.org/") or len(sha256) != 64:
    raise SystemExit("PyPI wheel metadata is incomplete or unexpected")
print(filename, url, sha256)
PYPI_WHEEL_METADATA
    ) || _die "Could not parse the universal PyPI wheel metadata for ${package} ${version}"
    read -r filename url sha256 <<< "$record"
    [[ -n "$filename" && -n "$url" && -n "$sha256" ]] ||
        _die "PyPI universal wheel details are missing for ${package} ${version}"
    archive="${cache_dir}/${filename}"

    if [[ ! -s "$archive" ]] || ! printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check --status; then
        rm -f "$archive"
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 \
            "$url" -o "${archive}.tmp" || {
                rm -f "${archive}.tmp"
                _die "Could not download ${package} ${version} universal wheel from PyPI"
            }
        printf '%s  %s\n' "$sha256" "${archive}.tmp" | sha256sum --check --status || {
            rm -f "${archive}.tmp"
            _die "SHA256 verification failed for ${package} ${version} universal wheel"
        }
        mv -f "${archive}.tmp" "$archive"
    fi

    printf -v "$output_variable" '%s' "$archive"
    _ok "Cached verified ${package} ${version} universal wheel on the build host."
}

# Automatic hardware-aware audio provisioning is disabled for all SBCs
# for now. Keep the audio stack and manual diagnostic utility installed,
# but do not run image-time or first-boot provisioning on any SBC target.
board_requires_audio_provisioning() {
    return 1
}

# A full ARM desktop uses EXACTLY the source layout of build-iso.sh.
# The ISO builder clones a repository containing Alternix/apps, configs, etc.
# Prefer a nearby local checkout (including uncommitted changes); only fall
# back to the same upstream clone that build-iso.sh uses for live-preview.
# Never alter, reset, commit or push a developer's checkout.
_check_checkout() {  # directory containing either Alternix/ or apps/
    local base="$1"
    [[ -n "$base" && -d "$base" ]] || return 1
    if [[ -s "$base/Alternix/apps/osm-launcher.cpp" &&
          -s "$base/Alternix/configs/qtile/config.py" ]]; then
        ALT_SRC="$(cd "$base/Alternix" && pwd -P)"
        ALT_CHECKOUT="$(cd "$base" && pwd -P)"
        return 0
    fi
    if [[ -s "$base/apps/osm-launcher.cpp" &&
          -s "$base/configs/qtile/config.py" ]]; then
        ALT_SRC="$(cd "$base" && pwd -P)"
        ALT_CHECKOUT="$(cd "$base/.." && pwd -P)"
        return 0
    fi
    return 1
}

check_alternix_source() {
    [[ "$WITH_ALTERNIXDE" == 0 || "$WITH_ALTERNIXDE" == 1 ]] ||
        _die 'WITH_ALTERNIXDE must be 0 or 1'
    [[ "$WITH_XLIBRE" == 1 || "$WITH_XLIBRE" == 0 ]] ||
        _die 'WITH_XLIBRE must be 0 or 1'
    [[ "$WITH_ALTERNIXDE" == 1 ]] || return 0
    [[ "$WITH_XLIBRE" == 1 ]] || _die 'WITH_ALTERNIXDE=1 requires WITH_XLIBRE=1'
    local candidate required_dir rotation_app xlib_app
    for candidate in "$ALTERNIX_SOURCE" \
        "${SCRIPT_DIR}/AlternixDE" "${SCRIPT_DIR}/Alternix" \
        "${SCRIPT_DIR}/../AlternixDE" "${SCRIPT_DIR}/../Alternix" \
        "${SCRIPT_DIR}/build-arm/AlternixDE-source"; do
        if _check_checkout "$candidate"; then
            _ok "Using local AlternixDE source (not modifying it): $ALT_SRC"
            break
        fi
    done

    if [[ -z "$ALT_SRC" ]]; then
        local clone_dir="${BUILD_DIR}/AlternixDE-source"
        if [[ -e "$clone_dir" ]]; then
            _die "Source cache exists but is incomplete: $clone_dir (move it aside and rebuild)"
        fi
        command -v git >/dev/null 2>&1 || _die 'git is needed to clone AlternixDE, as with build-iso.sh'
        _step 'Retrieving AlternixDE (same repository as x86 ISO builder)'
        git clone --depth 1 "$ALTERNIXDE_REPO" "$clone_dir" ||
            _die "Could not clone ${ALTERNIXDE_REPO}. Use a local checkout beside build-iso.sh or ALTERNIX_SOURCE."
        _check_checkout "$clone_dir" ||
            _die "Source cloned but missing Alternix/apps or Alternix/configs: $clone_dir"
        _ok "Using checked-out AlternixDE: $ALT_SRC"
    fi
    # Required application sources mirror the current x86 Devuan installer.
    # Check them before creating a multi-gigabyte image or installing packages.
    local required_source
    for required_source in \
        apps/osm-launcher.cpp apps/osm-keyboard.cpp apps/osm-keyboard.h \
        apps/welcome.cpp apps/osm-lock.cpp apps/osm-running.cpp \
        apps/osm-notify.cpp apps/osm-status.cpp apps/osm-clock.cpp \
        apps/osm-paper.cpp apps/osm-styling.cpp apps/osm-files.cpp \
        apps/osm-viewer.cpp apps/osm-draw.cpp apps/osm-rocker.cpp \
        apps/osm-power.cpp apps/osm-powerd.cpp apps/osm-lockscreen.cpp \
        apps/osm-kernels.cpp apps/osm-settings/osm-settings.cpp \
        apps/osm-widgets/osm-widgets.cpp \
        apps/osm-widgets/osm-widgets-settings.cpp \
        apps/osm-paper-restore apps/osm-sudo \
        apps/alternix-auth.c apps/alternix-auth-setup.sh \
        configs/qtile/config.py scripts/alternix-audio-fix.sh \
        scripts/alternix-rotate-monitor.sh scripts/alternix-rotate-setup.sh \
        scripts/alternix-rotate-toggle.sh scripts/alternix-stylus-apply.sh \
        scripts/alternix-touchscroll.py scripts/alternix-waydroid-session \
        scripts/alternix-exe icons/welcome.png \
        themes/unified/Kvantum/AlternixDark/AlternixDark.svg \
        themes/unified/Kvantum/AlternixDark/AlternixDark.kvconfig \
        themes/unified/gtk-2.0/AlternixDark/gtkrc; do
        [[ -s "$ALT_SRC/$required_source" ]] || _die "Missing required AlternixDE source: $required_source"
    done
    bash -n "$ALT_SRC/scripts/alternix-audio-fix.sh" ||
        _die 'Alternix audio provisioning script failed bash syntax validation'
    for required_source in \
        apps/osm-settings/location.cpp apps/osm-settings/date-time.cpp \
        apps/osm-settings/display.cpp apps/osm-settings/wifi.cpp \
        apps/osm-settings/bluetooth.cpp apps/osm-settings/apps.cpp \
        apps/osm-settings/mobile.cpp apps/osm-settings/battery.cpp \
        apps/osm-settings/emulation.cpp apps/osm-settings/security.cpp \
        apps/osm-settings/ethernet.cpp apps/osm-settings/sound.cpp \
        apps/osm-settings/kernel.cpp apps/osm-settings/storage.cpp \
        apps/osm-settings/accounts.cpp apps/osm-settings/system.cpp \
        apps/osm-settings/ui.cpp apps/osm-settings/reticulum.cpp; do
        [[ -s "$ALT_SRC/$required_source" ]] || _die "Missing required AlternixDE Settings module: $required_source"
    done
    for required_source in \
        apps/osm-widgets/widgets/clock.cpp \
        apps/osm-widgets/widgets/calendar.cpp \
        apps/osm-widgets/widgets/moon-calendar.cpp \
        apps/osm-widgets/widgets/tzolkin.cpp; do
        [[ -s "$ALT_SRC/$required_source" ]] || _die "Missing required AlternixDE widget source: $required_source"
    done
    for required_dir in apps configs scripts icons sounds wallpapers themes; do
        [[ -d "$ALT_SRC/$required_dir" ]] || _die "Missing required AlternixDE resource directory: $required_dir"
    done
    [[ -s "$ALT_SRC/configs/.alacritty.toml" ]] ||
        _die 'Missing required AlternixDE terminal configuration: configs/.alacritty.toml'
    [[ -s "$ALT_SRC/apps/osm-launcher-lockclean" ]] ||
        _die 'Missing required AlternixDE helper: apps/osm-launcher-lockclean'
    for rotation_app in osm-running.cpp osm-status.cpp osm-notify.cpp; do
        [[ -s "$ALT_SRC/apps/$rotation_app" ]] ||
            _die "Missing rotation-aware AlternixDE source: $rotation_app"
        grep -Fq 'alternixActiveScreenGeometry' "$ALT_SRC/apps/$rotation_app" ||
            _die "Outdated/non-rotation-aware AlternixDE source: $rotation_app"
    done
    for xlib_app in osm-status.cpp osm-notify.cpp; do
        grep -Fq '#  undef Status' "$ALT_SRC/apps/$xlib_app" ||
            _die "Outdated Qt/Xlib header ordering in AlternixDE source: $xlib_app"
    done
    grep -Fq 'alternix-stylus-apply.sh' "$ALT_SRC/apps/osm-settings/display.cpp" ||
        _die 'Updated Display settings source with stylus controls is missing'
    grep -Fq -- '--clear' "$ALT_SRC/apps/osm-paper-restore" ||
        _die 'Outdated osm-paper-restore source: expected rotation-safe --clear support'
    grep -Fq 'Alternix wallpaper refresh after XRandR/Qtile reconfiguration' \
        "$ALT_SRC/configs/qtile/config.py" ||
        _die 'Qtile configuration is missing the rotation-safe wallpaper refresh hook'
    grep -Fq 'FAST_ROTATION_V2' "$ALT_SRC/scripts/alternix-rotate-monitor.sh" ||
        _die 'Outdated auto-rotation monitor; FAST_ROTATION_V2 is required'
    grep -Fq 'The active rotation follows the geometry' "$ALT_SRC/scripts/alternix-rotate-monitor.sh" ||
        _die 'Outdated auto-rotation geometry detection'
    grep -Fq '    restart)' "$ALT_SRC/scripts/alternix-rotate-toggle.sh" ||
        _die 'Outdated auto-rotation controller; restart action is required'
    for input_script in alternix-rotate-monitor.sh alternix-rotate-setup.sh \
        alternix-rotate-toggle.sh alternix-stylus-apply.sh \
        alternix-touchscroll.py alternix-waydroid-session alternix-exe; do
        [[ -s "$ALT_SRC/scripts/$input_script" ]] ||
            _die "Missing required Alternix input/helper script: $input_script"
        case "$input_script" in
            *.sh) bash -n "$ALT_SRC/scripts/$input_script" ||
                _die "Shell syntax error in Alternix helper: $input_script" ;;
            *.py) python3 -c 'import ast,pathlib,sys; ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))' \
                "$ALT_SRC/scripts/$input_script" ||
                _die "Python syntax error in Alternix helper: $input_script" ;;
        esac
    done
    # AlternixOS carries system-level assets separate from AlternixDE. Its
    # Starship prompt profile is architecture-independent; the seL4 installer
    # itself remains out of this SBC image (the repository documents ARM64 as
    # in progress and its seL4 build is a native installer-stage operation).
    local os_candidate os_cache="${BUILD_DIR}/AlternixOS-source"
    for os_candidate in "$ALTERNIXOS_SOURCE" \
        "${SCRIPT_DIR}/AlternixOS" "${SCRIPT_DIR}/../AlternixOS" "$os_cache"; do
        if [[ -s "$os_candidate/starship.toml" && -s "$os_candidate/version" ]]; then
            OS_SRC="$(cd "$os_candidate" && pwd -P)"
            break
        fi
    done
    if [[ -z "$OS_SRC" ]] && command -v git >/dev/null 2>&1; then
        if [[ ! -e "$os_cache" ]]; then
            if git clone --depth 1 "$ALTERNIXOS_REPO" "$os_cache"; then
                OS_SRC="$os_cache"
            else
                rm -rf "$os_cache"
                _die "Could not retrieve required AlternixOS version/system assets: $ALTERNIXOS_REPO"
            fi
        else
            _die "AlternixOS source cache is incomplete (starship.toml/version missing): $os_cache"
        fi
    fi
    [[ -n "$OS_SRC" ]] || _die 'AlternixOS system assets/version were not resolved'
    [[ -s "$OS_SRC/version" ]] || _die 'AlternixOS version file is empty'
    [[ $(stat -c %s "$OS_SRC/version") -le 512 ]] || _die 'AlternixOS version file is unexpectedly large'
    grep -q '[^[:space:]]' "$OS_SRC/version" || _die 'AlternixOS version file contains no version text'
    ! grep -Eqi '<(!doctype|html|head|body)' "$OS_SRC/version" ||
        _die 'AlternixOS version file contains an HTML error response'
    _ok "Using AlternixOS system assets: $OS_SRC"

    local app_candidate rounded_cache fetch_cache
    rounded_cache="${BUILD_DIR}/rounded-corners-source"
    for app_candidate in "$ROUNDED_CORNERS_SOURCE" \
        "${SCRIPT_DIR}/rounded_corners" "${SCRIPT_DIR}/../rounded_corners" "$rounded_cache"; do
        if [[ -s "$app_candidate/install_corners.sh" && -s "$app_candidate/rounded_corners.py" ]]; then
            ROUNDED_SRC="$(cd "$app_candidate" && pwd -P)"
            break
        fi
    done
    if [[ -z "$ROUNDED_SRC" ]]; then
        [[ ! -e "$rounded_cache" ]] ||
            _die "Rounded Corners source cache is incomplete: $rounded_cache"
        if ! git clone --depth 1 "$ROUNDED_CORNERS_REPO" "$rounded_cache"; then
            rm -rf "$rounded_cache"
            _die "Could not retrieve required Rounded Corners source: $ROUNDED_CORNERS_REPO"
        fi
        ROUNDED_SRC="$rounded_cache"
    fi
    bash -n "$ROUNDED_SRC/install_corners.sh" ||
        _die 'Rounded Corners install_corners.sh failed shell syntax validation'
    python3 -c 'import ast,pathlib,sys; ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))' \
        "$ROUNDED_SRC/rounded_corners.py" ||
        _die 'Rounded Corners Python source failed syntax validation'

    fetch_cache="${BUILD_DIR}/fetch-source"
    for app_candidate in "$FETCH_SOURCE" \
        "${SCRIPT_DIR}/fetch" "${SCRIPT_DIR}/../fetch" "$fetch_cache"; do
        if [[ -s "$app_candidate/Makefile" ]]; then
            FETCH_SRC="$(cd "$app_candidate" && pwd -P)"
            break
        fi
    done
    if [[ -z "$FETCH_SRC" ]]; then
        [[ ! -e "$fetch_cache" ]] ||
            _die "fetch source cache is incomplete: $fetch_cache"
        if ! git clone --depth 1 "$FETCH_REPO" "$fetch_cache"; then
            rm -rf "$fetch_cache"
            _die "Could not retrieve required fetch source: $FETCH_REPO"
        fi
        FETCH_SRC="$fetch_cache"
    fi
    [[ -s "$FETCH_SRC/Makefile" ]] ||
        _die 'fetch repository does not contain its Makefile'

    # The first-start credentials belong to the installed user's hardware.
    # Never run the x86 installer in the build root: its user enrolment,
    # x86-only packages and hardware probes cannot safely execute under QEMU.
}

# ── Run a command inside the arm64 root ───────────────────────────
# A clean environment, so the host's locale and variables do not leak
# into an emulated system that has neither.
_chroot() {
    chroot "$MNT" /usr/bin/env -i \
        HOME=/root TERM="${TERM:-xterm}" LC_ALL=C \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin \
        DEBIAN_FRONTEND=noninteractive \
        "$@"
}

_apt() {
    _chroot apt-get -y --no-install-recommends \
        -o Dpkg::Options::=--force-confold "$@" \
        || _die "apt-get $* failed (see ${LOG})"
}

# ── Cleanup: always unmount and release the loop device ───────────
# Runs on every exit, including failures, so a broken build never
# leaves the image mounted or a loop device attached.
_unmount_all() {
    local m
    for m in dev/pts dev sys proc boot/firmware; do
        mountpoint -q "${MNT}/${m}" 2>/dev/null && umount -l "${MNT}/${m}" 2>/dev/null
    done
    mountpoint -q "$MNT" 2>/dev/null && umount -l "$MNT" 2>/dev/null
}

_detach() {
    if [[ -n "$LOOP" ]]; then
        losetup -d "$LOOP" 2>/dev/null
        LOOP=""
    fi
}

_cleanup() {
    _unmount_all
    _detach
}

# ═══════════════════════════════════════════════════════════════
# SBC selection (only board profiles with verified bootloader source
# paths proceed to the image build). Never pretend an unknown board can
# boot from a generic ARM64 filesystem alone.
# ═══════════════════════════════════════════════════════════════
board_catalogue() {
    cat <<'EOF'
  Raspberry Pi (model order)
  1  rpi3              Raspberry Pi 3B+/3B/3A+/Zero 2 W     [Pi firmware]
  2  rpi4              Raspberry Pi 4B/400                  [Pi firmware]
  3  rpi5              Raspberry Pi 5                       [NOT READY: newer firmware]
  4  cm1               Raspberry Pi Compute Module 1        [UNSUPPORTED: ARMv6]
  5  cm3               Raspberry Pi Compute Module 3        [Pi firmware]
  6  cm3plus           Raspberry Pi Compute Module 3+       [Pi firmware]
  7  cm4               Raspberry Pi Compute Module 4        [Pi firmware]
  8  cm4s              Raspberry Pi Compute Module 4S       [Pi firmware]
  9  cm5               Raspberry Pi Compute Module 5        [NOT READY: newer firmware]

  Other SBCs (by manufacturer)
 10  bpi-other         Banana Pi (any model)                [NEEDS board profile]
 11  opi-one-plus      Orange Pi One Plus (H6)              [U-Boot / Allwinner]
 12  opi-zero-plus2    Orange Pi Zero Plus 2 (H5)           [U-Boot / Allwinner]
 13  opi-other         Other Orange Pi                      [NEEDS board profile]
 14  radxa-rock-pi4    Radxa ROCK Pi 4A (RK3399)            [U-Boot / Rockchip]
 15  radxa-rock-4se    Radxa ROCK 4 SE (RK3399)             [U-Boot / Rockchip]
 16  radxa-other       Other Radxa / ROCK boards            [NEEDS board profile]
 17  waveshare-cm4     Generic Waveshare CM4 carrier        [Pi firmware]*
 18  waveshare-other   Other Waveshare SBC/carrier          [NEEDS board profile]
 19  other             New / other ARM64 SBC                [NEEDS board profile]
 20  waveshare-cm4-nano-b  Waveshare CM4-NANO-B carrier       [Pi firmware; prototype only]

 * Waveshare carrier-specific peripherals may need overlays/drivers.
   This uses the standard CM4 boot path, NOT an unverified carrier DTB.
EOF
}

select_board() {
    local choice="${BOARD:-}"
    while (( $# )); do
        case "$1" in
            --board) [[ $# -ge 2 ]] || _die "--board requires a board ID"; choice="$2"; shift 2 ;;
            --list-boards) board_catalogue; exit 0 ;;
            -h|--help)
                echo "Usage: sudo bash build-arm.sh [--board BOARD_ID] [--list-boards]"
                board_catalogue; exit 0 ;;
            *) _die "Unknown argument: $1" ;;
        esac
    done
    if [[ -z "$choice" ]]; then
        [[ -t 0 ]] || _die "Non-interactive build: specify --board cm4 (or list with --list-boards)"
        _step "Choose target SBC"
        board_catalogue
        read -rp 'Board number or ID: ' choice || _die "No board selected"
    fi
    case "$choice" in
        1|rpi3) BOARD_ID=rpi3; BOARD_NAME="Raspberry Pi 3 family"; BOOT_SCHEME=pi ;;
        2|rpi4) BOARD_ID=rpi4; BOARD_NAME="Raspberry Pi 4 family"; BOOT_SCHEME=pi ;;
        3|rpi5|9|cm5)
            _die "Pi 5 / CM5 requires BCM2712-capable firmware and a validated boot path. Debian Trixie raspi-firmware is not advertised for this family; refusing to create a misleading image." ;;
        4|cm1) _die "CM1 is ARMv6 and cannot run an arm64 image. Requires a separate ARMv6-compatible armel build." ;;
        5|cm3) BOARD_ID=cm3; BOARD_NAME="Compute Module 3"; BOOT_SCHEME=pi ;;
        6|cm3plus) BOARD_ID=cm3plus; BOARD_NAME="Compute Module 3+"; BOOT_SCHEME=pi ;;
        7|cm4) BOARD_ID=cm4; BOARD_NAME="Compute Module 4"; BOOT_SCHEME=pi ;;
        8|cm4s) BOARD_ID=cm4s; BOARD_NAME="Compute Module 4S"; BOOT_SCHEME=pi ;;
        11|opi-one-plus)
            BOARD_ID=opi-one-plus; BOARD_NAME="Orange Pi One Plus"; BOOT_SCHEME=sunxi
            UBOOT_VARIANT=orangepi_one_plus; UBOOT_PACKAGE=u-boot-sunxi
            BOARD_DTB=sun50i-h6-orangepi-one-plus.dtb ;;
        12|opi-zero-plus2)
            BOARD_ID=opi-zero-plus2; BOARD_NAME="Orange Pi Zero Plus 2"; BOOT_SCHEME=sunxi
            UBOOT_VARIANT=orangepi_zero_plus2; UBOOT_PACKAGE=u-boot-sunxi
            BOARD_DTB=sun50i-h5-orangepi-zero-plus2.dtb ;;
        14|radxa-rock-pi4)
            BOARD_ID=radxa-rock-pi4; BOARD_NAME="Radxa ROCK Pi 4A"; BOOT_SCHEME=rockchip
            UBOOT_VARIANT=rock-pi-4-rk3399; UBOOT_PACKAGE=u-boot-rockchip
            BOARD_DTB=rk3399-rock-pi-4a.dtb ;;
        15|radxa-rock-4se)
            BOARD_ID=radxa-rock-4se; BOARD_NAME="Radxa ROCK 4 SE"; BOOT_SCHEME=rockchip
            UBOOT_VARIANT=rock-4se-rk3399; UBOOT_PACKAGE=u-boot-rockchip
            BOARD_DTB=rk3399-rock-4se.dtb ;;
        17|waveshare-cm4) BOARD_ID=waveshare-cm4; BOARD_NAME="Generic Waveshare CM4 carrier"; BOOT_SCHEME=pi ;;
        20|waveshare-cm4-nano-b)
            BOARD_ID=waveshare-cm4-nano-b
            BOARD_NAME="Waveshare CM4-NANO-B (prototype carrier)"
            BOOT_SCHEME=pi ;;
        10|bpi-other|13|opi-other|16|radxa-other|18|waveshare-other|19|other)
            _die "This model needs an exact SoC, bootloader layout, DTB and kernel profile. No reliable generic image is possible yet. See supported board IDs with --list-boards." ;;
        *) _die "Unknown board '$choice'. Use --list-boards for valid IDs." ;;
    esac
    if [[ "$BOOT_SCHEME" != pi ]]; then FIRST_START_MIB=32; fi
    IMG="${SCRIPT_DIR}/alternix-${BOARD_ID}-arm64.img"
    _ok "Target: ${BOARD_NAME} (${BOARD_ID}); boot method: ${BOOT_SCHEME}"
    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        _info "Waveshare 6.25-inch HDMI touchscreen: 720x1560, DRM output ${WAVESHARE_HDMI_CONNECTOR}"
    fi
}

# Keep all CM4 carrier profiles on the same boot/DTB/KMS path, while allowing
# carrier-specific USB setup to remain isolated. The Nano Base Board B is a
# prototype carrier and must not inherit the GPi/generic-IO-board OTG setting.
is_cm4_family_board() {
    case "${BOARD_ID:-}" in
        cm4|cm4s|waveshare-cm4|waveshare-cm4-nano-b) return 0 ;;
        *) return 1 ;;
    esac
}

is_waveshare_cm4_nano_b() {
    [[ "${BOARD_ID:-}" == waveshare-cm4-nano-b ]]
}

# The physical power-button integration is deliberately limited to full CM4
# desktop images. The Nano Base Board B's onboard KEY is GPIO21; production
# CM4 carriers use the planned GPIO3 button. All profiles remain here in this
# builder rather than creating a separate CM4 hardware-config directory.
is_cm4_power_button_enabled() {
    is_cm4_family_board &&
        [[ "${WITH_ALTERNIXDE:-0}" == 1 && "${WITH_XLIBRE:-0}" == 1 ]]
}

cm4_power_button_gpio() {
    if is_waveshare_cm4_nano_b; then
        printf '21'
    else
        printf '3'
    fi
}

# Convert an already-installed host key into a safely scoped APT key for
# the chroot. GPG is used only to inspect; apt itself verifies releases.
verify_host_excalibur_key() {
    [[ -s "$DEVUAN_EXCALIBUR_HOST_KEY" ]] ||
        _die "Missing Excalibur archive key: ${DEVUAN_EXCALIBUR_HOST_KEY}. Upgrade/reinstall host devuan-keyring."
    command -v gpg >/dev/null || _die "Host 'gpg' is missing: install gnupg."
    gpg --batch --with-colons --show-keys "$DEVUAN_EXCALIBUR_HOST_KEY" 2>/dev/null | \
        awk -F: -v f="$DEVUAN_EXCALIBUR_FPR" '$1=="fpr" && $10==f {ok=1} END {exit !ok}' ||
        _die "Host Devuan Excalibur key has the wrong fingerprint. Do not bypass APT signature checks."
    _ok "Verified Excalibur signing key ${DEVUAN_EXCALIBUR_FPR}"
}

install_devuan_apt_key() {
    install -D -m 0644 "$DEVUAN_EXCALIBUR_HOST_KEY" "${MNT}${DEVUAN_ARM_KEY}" ||
        _die "Could not copy Devuan Excalibur key into ARM64 root filesystem"
    [[ -s "${MNT}${DEVUAN_ARM_KEY}" ]] || _die "Devuan key not present in ARM64 root"
}

# ═══════════════════════════════════════════════════════════════
# Host checks
# ═══════════════════════════════════════════════════════════════
check_host() {
    _step "Checking build host"
    [[ "$(id -u)" -eq 0 ]] || _die "Run as root: sudo bash build-arm.sh"

    local c missing=()
    for c in debootstrap sfdisk losetup mkfs.vfat mkfs.ext4 chroot curl gpg dd stat git tar python3 dpkg-deb; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    [[ "$COMPRESS" == "1" ]] && ! command -v xz >/dev/null 2>&1 && missing+=("xz")
    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        command -v python3 >/dev/null 2>&1 || missing+=("python3")
        [[ "$WAVESHARE_HDMI_CONNECTOR" =~ ^HDMI-A-[1-9][0-9]*$ ]] || \
            _die 'WAVESHARE_HDMI_CONNECTOR must be a DRM connector such as HDMI-A-1 or HDMI-A-2'
    elif [[ "$WITH_WAVESHARE_625" != 0 ]]; then
        _die 'WITH_WAVESHARE_625 must be 0 or 1'
    fi
    [[ ${#missing[@]} -eq 0 ]] || _die "Missing host tools: ${missing[*]}"

    if [[ ! -f "$DEVUAN_KEYRING" ]]; then
        DEVUAN_KEYRING=$(dpkg -L devuan-keyring 2>/dev/null | grep '\.gpg$' | head -1)
        [[ -f "$DEVUAN_KEYRING" ]] || _die "Devuan keyring not found. Install devuan-keyring."
    fi
    _ok "Bootstrap keyring: ${DEVUAN_KEYRING}"
    verify_host_excalibur_key

    # ARM EMULATION
    # The image is built on an x86 machine, so every program run inside
    # it during the build is executed through QEMU. The kernel needs a
    # binfmt_misc entry telling it to hand aarch64 binaries to QEMU.
    QEMU_BIN=$(command -v qemu-aarch64-static 2>/dev/null)
    [[ -n "$QEMU_BIN" ]] || _die "qemu-aarch64-static not found. Install qemu-user-static and binfmt-support."

    if [[ ! -d /proc/sys/fs/binfmt_misc ]] || ! mountpoint -q /proc/sys/fs/binfmt_misc; then
        mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null
    fi
    if ! grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; then
        command -v update-binfmts >/dev/null 2>&1 && \
            update-binfmts --enable qemu-aarch64 >/dev/null 2>&1
    fi
    grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null || \
        _die "aarch64 emulation is not registered with the kernel. Install binfmt-support, then: update-binfmts --enable qemu-aarch64"
    _ok "ARM64 emulation: ${QEMU_BIN}"
    _ok "Build mirror: ${DEVUAN_MIRROR}"
}

# ═══════════════════════════════════════════════════════════════
# Image file, partitions, filesystems
# ═══════════════════════════════════════════════════════════════

# MBR, not GPT: the Pi 3B+'s boot ROM only understands MBR. The boot
# partition is FAT32 (type c) for Pi firmware and generic U-Boot.
# Pi partition starts at 4 MiB; U-Boot targets start at 32 MiB so their
# early raw bootloaders cannot overwrite the FAT filesystem.
# Labels RASPIFIRM / RASPIROOT match Debian's Raspberry Pi images, and
# the kernel command line finds root by label rather than device name.
partition_image() {   # $1 image path
    local first=$(( FIRST_START_MIB * 2048 ))
    local boot_sectors=$(( BOOT_SIZE_MIB * 2048 ))
    sfdisk --quiet "$1" <<EOF || _die "Partitioning failed"
label: dos
unit: sectors
start=${first}, size=${boot_sectors}, type=c, bootable
start=$(( first + boot_sectors )), type=83
EOF
}

# PARTITION NODES — KEEP THE partx FALLBACK
# losetup -P asks the kernel to scan the partition table, but on kernels
# where the loop driver has max_part=0 the scan does not happen and
# ${LOOP}p1 never appears. partx -a adds the partitions explicitly and
# works either way.
attach_image() {      # $1 image path; sets LOOP
    LOOP=$(losetup -fP --show "$1") || _die "Could not attach loop device"
    local i
    for i in 1 2 3 4 5 6; do
        [[ -b "${LOOP}p1" && -b "${LOOP}p2" ]] && return 0
        sleep 0.5
    done
    partx -a "$LOOP" 2>/dev/null
    for i in 1 2 3 4 5 6; do
        [[ -b "${LOOP}p1" && -b "${LOOP}p2" ]] && return 0
        sleep 0.5
    done
    _die "Partitions on ${LOOP} did not appear, even after partx"
}

format_image() {
    mkfs.vfat -F 32 -n RASPIFIRM "${LOOP}p1" >/dev/null || _die "mkfs.vfat failed"
    mkfs.ext4 -q -F -L RASPIROOT "${LOOP}p2"            || _die "mkfs.ext4 failed"
}

create_image() {
    _step "Creating image (${IMG_SIZE})"
    rm -f "$IMG" "${IMG}.xz"
    truncate -s "$IMG_SIZE" "$IMG" || _die "Could not create ${IMG}"
    partition_image "$IMG"
    attach_image "$IMG"
    format_image
    mkdir -p "$MNT"
    mount "${LOOP}p2" "$MNT" || _die "Could not mount root partition"
    _ok "Image ${IMG} on ${LOOP}; boot start ${FIRST_START_MIB} MiB"
}

# ═══════════════════════════════════════════════════════════════
# Base system
# ═══════════════════════════════════════════════════════════════
bootstrap_base() {
    _step "Bootstrapping Devuan ${SUITE} arm64 (slow: runs under emulation)"
    # --keyring above verifies downloads on the HOST, but it does not
    # install that keyring into the ARM64 rootfs. Include devuan-keyring
    # explicitly so apt inside the chroot can verify Excalibur's signed
    # repositories (including signing key B3982868D104092C).
    debootstrap --arch=arm64 --foreign --variant=minbase \
        --include=ca-certificates,devuan-keyring \
        --keyring="$DEVUAN_KEYRING" "$SUITE" "$MNT" "$DEVUAN_MIRROR" \
        || _die "debootstrap first stage failed"

    # Present inside the root in case the kernel's binfmt entry does not
    # carry the fix-binary flag. Removed again at the end of the build.
    cp "$QEMU_BIN" "${MNT}/usr/bin/" || _die "Could not copy QEMU into the root"

    local out
    if ! out=$(chroot "$MNT" /debootstrap/debootstrap --second-stage 2>&1); then
        echo "$out" | tail -20
        echo "$out" | grep -qi "exec format error" && \
            _die "ARM binaries cannot run: aarch64 emulation is not working."
        _die "debootstrap second stage failed"
    fi
    # Fail here with a useful message rather than at the later apt update.
    # Devuan's signing keys must be installed INSIDE the ARM64 filesystem.
    if ! chroot "$MNT" dpkg-query -W -f='${Status}' devuan-keyring 2>/dev/null \
        | grep -qx 'install ok installed'; then
        _die "devuan-keyring was not installed in the ARM64 rootfs; cannot securely run apt update"
    fi
    install_devuan_apt_key
    _ok "Base system installed; verified Devuan key copied into ARM64 APT keyring."

    local fs
    for fs in proc sys dev dev/pts; do
        mkdir -p "${MNT}/${fs}"
        mount --bind "/${fs}" "${MNT}/${fs}" || _die "Could not bind /${fs}"
    done
    cp -L /etc/resolv.conf "${MNT}/etc/resolv.conf"

    mkdir -p "${MNT}/boot/firmware"
    mount "${LOOP}p1" "${MNT}/boot/firmware" || _die "Could not mount boot partition"
}

configure_apt() {
    _step "Configuring package sources"
    cat > "${MNT}/etc/apt/sources.list" <<EOF
deb [signed-by=${DEVUAN_ARM_KEY}] ${DEVUAN_MIRROR} ${SUITE} main contrib non-free non-free-firmware
deb [signed-by=${DEVUAN_ARM_KEY}] ${DEVUAN_MIRROR} ${SUITE}-security main contrib non-free non-free-firmware
deb [signed-by=${DEVUAN_ARM_KEY}] ${DEVUAN_MIRROR} ${SUITE}-updates main contrib non-free non-free-firmware
EOF

    # Same pins as the x86 ISO: no systemd, GNU coreutils only.
    mkdir -p "${MNT}/etc/apt/preferences.d"
    cat > "${MNT}/etc/apt/preferences.d/no-systemd" <<'EOF'
Package: systemd systemd-sysv systemd-shim live-config live-config-systemd
Pin: release *
Pin-Priority: -1
EOF
    cat > "${MNT}/etc/apt/preferences.d/no-rust-coreutils" <<'EOF'
Package: rust-coreutils rust-coreutils-* uutils-coreutils coreutils-from-uutils
Pin: release *
Pin-Priority: -1

Package: coreutils
Pin: release *
Pin-Priority: 1001
EOF

    # Build-time speed-ups. Every dpkg operation is emulated, so the
    # per-file fsync that dpkg normally does is especially costly.
    # Removed at the end so the finished system has dpkg's defaults.
    echo 'force-unsafe-io' > "${MNT}/etc/dpkg/dpkg.cfg.d/99-alternix-build"
    cat > "${MNT}/etc/apt/apt.conf.d/99-alternix-build" <<'EOF'
Acquire::Languages "none";
# The build environment may not have working IPv6 routing. Devuan's merged
# indexes can resolve package archives to deb.debian.org IPv6 addresses;
# force IPv4 for all APT operations performed while constructing the image.
Acquire::ForceIPv4 "true";
Acquire::http::Timeout "30";
Acquire::Retries "3";
APT::Install-Recommends "false";
EOF

    # Never start services inside the build root.
    printf '#!/bin/sh\nexit 101\n' > "${MNT}/usr/sbin/policy-rc.d"
    chmod 755 "${MNT}/usr/sbin/policy-rc.d"

    _apt update
    _ok "Package sources configured."
}

# ═══════════════════════════════════════════════════════════════
# Raspberry Pi kernel and firmware
# ═══════════════════════════════════════════════════════════════

# Written before raspi-firmware is installed, so its hook reads it the
# first time it generates config.txt.
#
# CM4 BOOT FIX — DO NOT REMOVE
# Keep CM4 board profiles grouped for the standard CM4 DTB/boot path.
# USB controller setup is carrier-specific: generic/GPi CM4 uses otg_mode=1,
# while Waveshare CM4-NANO-B uses dtoverlay=dwc2,dr_mode=host.
# Waveshare 6.25-inch, 720x1560 portrait HDMI touchscreen (Waveshare wiki).
# The following firmware timing parameters are the panel vendor's exact mode.
# Append them to raspi-firmware-custom before package installation so the
# first generated config.txt already contains the Waveshare mode. A later
# boot-partition check also repairs omissions as a defensive fallback.
write_waveshare_pi_timings() {  # append to a Raspberry Pi config fragment
    [[ "$WITH_WAVESHARE_625" == 1 ]] || return 0
    cat >> "$1" <<'WAVESHARE_PI_TIMINGS'
# Waveshare 6.25-inch 720x1560 LCD (HDMI; USB cable supplies touch input)
[all]
hdmi_group=2
hdmi_mode=87
hdmi_force_hotplug=1
hdmi_blanking=0
max_framebuffer_width=720
max_framebuffer_height=1560
hdmi_timings=720 0 22 10 78 1560 0 13 3 13 0 0 0 57 0 75000000 0
WAVESHARE_PI_TIMINGS
}

# Create a standard 128-byte EDID with ONE preferred detailed timing that
# matches the exact Waveshare 75 MHz timing. This fallback is for non-Pi
# Orange Pi/Radxa U-Boot profiles. Raspberry Pi VC4/KMS must read the actual
# panel EDID over HDMI instead of forcing this synthetic preset.
# EDID is embedded in initramfs for early KMS and retained across kernel updates.
install_waveshare_edid() {  # root filesystem directory
    [[ "$WITH_WAVESHARE_625" == 1 ]] || return 0
    local root="$1" out="${1}/lib/firmware/edid/${WAVESHARE_EDID_NAME}"
    mkdir -p "${root}/lib/firmware/edid" "${root}/etc/initramfs-tools/hooks"
    python3 - "$out" <<'WAVESHARE_GENERATE_EDID'
import pathlib, struct, sys

out = pathlib.Path(sys.argv[1])
# Waveshare hdmi_timings: 720 0 22 10 78 1560 0 13 3 13 0 0 0 57 0 75000000 0
hactive, hfp, hsw, hbp = 720, 22, 10, 78
vactive, vfp, vsw, vbp = 1560, 13, 3, 13
hblank, vblank = hfp + hsw + hbp, vfp + vsw + vbp
clock10khz = 75000000 // 10000

def descriptor(kind, data):
    return bytes((0, 0, 0, kind, 0)) + data.ljust(13, b' ')[:13]

dtd = bytearray(18)
dtd[0:2] = struct.pack('<H', clock10khz)
dtd[2] = hactive & 255
dtd[3] = hblank & 255
dtd[4] = ((hactive >> 8) << 4) | (hblank >> 8)
dtd[5] = vactive & 255
dtd[6] = vblank & 255
dtd[7] = ((vactive >> 8) << 4) | (vblank >> 8)
dtd[8] = hfp & 255
dtd[9] = hsw & 255
dtd[10] = ((vfp & 15) << 4) | (vsw & 15)
dtd[11] = ((hfp >> 8) << 6) | ((hsw >> 8) << 4) | ((vfp >> 4) << 2) | (vsw >> 4)
# Physical illuminated area from the saved Waveshare manual: 66.6 x 144.18 mm.
dtd[12:15] = bytes((67, 144, 0))
dtd[15:17] = bytes((0, 0))
dtd[17] = 0x10  # Progressive, separate sync, negative HSync and VSync (both config.txt polarity flags are 0)

edid = bytearray(128)
edid[:8] = bytes.fromhex('00 ff ff ff ff ff ff 00')
# ALT marks this as a generated Alternix preset, NOT measured monitor EDID.
manufacturer = (1 << 10) | (12 << 5) | 20  # ALT
edid[8:10] = manufacturer.to_bytes(2, 'big')
edid[10:12] = (0x0625).to_bytes(2, 'little')
edid[12:16] = (1).to_bytes(4, 'little')
# Identify the generated sink as a digital HDMI-A display (EDID 1.4).
edid[16:25] = bytes((1, 36, 1, 4, 0x82, 7, 14, 120, 0x0a))
# Standard D65 / Rec.709 fallback chromaticities. These are conventional
# colourimetry values, NOT measured/calibrated primaries for this LCD panel.
# Coordinates are rounded to 10-bit EDID precision; the final two bytes pack
# each coordinate's low two bits (EDID byte order is MSBs first, then LSBs).
edid[25:35] = bytes.fromhex('a3 54 4c 99 26 0f 50 54 ee 91')
edid[35:38] = bytes(3)  # no established timings
edid[38:54] = b'\x01\x01' * 8  # unused standard timings
edid[54:72] = dtd
# EDID text descriptors allow 12 printable characters plus the LF terminator.
edid[72:90] = descriptor(0xfc, b'Waveshare\n')
# Range covers the precise 56.87 Hz / 90.36 kHz custom preferred mode.
edid[90:108] = descriptor(0xfd, bytes((55, 60, 85, 95, 9, 0, 0, 0, 0, 0, 0, 0, 0)))
edid[108:126] = descriptor(0xff, b'ALT-WS-0625\n')
edid[126] = 0  # no extensions
edid[127] = (-sum(edid[:127])) & 255
assert sum(edid) % 256 == 0
assert len(edid) == 128
assert edid[25:35] == bytes.fromhex('a3 54 4c 99 26 0f 50 54 ee 91')
assert edid[54 + 17] == 0x10
out.write_bytes(edid)
print('  Waveshare KMS EDID: 720x1560, 75.00 MHz, %.3f Hz' %
      (75000000 / ((hactive + hblank) * (vactive + vblank))))
WAVESHARE_GENERATE_EDID
    [[ -s "$out" ]] || _die 'Could not generate Waveshare HDMI EDID'

    # Ordinary initramfs-tools hook, installed in the OS itself so the EDID
    # remains inside every initramfs produced by future kernel updates.
    cat > "${root}/etc/initramfs-tools/hooks/alternix-waveshare-edid" <<'WAVESHARE_INITRD_HOOK'
#!/bin/sh
set -eu
case "${1:-}" in prereqs) exit 0 ;; esac
mkdir -p "${DESTDIR}/lib/firmware/edid"
cp -p /lib/firmware/edid/waveshare-625-720x1560.bin "${DESTDIR}/lib/firmware/edid/"
WAVESHARE_INITRD_HOOK
    chmod 0755 "${root}/etc/initramfs-tools/hooks/alternix-waveshare-edid"
}

# raspi-firmware regenerates cmdline.txt on kernel updates, using this file.
# Keep *all* kernel parameters on one line, and preserve the generator's
# normal root=LABEL=... and console arguments. Raspberry Pi boards must read
# the panel's real HDMI EDID; do not put drm.edid_firmware= in this file.
configure_waveshare_pi_cmdline() {
    [[ "$WITH_WAVESHARE_625" == 1 ]] || return 0
    local root="$1" extra="${1}/etc/default/raspi-extra-cmdline" existing=""
    [[ ! -s "$extra" ]] || existing="$(tr '\n' ' ' < "$extra")"

    # Remove stale overrides first, regardless of board profile. This keeps
    # old build fragments from silently reintroducing the synthetic EDID.
    existing="$(printf '%s\n' "$existing" | sed -E \
        -e 's/(^|[[:space:]])drm\.edid_firmware=[^[:space:]]+//g' \
        -e 's/(^|[[:space:]])video=HDMI-A-[^[:space:]]+//g' \
        -e 's/(^|[[:space:]])consoleblank=[^[:space:]]+//g')"

    case "$BOARD_ID" in
        rpi3|cm3|cm3plus)
            # The firmware timing block remains in config.txt. KMS reads the
            # display's own EDID and the DRM debug flag records mode selection.
            existing="$(printf '%s\n' "$existing" | sed -E \
                -e 's/(^|[[:space:]])drm\.debug=[^[:space:]]+//g')"
            printf '%s\n' "${existing} video=${WAVESHARE_HDMI_CONNECTOR}:D drm.debug=0x14 consoleblank=0" | xargs > "$extra"
            ;;
        *)
            printf '%s\n' "${existing} ${WAVESHARE_PI_ARGS}" | xargs > "$extra"
            ;;
    esac

    # Defensive cleanup for a pre-existing generated file. The firmware
    # postinst will regenerate it from raspi-extra-cmdline during this build.
    local generated="${root}/boot/firmware/cmdline.txt"
    if [[ -f "$generated" ]]; then
        sed -i -E \
            -e 's#(^|[[:space:]])drm\.edid_firmware=[^[:space:]]+# #g' \
            -e 's/[[:space:]]+/ /g; s/^ //; s/ $//' "$generated"
    fi
}

write_raspi_custom() {   # $1 root directory
    mkdir -p "$1/etc/default"
    # Board-specific firmware directives must not leak between SBCs.
    # All CM4 profiles use VC4 full KMS. The Nano Base Board B has a DWC2
    # USB2 host port; unlike the GPi/generic CM4 profile it must not use
    # otg_mode=1. Keep that exception local to this prototype carrier.
    case "$BOARD_ID" in
        waveshare-cm4-nano-b)
            cat > "$1/etc/default/raspi-firmware-custom" <<'EOF'
[all]
dtoverlay=vc4-kms-v3d
dtoverlay=dwc2,dr_mode=host
EOF
            ;;
        cm4|cm4s|waveshare-cm4)
            cat > "$1/etc/default/raspi-firmware-custom" <<'EOF'
[cm4]
otg_mode=1
[all]
dtoverlay=vc4-kms-v3d
EOF
            ;;
        rpi3|cm3|cm3plus)
            cat > "$1/etc/default/raspi-firmware-custom" <<'EOF'
[pi3]
dtoverlay=vc4-kms-v3d,cma-128
[all]
EOF
            ;;
        *) printf '[all]\n' > "$1/etc/default/raspi-firmware-custom" ;;
    esac

    # KEY_POWER is generated by a custom gpio-keys overlay with
    # wakeup-source. The Nano B button is active-low GPIO21; final CM4
    # hardware reserves GPIO3 for the physical button.
    if is_cm4_power_button_enabled; then
        printf 'dtoverlay=alternix-power-button\n' >> "$1/etc/default/raspi-firmware-custom"
    fi

    # IMPORTANT: append the panel timings to the generator input BEFORE
    # raspi-firmware is installed. Its postinst hook copies this fragment
    # into the first generated config.txt. The post-install config.txt check
    # below remains as a safeguard in case a firmware package regenerates or
    # normalises the file unexpectedly.
    write_waveshare_pi_timings "$1/etc/default/raspi-firmware-custom"
}


# Pi 3 FKMS reads the Waveshare mode from config.txt. Remove any stale
# KMS-only arguments from both the generator input and generated cmdline.
remove_waveshare_pi_kms_args() {
    [[ "$WITH_WAVESHARE_625" == 1 ]] || return 0
    local root="$1" f
    for f in "${root}/etc/default/raspi-extra-cmdline" "${root}/boot/firmware/cmdline.txt"; do
        [[ -f "$f" ]] || continue
        sed -i -E 's#(^|[[:space:]])drm\.edid_firmware=[^[:space:]]+# #g; s#(^|[[:space:]])video=HDMI-A-[^[:space:]]+# #g' "$f"
        sed -i -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' "$f"
    done
    rm -f "${root}/lib/firmware/edid/${WAVESHARE_EDID_NAME}"
    rm -f "${root}/etc/initramfs-tools/hooks/alternix-waveshare-edid"
}

# Root by label, exactly as Debian's images do it: both the default
# file (for future regeneration) and the already-generated cmdline.txt.
set_rootpart() {         # $1 root directory
    local def="$1/etc/default/raspi-firmware"
    if grep -q '^#\?ROOTPART=' "$def" 2>/dev/null; then
        sed -i 's/^#\?ROOTPART=.*/ROOTPART=LABEL=RASPIROOT/' "$def"
    else
        echo 'ROOTPART=LABEL=RASPIROOT' >> "$def"
    fi
    local cmd="$1/boot/firmware/cmdline.txt"
    if [[ -f "$cmd" ]]; then
        sed -i -E 's#root=[^ ]+#root=LABEL=RASPIROOT#' "$cmd"
        grep -q 'root=' "$cmd" || sed -i 's/$/ root=LABEL=RASPIROOT/' "$cmd"
    fi
}

# Install the CM4 button as a wake-capable KEY_POWER input. The standard
# Raspberry Pi gpio-key overlay emits KEY_POWER but does not consistently mark
# the key as a wakeup source, so this small CM4-only overlay declares it
# explicitly. The pull-up is supplied by the Nano B schematic (GPIO21) or by
# the CM4's onboard GPIO3 pull-up on the production design.
install_cm4_power_button_overlay() {
    is_cm4_power_button_enabled || return 0

    local gpio source dtbo cfg
    gpio=$(cm4_power_button_gpio)
    source="${MNT}/usr/share/alternix/device-tree/alternix-power-button.dts"
    dtbo="${MNT}/boot/firmware/overlays/alternix-power-button.dtbo"
    cfg="${MNT}/boot/firmware/config.txt"

    mkdir -p "$(dirname "$source")" "$(dirname "$dtbo")"
    cat > "$source" <<EOF
/dts-v1/;
/plugin/;

/ {
    compatible = "brcm,bcm2711";

    fragment@0 {
        target-path = "/";
        __overlay__ {
            alternix_power_keys {
                compatible = "gpio-keys";
                status = "okay";

                button {
                    label = "Alternix Power Button";
                    linux,code = <116>;
                    gpios = <&gpio ${gpio} 1>;
                    debounce-interval = <35>;
                    wakeup-source;
                };
            };
        };
    };
};
EOF
    chmod 0644 "$source"
    _chroot dtc -@ -I dts -O dtb \
        -o /boot/firmware/overlays/alternix-power-button.dtbo \
        /usr/share/alternix/device-tree/alternix-power-button.dts ||
        _die 'Could not compile the CM4 power-button device-tree overlay'

    [[ -s "$dtbo" ]] || _die 'CM4 power-button DT overlay was not generated'
    [[ -f "$cfg" ]] || _die 'Raspberry Pi config.txt is missing before CM4 power-button setup'
    if ! grep -Fxq 'dtoverlay=alternix-power-button' "$cfg"; then
        printf '\n[all]\ndtoverlay=alternix-power-button\n' >> "$cfg"
    fi

    _ok "CM4 wake-capable power button configured on BCM GPIO${gpio} (KEY_POWER)."
    if [[ "$gpio" == 3 ]]; then
        _warn 'Production GPIO3 is also I2C SCL (physical pin 5); do not enable/use I2C1 on this pin while it is assigned to the power button.'
    fi
}

# Loud check of everything the Pi needs on its boot partition. A
# missing file here means a board that shows nothing at all on screen,
# so the build stops rather than producing an image that cannot boot.
verify_boot_partition() {   # $1 boot partition directory; returns 1 on failure
    local b="$1" missing=() f k i

    local board_firmware=() board_dtb=""
    case "$BOARD_ID" in
        rpi3) board_firmware=(bootcode.bin start.elf fixup.dat); board_dtb=bcm2837-rpi-3-b-plus.dtb ;;
        cm3|cm3plus) board_firmware=(bootcode.bin start.elf fixup.dat); board_dtb=bcm2837-rpi-cm3-io3.dtb ;;
        rpi4) board_firmware=(start4.elf fixup4.dat); board_dtb=bcm2711-rpi-4-b.dtb ;;
        cm4|cm4s|waveshare-cm4|waveshare-cm4-nano-b) board_firmware=(start4.elf fixup4.dat); board_dtb=bcm2711-rpi-cm4.dtb ;;
        *) _err "No verification rules for Raspberry Pi board: ${BOARD_ID}"; return 1 ;;
    esac
    for f in config.txt cmdline.txt "$board_dtb" "${board_firmware[@]}"; do
        [[ -f "${b}/${f}" ]] || missing+=("$f")
    done

    k=$(sed -n 's/^kernel=//p' "${b}/config.txt" 2>/dev/null | head -1)
    if [[ -z "$k" ]]; then missing+=("kernel= line in config.txt")
    elif [[ ! -f "${b}/${k}" ]]; then missing+=("kernel file ${k}"); fi

    i=$(sed -n 's/^initramfs[[:space:]]\+\([^[:space:]]\+\).*/\1/p' "${b}/config.txt" 2>/dev/null | head -1)
    if [[ -z "$i" ]]; then missing+=("initramfs line in config.txt")
    elif [[ ! -f "${b}/${i}" ]]; then missing+=("initramfs file ${i}"); fi

    if is_cm4_family_board; then
        if grep -Eq '^[[:space:]]*device_tree=bcm2711-rpi-cm4-io\.dtb' "${b}/config.txt" 2>/dev/null; then
            missing+=("forced official CM4 IO-board device_tree must be absent")
        fi
        grep -Eq '^dtoverlay=vc4-kms-v3d([,[:space:]]|$)' "${b}/config.txt" 2>/dev/null ||
            missing+=("CM4 full-KMS dtoverlay=vc4-kms-v3d")
        if is_waveshare_cm4_nano_b; then
            grep -Fq 'dtoverlay=dwc2,dr_mode=host' "${b}/config.txt" 2>/dev/null ||
                missing+=("Nano Base Board B USB host dtoverlay=dwc2,dr_mode=host")
            ! grep -Eq '^[[:space:]]*otg_mode=1([[:space:]]|$)' "${b}/config.txt" 2>/dev/null ||
                missing+=("Nano Base Board B must not contain otg_mode=1")
        else
            grep -q 'otg_mode=1' "${b}/config.txt" 2>/dev/null ||
                missing+=("CM4 carrier USB host otg_mode=1")
        fi
        if is_cm4_power_button_enabled; then
            grep -Fxq 'dtoverlay=alternix-power-button' "${b}/config.txt" 2>/dev/null ||
                missing+=("CM4 wake-capable dtoverlay=alternix-power-button")
            [[ -s "${b}/overlays/alternix-power-button.dtbo" ]] ||
                missing+=("compiled CM4 alternix-power-button.dtbo")
        fi
    fi
    grep -q 'arm_64bit=1' "${b}/config.txt" 2>/dev/null || missing+=("arm_64bit=1")
    grep -q 'root=LABEL=RASPIROOT' "${b}/cmdline.txt" 2>/dev/null || missing+=("root=LABEL=RASPIROOT in cmdline.txt")

    if [[ ${#missing[@]} -gt 0 ]]; then
        local m
        for m in "${missing[@]}"; do _err "boot partition is missing: ${m}"; done
        return 1
    fi
    return 0
}

# For non-Raspberry-Pi boards U-Boot expects an extlinux.conf plus
# a board-specific DTB. Files go to the FAT boot partition, and raw
# U-Boot goes in RESERVED space before that partition.
write_uboot_boot_files() {  # kernel version
    local kver="$1" b="${MNT}/boot/firmware" dtbsource="" f
    [[ -s "${MNT}/boot/vmlinuz-${kver}" ]] || _die "Missing arm64 kernel for ${kver}"
    [[ -s "${MNT}/boot/initrd.img-${kver}" ]] || _die "Missing initramfs for ${kver}"
    for f in "${MNT}/usr/lib/modules/${kver}/dtb" "${MNT}/lib/modules/${kver}/dtb" "${MNT}/usr/lib/linux-image-${kver}" "${MNT}/lib/firmware/${kver}/device-tree"; do
        [[ -d "$f" ]] || continue
        dtbsource=$(find "$f" -type f -name "$BOARD_DTB" -print -quit)
        [[ -z "$dtbsource" ]] || break
    done
    [[ -s "$dtbsource" ]] || _die "Kernel ${kver} has no DTB named ${BOARD_DTB}. Board cannot boot with this kernel."
    install -D -m 0644 "$dtbsource" "${b}/dtbs/${BOARD_DTB}" || _die "Unable to install board DTB"
    cp -L "${MNT}/boot/vmlinuz-${kver}" "${b}/Image" || _die "Unable to install board kernel"
    cp -L "${MNT}/boot/initrd.img-${kver}" "${b}/initrd.img" || _die "Unable to install initramfs"
    mkdir -p "${b}/extlinux"
    cat > "${b}/extlinux/extlinux.conf" <<EOF
DEFAULT alternix
TIMEOUT 30
LABEL alternix
  MENU LABEL AlternixOS (${BOARD_NAME})
  LINUX /Image
  INITRD /initrd.img
  FDT /dtbs/${BOARD_DTB}
  APPEND root=LABEL=RASPIROOT rootwait rw console=tty1${WAVESHARE_UBOOT_ARGS:+ ${WAVESHARE_UBOOT_ARGS}}
EOF
    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        grep -Fq "drm.edid_firmware=${WAVESHARE_HDMI_CONNECTOR}:${WAVESHARE_EDID_FIRMWARE}" \
            "${b}/extlinux/extlinux.conf" || _die 'Waveshare DRM EDID missing from U-Boot extlinux.conf'
    fi
    _ok "U-Boot kernel, initramfs, extlinux.conf and ${BOARD_DTB} installed"
}

# A kernel/initialramfs update on the target must also update the FAT
# boot files. This is normal boot maintenance, not a repair script.
install_uboot_sync_hook() {
    local dest="${MNT}/usr/local/sbin/alternix-sync-uboot"
    mkdir -p "${MNT}/usr/local/sbin" "${MNT}/etc/initramfs/post-update.d"
    cat > "$dest" <<'EOF'
#!/bin/sh
set -eu
kver="${1:-$(ls /lib/modules | sort -V | tail -n1)}"
board_dtb=$(cat /etc/alternix-sbc-dtb)
boot=/boot/firmware
[ -s "/boot/vmlinuz-$kver" ] || exit 0
[ -s "/boot/initrd.img-$kver" ] || exit 0
[ -d "$boot" ] || exit 1
found=""
for base in "/usr/lib/modules/$kver/dtb" "/lib/modules/$kver/dtb" "/usr/lib/linux-image-$kver" "/lib/firmware/$kver/device-tree"; do
    [ -d "$base" ] || continue
    found=$(find "$base" -type f -name "$board_dtb" -print -quit)
    [ -z "$found" ] || break
done
[ -n "$found" ] || { echo "Missing DTB $board_dtb for $kver" >&2; exit 1; }
mkdir -p "$boot/dtbs" "$boot/extlinux"
cp "$found" "$boot/dtbs/$board_dtb"
cp "/boot/vmlinuz-$kver" "$boot/Image"
cp "/boot/initrd.img-$kver" "$boot/initrd.img"
EOF
    chmod 755 "$dest"
    printf '%s\n' "$BOARD_DTB" > "${MNT}/etc/alternix-sbc-dtb"
    cat > "${MNT}/etc/initramfs/post-update.d/zz-alternix-uboot" <<'EOF'
#!/bin/sh
# Re-synchronise U-Boot FAT boot files when update-initramfs finishes.
[ -n "${1:-}" ] || exit 0
exec /usr/local/sbin/alternix-sync-uboot "$1"
EOF
    chmod 755 "${MNT}/etc/initramfs/post-update.d/zz-alternix-uboot"
}

install_uboot() {
    local kver="$1" base="${MNT}/usr/lib/u-boot/${UBOOT_VARIANT}" loader offset bytes limit
    [[ -d "$base" ]] || _die "Missing U-Boot board files: ${base}"
    case "$BOOT_SCHEME" in
        sunxi) loader="${base}/u-boot-sunxi-with-spl.bin"; offset=8192 ;;
        rockchip) loader="${base}/u-boot-rockchip.bin"; offset=32768 ;;
        *) _die "Unsupported U-Boot boot method: ${BOOT_SCHEME}" ;;
    esac
    [[ -s "$loader" ]] || _die "Board U-Boot blob is missing: ${loader}"
    bytes=$(stat -c '%s' "$loader")
    limit=$(( FIRST_START_MIB * 1024 * 1024 ))
    (( offset + bytes < limit )) || _die "U-Boot would overwrite the first partition; refusing unsafe write"
    dd if="$loader" of="$IMG" bs=512 seek="$(( offset / 512 ))" conv=notrunc status=none ||
        _die "Failed to write the board-specific U-Boot blob"
    write_uboot_boot_files "$kver"
    install_uboot_sync_hook
    _ok "Installed ${UBOOT_VARIANT} U-Boot at byte offset ${offset} (partition starts ${limit})"
}

# Debian's kernel and raspi-firmware packages do not place overlays in
# exactly the same directory on every release.  Search the installed ARM64
# rootfs, then stage the overlay in the FAT boot partition where the Pi
# firmware expects it.  Do not assume it was installed directly in /boot.
install_pi3_vc4_fkms_overlay() {  # $1 is the mounted boot partition directory
    local target="${1}/overlays/vc4-fkms-v3d.dtbo" source="" kver=""
    kver=$(find "${MNT}/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)
    [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 || "$BOARD_ID" == cm3plus ]] || return 0
    [[ "$WITH_XLIBRE" == 1 && "$WITH_WAVESHARE_625" == 1 ]] || return 0
    if [[ -s "$target" ]]; then
        _ok "Pi 3 VC4 FKMS overlay already present: $target"
        return 0
    fi

    local base
    for base in \
        "${MNT}/boot/overlays" \
        "${MNT}/usr/lib/raspi-firmware/boot/overlays" \
        "${MNT}/usr/lib/firmware/raspberrypi/boot/overlays" \
        "${MNT}/lib/firmware/raspberrypi/boot/overlays" \
        "${MNT}/usr/lib/linux-image-${kver}/overlays" \
        "${MNT}/usr/lib/linux-image-${kver}/broadcom/overlays" \
        "${MNT}/lib/firmware/${kver}/device-tree/overlays"; do
        if [[ -s "${base}/vc4-fkms-v3d.dtbo" ]]; then
            source="${base}/vc4-fkms-v3d.dtbo"
            break
        fi
    done
    if [[ -z "$source" ]]; then
        source=$(find "${MNT}/usr/lib" "${MNT}/lib/firmware" "${MNT}/boot" \
            -type f -name vc4-fkms-v3d.dtbo -print -quit 2>/dev/null || true)
    fi

    # The distro firmware package may omit the FKMS overlay. Retrieve the
    # matching file from a pinned Raspberry Pi firmware release as a fallback.
    if [[ ! -s "$source" ]]; then
        local overlay_cache overlay_url overlay_magic
        overlay_cache="${BUILD_DIR}/downloads/vc4-fkms-v3d-1.20240424.dtbo"
        overlay_url="https://raw.githubusercontent.com/raspberrypi/firmware/1.20240424/boot/overlays/vc4-fkms-v3d.dtbo"
        mkdir -p "${BUILD_DIR}/downloads" || return 1
        if [[ ! -s "$overlay_cache" ]]; then
            _info 'Debian raspi-firmware does not ship the Pi 3 FKMS overlay; retrieving the pinned upstream firmware overlay.'
            curl -fL --retry 3 --connect-timeout 20 "$overlay_url" -o "${overlay_cache}.tmp" || {
                rm -f "${overlay_cache}.tmp"
                _err 'Could not retrieve vc4-fkms-v3d.dtbo from the pinned Raspberry Pi firmware release.'
                return 1
            }
            overlay_magic=$(od -An -tx1 -N4 "${overlay_cache}.tmp" | tr -d ' \n')
            if [[ "$overlay_magic" != 'd00dfeed' || $(stat -c '%s' "${overlay_cache}.tmp") -lt 128 ]]; then
                rm -f "${overlay_cache}.tmp"
                _err 'Downloaded VC4 FKMS overlay failed its flattened-device-tree header/size check.'
                return 1
            fi
            mv "${overlay_cache}.tmp" "$overlay_cache" || return 1
        fi
        overlay_magic=$(od -An -tx1 -N4 "$overlay_cache" | tr -d ' \n')
        if [[ "$overlay_magic" == 'd00dfeed' && $(stat -c '%s' "$overlay_cache") -ge 128 ]]; then
            source="$overlay_cache"
        else
            rm -f "$overlay_cache"
            _err 'Cached VC4 FKMS overlay failed its flattened-device-tree header/size check.'
            return 1
        fi
    fi
    [[ -s "$source" ]] || {
        _err 'VC4 FKMS overlay is not present and the pinned upstream fallback was unavailable.'
        return 1
    }
    mkdir -p "${1}/overlays" || return 1
    install -m 0644 "$source" "$target" || return 1
    [[ -s "$target" ]] || return 1
    _ok "Staged Pi 3 VC4 FKMS overlay from ${source} to ${target}"
}

# The Pi firmware loads the full-KMS device-tree overlay from the FAT boot
# partition. Debian may keep the source under the kernel package directory,
# so explicitly stage it after raspi-firmware has generated the boot files.
install_pi3_vc4_kms_overlay() {  # $1 is the mounted boot partition directory
    local target="${1}/overlays/vc4-kms-v3d.dtbo" source="" kver="" base overlay_cache overlay_url overlay_magic
    [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 || "$BOARD_ID" == cm3plus ]] || return 0
    kver=$(find "${MNT}/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -1)

    if [[ -s "$target" ]]; then
        _ok "Pi 3 VC4 KMS overlay already present: $target"
        return 0
    fi

    for base in \
        "${MNT}/boot/overlays" \
        "${MNT}/usr/lib/raspi-firmware/boot/overlays" \
        "${MNT}/usr/lib/firmware/raspberrypi/boot/overlays" \
        "${MNT}/lib/firmware/raspberrypi/boot/overlays" \
        "${MNT}/usr/lib/linux-image-${kver}/overlays" \
        "${MNT}/usr/lib/linux-image-${kver}/broadcom/overlays" \
        "${MNT}/usr/lib/modules/${kver}/dtb/overlays" \
        "${MNT}/lib/modules/${kver}/dtb/overlays"; do
        if [[ -s "${base}/vc4-kms-v3d.dtbo" ]]; then
            source="${base}/vc4-kms-v3d.dtbo"
            break
        fi
    done
    if [[ -z "$source" ]]; then
        source=$(find "${MNT}/usr/lib" "${MNT}/lib/firmware" "${MNT}/boot" \
            -type f -name vc4-kms-v3d.dtbo -print -quit 2>/dev/null || true)
    fi

    # A generic Debian arm64 kernel build may not include the Pi overlay in
    # its package payload. Use the pinned Raspberry Pi firmware copy only as
    # a fallback; validate its flattened-device-tree header before staging.
    if [[ ! -s "$source" ]]; then
        overlay_cache="${BUILD_DIR}/downloads/vc4-kms-v3d-1.20240424.dtbo"
        overlay_url="https://raw.githubusercontent.com/raspberrypi/firmware/1.20240424/boot/overlays/vc4-kms-v3d.dtbo"
        mkdir -p "${BUILD_DIR}/downloads" || return 1
        if [[ ! -s "$overlay_cache" ]]; then
            _info 'Pi 3 KMS overlay is absent from installed packages; retrieving the pinned Raspberry Pi firmware overlay.'
            curl -fL --retry 3 --connect-timeout 20 "$overlay_url" -o "${overlay_cache}.tmp" || {
                rm -f "${overlay_cache}.tmp"
                _err 'Could not retrieve vc4-kms-v3d.dtbo from the pinned Raspberry Pi firmware release.'
                return 1
            }
            overlay_magic=$(od -An -tx1 -N4 "${overlay_cache}.tmp" | tr -d ' \n')
            if [[ "$overlay_magic" != 'd00dfeed' || $(stat -c '%s' "${overlay_cache}.tmp") -lt 128 ]]; then
                rm -f "${overlay_cache}.tmp"
                _err 'Downloaded VC4 KMS overlay failed its flattened-device-tree header/size check.'
                return 1
            fi
            mv "${overlay_cache}.tmp" "$overlay_cache" || return 1
        fi
        overlay_magic=$(od -An -tx1 -N4 "$overlay_cache" | tr -d ' \n')
        if [[ "$overlay_magic" == 'd00dfeed' && $(stat -c '%s' "$overlay_cache") -ge 128 ]]; then
            source="$overlay_cache"
        else
            rm -f "$overlay_cache"
            _err 'Cached VC4 KMS overlay failed its flattened-device-tree header/size check.'
            return 1
        fi
    fi

    [[ -s "$source" ]] || {
        _err 'VC4 KMS overlay is not present and the pinned upstream fallback was unavailable.'
        return 1
    }
    overlay_magic=$(od -An -tx1 -N4 "$source" | tr -d ' \n')
    [[ "$overlay_magic" == 'd00dfeed' && $(stat -c '%s' "$source") -ge 128 ]] || {
        _err "VC4 KMS overlay failed its flattened-device-tree header/size check: ${source}"
        return 1
    }
    install -D -m 0644 "$source" "$target" || return 1
    [[ -s "$target" ]] || return 1
    _ok "Staged Pi 3 VC4 KMS overlay from ${source} to ${target}"
}

install_kernel() {
    _step "Installing ${BOARD_NAME} kernel and bootloader"
    if [[ "$BOOT_SCHEME" == pi ]]; then
        write_raspi_custom "$MNT"
        local -a pi_kernel_packages=(
            sysvinit-core openrc elogind eudev dbus
            linux-image-arm64 initramfs-tools raspi-firmware kmod
            firmware-brcm80211 bluez-firmware
        )
        if is_cm4_power_button_enabled; then
            pi_kernel_packages+=(device-tree-compiler)
        fi
        _apt install "${pi_kernel_packages[@]}"
    else
        _apt install \
            sysvinit-core openrc elogind eudev dbus \
            linux-image-arm64 initramfs-tools "$UBOOT_PACKAGE" u-boot-tools
    fi

    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        if [[ "$BOOT_SCHEME" == pi ]]; then
            # All Raspberry Pi firmware profiles use the panel's native HDMI
            # EDID under VC4/KMS. The generated Alternix EDID is not installed
            # into the Pi initramfs and is never added to Raspberry Pi cmdline.
            configure_waveshare_pi_cmdline "$MNT"
        else
            # Orange Pi/Radxa U-Boot profiles have no raspi-firmware timing
            # handoff; retain the generated EDID preset on those paths.
            install_waveshare_edid "$MNT"
            WAVESHARE_UBOOT_ARGS="$WAVESHARE_KMS_ARGS"
        fi
    fi
    if [[ "$BOOT_SCHEME" == pi ]]; then set_rootpart "$MNT"; fi

    # Regenerate config.txt and cmdline.txt now that every setting is
    # in place, using the same hook the kernel package runs.
    local kver
    kver=$(ls "${MNT}/lib/modules" 2>/dev/null | sort -V | tail -1)
    [[ -n "$kver" ]] || _die "No kernel modules found; linux-image-arm64 did not install"
    # The Waveshare 6.25-inch capacitive touch controller is a USB HID
    # multitouch device. Stage the HID stack for every supported board profile
    # using this display; board-specific USB host controller setup is handled
    # separately below. Built-in drivers do not need an initramfs entry.
    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        local input_module input_file input_path
        for input_module in usbhid hid_generic hid_multitouch; do
            input_file="${input_module//_/-}"
            input_path=$(find "${MNT}/lib/modules/$kver" -type f \
                \( -name "${input_module}.ko" -o -name "${input_module}.ko.*" \
                   -o -name "${input_file}.ko" -o -name "${input_file}.ko.*" \) -print -quit)
            if [[ -n "$input_path" ]]; then
                grep -Fxq "$input_module" "${MNT}/etc/initramfs-tools/modules" 2>/dev/null || \
                    printf '%s\n' "$input_module" >> "${MNT}/etc/initramfs-tools/modules"
            elif ! grep -Eq "/(${input_module}|${input_file})\.ko" \
                "${MNT}/lib/modules/$kver/modules.builtin" 2>/dev/null; then
                _die "Kernel ${kver} is missing USB touchscreen HID driver ${input_module}"
            fi
        done
        _chroot depmod -a "$kver" || _die 'Could not index USB touchscreen HID drivers'
        _chroot update-initramfs -u -k "$kver" ||
            _die 'Could not regenerate the USB touchscreen HID initramfs'
    fi

    if [[ "$BOARD_ID" == rpi4 ]] || is_cm4_family_board; then
        local kms_module kms_path
        for kms_module in vc4 v3d; do
            kms_path=$(find "${MNT}/lib/modules/$kver" -type f \
                \( -name "${kms_module}.ko" -o -name "${kms_module}.ko.*" \) -print -quit)
            if [[ -n "$kms_path" ]]; then
                grep -Fxq "$kms_module" "${MNT}/etc/initramfs-tools/modules" 2>/dev/null || \
                    printf '%s\n' "$kms_module" >> "${MNT}/etc/initramfs-tools/modules"
            elif ! grep -Eq "/${kms_module}\.ko" \
                "${MNT}/lib/modules/$kver/modules.builtin" 2>/dev/null; then
                _die "Raspberry Pi KMS driver ${kms_module} is absent from kernel ${kver}"
            fi
        done
        _chroot depmod -a "$kver" || _die 'Could not index Raspberry Pi KMS modules'
        _chroot update-initramfs -u -k "$kver" ||
            _die 'Could not regenerate the Raspberry Pi KMS initramfs'
    fi

    if [[ "$BOARD_ID" == rpi4 ]] || is_cm4_family_board; then
        local usb_module usb_path usb_file
        local -a pi_usb_modules
        if is_waveshare_cm4_nano_b; then
            # CM4-NANO-B exposes the CM4 DWC2 USB2 controller in host mode.
            # xHCI is not the controller used by this carrier's USB2 port.
            pi_usb_modules=(dwc2 usb_storage uas)
        else
            # Raspberry Pi 4 and the generic CM4 carriers in this catalog use
            # the PCIe/VL805 xHCI host path. HID is staged by the common block.
            pi_usb_modules=(xhci_hcd xhci_pci usb_storage uas)
        fi
        for usb_module in "${pi_usb_modules[@]}"; do
            usb_file="${usb_module//_/-}"
            usb_path=$(find "${MNT}/lib/modules/$kver" -type f \
                \( -name "${usb_module}.ko" -o -name "${usb_module}.ko.*" \
                   -o -name "${usb_file}.ko" -o -name "${usb_file}.ko.*" \) -print -quit)
            if [[ -n "$usb_path" ]]; then
                grep -Fxq "$usb_module" "${MNT}/etc/initramfs-tools/modules" 2>/dev/null || \
                    printf '%s\n' "$usb_module" >> "${MNT}/etc/initramfs-tools/modules"
            elif grep -Eq "/(${usb_module}|${usb_file})\.ko" \
                "${MNT}/lib/modules/$kver/modules.builtin" 2>/dev/null; then
                _info "CM4 USB driver ${usb_module} is built into the kernel."
            else
                case "$usb_module" in
                    dwc2|xhci_hcd|xhci_pci)
                        _die "Raspberry Pi kernel is missing required USB host driver ${usb_module}; USB keyboard/touch input cannot be guaranteed." ;;
                    *)
                        _warn "Raspberry Pi kernel does not expose optional storage driver ${usb_module}; verify USB mass-storage support on this carrier."
                        ;;
                esac
            fi
        done
        _chroot depmod -a "$kver" || _die 'Could not index Raspberry Pi USB host modules'
        _chroot update-initramfs -u -k "$kver" ||
            _die 'Could not regenerate the Raspberry Pi USB host initramfs'
    fi

    if [[ "$WITH_WAVESHARE_625" == 1 && "$BOOT_SCHEME" != pi ]]; then
        # Only non-Pi U-Boot profiles carry Alternix's generated EDID preset.
        # Raspberry Pi profiles intentionally use the physical panel EDID.
        _chroot update-initramfs -u -k "$kver" ||
            _die "Could not embed the Waveshare EDID into kernel ${kver} initramfs"
        _chroot lsinitramfs "/boot/initrd.img-${kver}" | \
            grep -E '(^|/)lib/firmware/edid/waveshare-625-720x1560\.bin$' >/dev/null ||
            _die "Waveshare EDID missing from ${kver} initramfs"
    fi
    if [[ "$BOOT_SCHEME" != pi ]]; then
        install_uboot "$kver"
        _ok "Kernel ${kver}; U-Boot profile prepared for ${BOARD_NAME}. Hardware boot not yet tested."
        return 0
    fi
    # Raspberry Pi 3 uses the vc4 module for both display and 3D; the
    # separate v3d module belongs to the later Pi 4 GPU generation. Load vc4
    # early even in console-only images so HDMI KMS does not depend on XLibre.
    if [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
          "$BOARD_ID" == cm3plus ]]; then
        local module_path
        module_path=$(find "${MNT}/lib/modules/$kver" -type f -name 'vc4.ko*' -print -quit)
        if [[ -n "$module_path" ]]; then
            grep -Fxq vc4 "${MNT}/etc/initramfs-tools/modules" 2>/dev/null ||
                printf '%s\n' vc4 >> "${MNT}/etc/initramfs-tools/modules"
        elif ! grep -Eq '/(drivers/)?[^ ]*/vc4\.ko' \
            "${MNT}/lib/modules/$kver/modules.builtin" 2>/dev/null; then
            _die "Pi 3 graphics module 'vc4' is absent from kernel $kver (neither modular nor built-in)."
        fi
        _chroot depmod -a "$kver" || _die 'Could not index Pi 3 kernel modules'
        _chroot update-initramfs -u -k "$kver" ||
            _die 'Could not create the Pi 3 graphics initramfs'
    fi
    _chroot /etc/kernel/postinst.d/z50-raspi-firmware "$kver" "/boot/vmlinuz-${kver}" \
        || _warn "z50-raspi-firmware returned an error; checking the result anyway"

    if [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 || "$BOARD_ID" == cm3plus ]]; then
        install_pi3_vc4_kms_overlay "${MNT}/boot/firmware" ||
            _die 'Unable to stage the Raspberry Pi 3 VC4 KMS overlay from installed firmware/kernel files.'
    fi

    # Debian's arm64 kernel ships the CM4 carrier DTB as
    # bcm2711-rpi-cm4-io.dtb. The Pi firmware boot path used here expects the
    # legacy firmware filename bcm2711-rpi-cm4.dtb, so stage that alias
    # explicitly rather than relying on raspi-firmware's postinst hook to do it.
    if is_cm4_family_board; then
        local cm4_dtb_source="" cm4_dtb_candidate
        if [[ ! -s "${MNT}/boot/firmware/bcm2711-rpi-cm4.dtb" ]]; then
            if [[ "$BOARD_ID" == cm4s ]]; then
                for cm4_dtb_candidate in \
                    "${MNT}/usr/lib/linux-image-${kver}/broadcom/bcm2711-rpi-cm4s.dtb" \
                    "${MNT}/usr/lib/linux-image-${kver}/broadcom/bcm2711-rpi-cm4-io.dtb" \
                    "${MNT}/usr/lib/modules/${kver}/dtb/broadcom/bcm2711-rpi-cm4s.dtb" \
                    "${MNT}/usr/lib/modules/${kver}/dtb/broadcom/bcm2711-rpi-cm4-io.dtb"; do
                    if [[ -s "$cm4_dtb_candidate" ]]; then
                        cm4_dtb_source="$cm4_dtb_candidate"
                        break
                    fi
                done
            else
                for cm4_dtb_candidate in \
                    "${MNT}/usr/lib/linux-image-${kver}/broadcom/bcm2711-rpi-cm4-io.dtb" \
                    "${MNT}/usr/lib/linux-image-${kver}/broadcom/bcm2711-rpi-cm4.dtb" \
                    "${MNT}/usr/lib/modules/${kver}/dtb/broadcom/bcm2711-rpi-cm4-io.dtb" \
                    "${MNT}/usr/lib/modules/${kver}/dtb/broadcom/bcm2711-rpi-cm4.dtb"; do
                    if [[ -s "$cm4_dtb_candidate" ]]; then
                        cm4_dtb_source="$cm4_dtb_candidate"
                        break
                    fi
                done
            fi
            [[ -n "$cm4_dtb_source" ]] ||
                _die "Debian kernel ${kver} has no CM4 DTB to stage as bcm2711-rpi-cm4.dtb"
            install -D -m 0644 "$cm4_dtb_source" \
                "${MNT}/boot/firmware/bcm2711-rpi-cm4.dtb" ||
                _die 'Could not stage the CM4 firmware-compatible device tree blob'
            _ok "Staged CM4 boot DTB alias from ${cm4_dtb_source}"
        fi
    fi
    set_rootpart "$MNT"

    # Apply firmware fallbacks for THIS board only. Never append a CM4
    # device_tree or USB setting to a Raspberry Pi 3B+ image.
    local cfg="${MNT}/boot/firmware/config.txt"
    if [[ -f "$cfg" ]]; then
        if is_cm4_family_board && ! is_waveshare_cm4_nano_b &&
           ! grep -Fq 'otg_mode=1' "$cfg"; then
            _warn 'raspi-firmware omitted generic CM4 USB host configuration; adding otg_mode=1.'
            printf '\n[cm4]\notg_mode=1\n[all]\n' >> "$cfg"
        fi
        if is_waveshare_cm4_nano_b && grep -Fq 'otg_mode=1' "$cfg"; then
            _warn 'Removing generic otg_mode=1 from the Nano Base Board B profile.'
            sed -i '/^[[:space:]]*otg_mode=1[[:space:]]*$/d' "$cfg"
        fi
        if is_cm4_family_board &&
           ! grep -Eq '^dtoverlay=vc4-kms-v3d([,[:space:]]|$)' "$cfg"; then
            _warn 'raspi-firmware omitted CM4 full-KMS overlay; adding the generic VC4 KMS overlay.'
            printf '\n[all]\ndtoverlay=vc4-kms-v3d\n' >> "$cfg"
        fi
        if is_cm4_family_board &&
           grep -Fq 'device_tree=bcm2711-rpi-cm4-io.dtb' "$cfg"; then
            _warn 'Removing forced official CM4 IO-board DTB; using the standard CM4 device tree.'
            sed -i '/^[[:space:]]*device_tree=bcm2711-rpi-cm4-io\.dtb[[:space:]]*$/d' "$cfg"
        fi
        if is_waveshare_cm4_nano_b &&
           ! grep -Fq 'dtoverlay=dwc2,dr_mode=host' "$cfg"; then
            _warn 'raspi-firmware omitted the Nano Base Board B DWC2 host overlay; adding it.'
            printf '\n[all]\ndtoverlay=dwc2,dr_mode=host\n' >> "$cfg"
        fi
        if [[ "$WITH_WAVESHARE_625" == 1 ]] &&
           [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
              "$BOARD_ID" == cm3plus ]]; then
            # Do not use FKMS on the current kernel. Replace any generated
            # VC4 overlay entries with one Pi-3-specific full-KMS entry.
            sed -i -E '/^[[:space:]]*dtoverlay=vc4-(f)?kms-v3d([,[:space:]].*)?$/d' "$cfg"
            cat >> "$cfg" <<'PI3_WAVESHARE_KMS'
[pi3]
dtoverlay=vc4-kms-v3d,cma-128
[all]
PI3_WAVESHARE_KMS
            # Keep the firmware-to-KMS mode handoff enabled and make sure
            # this troubleshooting image does not suppress the firmware logo.
            sed -i '/^[[:space:]]*disable_fw_kms_setup=1[[:space:]]*$/d; /^[[:space:]]*disable_splash=1[[:space:]]*$/d; /^[[:space:]]*hdmi_ignore_hotplug=1[[:space:]]*$/d' "$cfg"
            grep -Fxq 'max_framebuffers=2' "$cfg" ||
                printf 'max_framebuffers=2\n' >> "$cfg"
        fi
        if ! grep -q 'arm_64bit=1' "$cfg"; then
            _warn "config.txt lacked arm_64bit=1; appending it."
            printf '\n[all]\narm_64bit=1\n' >> "$cfg"
        fi
    fi

    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        if [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
              "$BOARD_ID" == cm3plus ]]; then
            grep -Eq '^dtoverlay=vc4-kms-v3d([,[:space:]]|$)' "$cfg" ||
                _die 'Pi 3 full-KMS overlay is missing from config.txt'
            ! grep -Eq '^dtoverlay=vc4-fkms-v3d([,[:space:]]|$)' "$cfg" ||
                _die 'Pi 3 config.txt still enables unsupported FKMS'
        fi
        # Apply the panel maker's exact firmware timing on Pi 3 as well as
        # the other Pi boards. This brings up HDMI during early firmware boot;
        # Linux full KMS then reads the panel's own HDMI EDID (no synthetic
        # drm.edid_firmware override is placed on Raspberry Pi cmdline).
        local waveshare_line
        local -a waveshare_pi_lines=(
            'hdmi_group=2' 'hdmi_mode=87' 'hdmi_force_hotplug=1' 'hdmi_blanking=0'
            'max_framebuffer_width=720' 'max_framebuffer_height=1560'
            'hdmi_timings=720 0 22 10 78 1560 0 13 3 13 0 0 0 57 0 75000000 0'
        )
        if [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
              "$BOARD_ID" == cm3plus ]]; then
            grep -Fxq 'disable_splash=0' "$cfg" ||
                printf '\ndisable_splash=0\n' >> "$cfg"
        fi
        for waveshare_line in "${waveshare_pi_lines[@]}"; do
            if ! grep -Fxq "$waveshare_line" "$cfg"; then
                _warn 'raspi-firmware omitted Waveshare timing; adding it to generated config.txt.'
                write_waveshare_pi_timings "$cfg"
                break
            fi
        done
        for waveshare_line in "${waveshare_pi_lines[@]}"; do
            grep -Fxq "$waveshare_line" "$cfg" ||
                _die "Waveshare config.txt missing: $waveshare_line"
        done
        if [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
              "$BOARD_ID" == cm3plus ]]; then
            ! grep -Eq '(^|[[:space:]])drm\.edid_firmware=' \
                "${MNT}/boot/firmware/cmdline.txt" ||
                _die 'Pi 3 must use the display controller EDID, not the generated DRM EDID override'
            grep -Fq "video=${WAVESHARE_HDMI_CONNECTOR}:D" \
                "${MNT}/boot/firmware/cmdline.txt" ||
                _die 'Pi 3 Waveshare HDMI connector is not forced on in cmdline.txt'
            ! grep -Fxq 'disable_fw_kms_setup=1' "$cfg" ||
                _die 'Pi 3 firmware-to-KMS mode handoff must remain enabled for the Waveshare panel'
            grep -Fq 'drm.debug=0x14' "${MNT}/boot/firmware/cmdline.txt" ||
                _die 'Pi 3 DRM mode-selection diagnostics are missing from cmdline.txt'
        else
            ! grep -Eq '(^|[[:space:]])drm\.edid_firmware=' \
                "${MNT}/boot/firmware/cmdline.txt" ||
                _die 'Raspberry Pi profiles must use the panel EDID; synthetic drm.edid_firmware override found in cmdline.txt'
            grep -Fq "video=${WAVESHARE_HDMI_CONNECTOR}:D" \
                "${MNT}/boot/firmware/cmdline.txt" ||
                _die 'Waveshare HDMI connector is not forced on in the generated Pi cmdline.txt'
        fi
    fi

    install_cm4_power_button_overlay
    verify_boot_partition "${MNT}/boot/firmware" || \
        _die "The boot partition is incomplete. The image would not boot."
    if [[ "$WITH_WAVESHARE_625" == 1 && "$BOOT_SCHEME" == pi ]]; then
        [[ ! -e "${MNT}/lib/firmware/edid/${WAVESHARE_EDID_NAME}" ]] ||
            _die 'Raspberry Pi profiles must use the panel EDID; synthetic Waveshare EDID must not be installed'
        [[ ! -e "${MNT}/etc/initramfs-tools/hooks/alternix-waveshare-edid" ]] ||
            _die 'Raspberry Pi profiles must not install the synthetic Waveshare EDID initramfs hook'
    fi
    if [[ "$WITH_WAVESHARE_625" == 1 ]] &&
       [[ "$BOARD_ID" == rpi3 || "$BOARD_ID" == cm3 ||
          "$BOARD_ID" == cm3plus ]] && [[ "$WITH_XLIBRE" == 1 ]]; then
        grep -Eq '^dtoverlay=vc4-kms-v3d(,|$)' "$cfg" || \
            _die 'Pi 3 full-KMS overlay missing from the generated config.txt'
        ! grep -Eq '^dtoverlay=vc4-fkms-v3d(,|$)' "$cfg" || \
            _die 'Pi 3 config.txt still enables unsupported FKMS'
        [[ -s "${MNT}/boot/firmware/overlays/vc4-kms-v3d.dtbo" ]] ||
            _die 'Pi 3 VC4 KMS overlay is missing from the boot partition'
    fi
    _ok "Kernel ${kver}; Pi boot partition and board-specific display configuration verified."
}

# ═══════════════════════════════════════════════════════════════
# System configuration
# ═══════════════════════════════════════════════════════════════

# Registers a service with whichever rc system is present. Devuan here
# runs sysvinit with OpenRC as the rc system, matching the x86 ISO.
_svc_enable() {
    _chroot update-rc.d "$1" defaults >/dev/null 2>&1
    _chroot sh -c "command -v rc-update >/dev/null && rc-update add '$1' default" >/dev/null 2>&1
    return 0
}

configure_system() {
    _step "Configuring system"

    # The Pi has no battery-backed clock. Without fake-hwclock every boot
    # starts in 1970, TLS fails, and apt rejects package lists as "not
    # yet valid". It restores the last saved time at boot.
    _apt install \
        locales console-setup keyboard-configuration kbd sudo kmod \
        network-manager wpasupplicant iproute2 iputils-ping curl \
        fake-hwclock cloud-guest-utils e2fsprogs dosfstools fdisk less \
        whiptail passwd util-linux libpam-elogind elogind dbus eudev \
        chrony util-linux-extra

    # udev grants /dev/input/event* access to the input group. The CM4 power
    # listener runs as the desktop user (not setuid-root), so ensure that
    # group exists before first-start account creation adds it.
    if ! _chroot getent group input >/dev/null 2>&1; then
        _chroot groupadd --system input || _die 'Could not create the input group for the CM4 power-button listener'
    fi

    cat > "${MNT}/etc/fstab" <<'EOF'
# noatime cuts SD card writes. Both found by label, not device name,
# so the same image works from SD, eMMC or USB.
LABEL=RASPIROOT  /               ext4  defaults,noatime  0 1
LABEL=RASPIFIRM  /boot/firmware  vfat  defaults,noatime  0 2
EOF

    echo "$IMG_HOSTNAME" > "${MNT}/etc/hostname"
    cat > "${MNT}/etc/hosts" <<EOF
127.0.0.1   localhost
127.0.1.1   ${IMG_HOSTNAME}
::1         localhost ip6-localhost ip6-loopback
EOF

    sed -i "s/^# *${IMG_LOCALE} /${IMG_LOCALE} /" "${MNT}/etc/locale.gen"
    grep -q "^${IMG_LOCALE} " "${MNT}/etc/locale.gen" || \
        echo "${IMG_LOCALE} UTF-8" >> "${MNT}/etc/locale.gen"
    _chroot locale-gen >/dev/null || _warn "locale-gen failed"
    echo "LANG=${IMG_LOCALE}" > "${MNT}/etc/default/locale"

    sed -i "s/^XKBLAYOUT=.*/XKBLAYOUT=\"${IMG_KEYMAP}\"/" "${MNT}/etc/default/keyboard" 2>/dev/null

    ln -sf "/usr/share/zoneinfo/${IMG_TIMEZONE}" "${MNT}/etc/localtime"
    echo "$IMG_TIMEZONE" > "${MNT}/etc/timezone"

    # Rootless XLibre needs a real PAM/elogind seat. Merely installing
    # libpam-elogind is insufficient if the daemon cannot start on SysVinit.
    _svc_enable dbus
    _svc_enable elogind
    _svc_enable eudev
    _svc_enable network-manager
    _svc_enable fake-hwclock
    _svc_enable chrony
    if [[ -x "${MNT}/etc/init.d/clamav-freshclam" ]]; then
        _svc_enable clamav-freshclam
    fi
    if [[ -x "${MNT}/etc/init.d/smbd" ]]; then
        _svc_enable smbd
        [[ ! -x "${MNT}/etc/init.d/nmbd" ]] || _svc_enable nmbd
    fi
    _warn 'The x86 installer forces Samba NT1/SMB1 minimum protocols; this ARM image leaves the Devuan SMB2+ defaults intact rather than enabling obsolete SMB1.'

    # Keep the same no-suspend policy as the x86 AlternixOS installer. This
    # is particularly important for docked CM4/handheld use.
    mkdir -p "${MNT}/etc/elogind/logind.conf.d" "${MNT}/etc/elogind/sleep.conf.d"
    cat > "${MNT}/etc/elogind/logind.conf.d/alternix-power.conf" <<'ALT_POWER'
[Login]
HandlePowerKey=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
ALT_POWER
    cat > "${MNT}/etc/elogind/sleep.conf.d/alternix-no-sleep.conf" <<'ALT_SLEEP'
[Sleep]
AllowSuspend=no
AllowHibernation=no
AllowHybridSleep=no
AllowSuspendThenHibernate=no
ALT_SLEEP

    if [[ -f "${MNT}/usr/sbin/pam-auth-update" ]]; then
        _chroot pam-auth-update --package >/dev/null 2>&1 || \
            _warn 'Could not refresh PAM modules; confirm pam_elogind is active at first boot.'
    fi

    _ok "System configured (${IMG_LOCALE}, ${IMG_KEYMAP}, ${IMG_TIMEZONE})."
}

# ═══════════════════════════════════════════════════════════════
# XLibre
# ═══════════════════════════════════════════════════════════════
install_xlibre() {
    [[ "$WITH_XLIBRE" == "1" ]] || { _info "WITH_XLIBRE=0: skipping X."; return 0; }
    _step "Installing XLibre (Debian trixie arm64 build)"

    # Key fetched on the host rather than inside the root: TLS under
    # emulation is slow, and the host is known to have working network.
    mkdir -p "${MNT}/etc/apt/keyrings"
    curl -fsSL "$XLIBRE_KEY" -o "${MNT}/etc/apt/keyrings/xlibre-deb.asc" \
        || _die "Could not download the XLibre signing key"

    cat > "${MNT}/etc/apt/sources.list.d/xlibre-deb.sources" <<EOF
Types: deb
URIs: ${XLIBRE_REPO}
Suites: trixie
Components: main
Architectures: arm64
Signed-By: /etc/apt/keyrings/xlibre-deb.asc
EOF
    _apt update
    # Install a real window manager rather than the xinit fallback xterm.
    # Do not install xterm/uxterm: Alacritty is AlternixOS's default terminal.
    _apt install xlibre xinit qtile alacritty dbus-x11 \
        x11-xserver-utils xinput xserver-xlibre-input-libinput \
        fonts-dejavu-core libpangocairo-1.0-0 \
        libgl1-mesa-dri libglx-mesa0
    _chroot dpkg-query -W -f='${Status}' xserver-xlibre-input-libinput | \
        grep -qx 'install ok installed' ||
        _die 'XLibre libinput driver did not install; keyboard/touch input would be unreliable'
    # Fail at image-build time if startx cannot find its server launcher.
    [[ -x "${MNT}/usr/bin/startx" ]] || \
        _die 'xinit installed without /usr/bin/startx'
    if [[ ! -e "${MNT}/usr/bin/X" && ! -e "${MNT}/usr/bin/Xorg" &&
          ! -e "${MNT}/usr/lib/xorg/Xorg.wrap" ]]; then
        _die 'XLibre does not provide an X server launcher for startx'
    fi

    _chroot dpkg-query -W -f='${Status}' qtile | grep -qx 'install ok installed' || \
        _die "Qtile was not installed; refusing to build an X-only terminal image"
    verify_xlibre_binary
}

# XLibre is cross-installed under QEMU on x86/WSL2. Keep binary/dependency
# checks strict, but do not reject an entire image just because an X server
# version probe cannot run under an emulator without the target hardware.
#
# IMPORTANT: do not pipe Xorg -version directly to grep -m1 with pipefail:
# grep can close the pipe after its first match, resulting in SIGPIPE (141)
# for Xorg even though XLibre is installed and the version line was valid.
verify_xlibre_binary() {
    local x='' candidate ldd_output ldd_status ver_output ver_status ver_line
    for candidate in /usr/lib/xorg/Xorg /usr/bin/Xorg; do
        if [[ -x "${MNT}${candidate}" ]]; then
            x="$candidate"
            break
        fi
    done
    [[ -n "$x" ]] || _die "XLibre installed but no Xorg server binary was found"

    # Verify dpkg knows that the XLibre package was fully configured.
    _chroot dpkg-query -W -f='${db:Status-Abbrev} ${Version}\n' xlibre \
        || _die "Cannot query the installed XLibre package in ARM64 rootfs"
    _chroot dpkg --audit || _die "dpkg reports unfinished package configuration in ARM64 rootfs"

    # Capture output before parsing it: no live grep pipeline to trigger a
    # spurious SIGPIPE, and don't mistake an ldd failure for 'no missing libs'.
    ldd_output=$(_chroot ldd "$x" 2>&1)
    ldd_status=$?
    if grep -Eq 'not found|error while loading shared libraries' <<< "$ldd_output"; then
        printf '%s\n' "$ldd_output" | tail -n 40
        _die "XLibre has unresolved shared-library dependencies on Devuan arm64"
    fi
    if (( ldd_status != 0 )); then
        printf '%s\n' "$ldd_output" | tail -n 40
        _die "Could not verify XLibre shared libraries (ldd exit ${ldd_status})"
    fi
    _ok "XLibre shared-library dependencies resolved: ${x}"

    # Xorg -version needs no real display. Capture the WHOLE output and exit
    # status first, then parse an already-complete string (no SIGPIPE race).
    ver_output=$(_chroot "$x" -version 2>&1)
    ver_status=$?
    ver_line=$(grep -im1 -E 'x[[:space:]]+server' <<< "$ver_output" || true)
    if (( ver_status == 0 )); then
        if [[ -n "$ver_line" ]]; then
            _ok "XLibre server version probe passed: ${ver_line}"
        else
            _ok "XLibre server version probe completed successfully (${x})"
            _info "Version output: $(printf '%s\n' "$ver_output" | head -n 1)"
        fi
        return 0
    fi

    # Print the REAL error so the next failure cannot be misdiagnosed as
    # merely an unexpected version banner. Preserve it in arm-build.log.
    _warn "XLibre -version exited ${ver_status}; diagnostic output:"
    printf '%s\n' "$ver_output" | tail -n 40 | sed 's/^/      /'
    if [[ "$(uname -m)" == aarch64 ]]; then
        _die "XLibre cannot execute on the native ARM64 build host"
    fi
    _warn "Cross-build on $(uname -m) (possibly WSL2/QEMU): XLibre's runtime probe is inconclusive."
    _warn "The package and shared libraries are present; continuing the image build."
    _warn "Test XLibre on the actual SBC using 'startx' before considering it validated."
}

# ═══════════════════════════════════════════════════════════════
# Optional full AlternixDE. Compiles *inside the arm64 rootfs* via
# registered QEMU (or natively when building on ARM). It uses the same
# repository layout and default clone URL as build-iso.sh. Attached example
# application sources are references only and are never substituted.
# ═══════════════════════════════════════════════════════════════
install_alternixde() {
    [[ "$WITH_ALTERNIXDE" == 1 ]] || {
        _info 'WITH_ALTERNIXDE=0: minimal Qtile session only.'
        return 0
    }
    _step 'Compiling AlternixDE from ISO-compatible source (ARM64 native binaries)'

    # ARM64 package parity with install-alternix_devuan.sh. This is the
    # required desktop/runtime set; package names are resolved by ARM64 APT,
    # never copied from an x86 package archive.
    _apt install \
        build-essential pkg-config cmake git python3 python3-pip python3-venv \
        python3-setuptools python3-setuptools-scm python3-wheel python3-dbus-fast \
        python3-cffi python3-xcffib python3-cairocffi python3-psutil \
        python3-lxml python3-yaml python3-dateutil python3-packaging python3-requests python3-pyqt5 python3-tk \
        qtbase5-dev qt5-qmake qtdeclarative5-dev libqt5svg5-dev \
        libpoppler-qt5-dev libssl-dev \
        libx11-dev libxext-dev libxi-dev libxtst-dev libxrender-dev \
        libxfixes-dev libxrandr-dev libxcomposite-dev libudev-dev \
        libpangocairo-1.0-0 libcairo2-dev libevdev-dev \
        libatspi2.0-dev at-spi2-core \
        xdg-utils x11-apps xinput x11-xserver-utils wmctrl xprintidle brightnessctl \
        xwallpaper picom redshift \
        fonts-noto-color-emoji fonts-freefont-ttf fonts-urw-base35 fonts-comfortaa \
        pulseaudio alsa-utils pavucontrol mpg123 bluez \
        gvfs gvfs-backends gvfs-fuse gvfs-daemons udisks2 pmount exfatprogs ntfs-3g \
        sqlite3 xdotool iio-sensor-proxy \
        samba ssh mobile-broadband-provider-info \
        libmbim-utils libqmi-utils modemmanager \
        synaptic aria2 zip vlc vlc-plugin-qt qt5-style-kvantum qt-style-kvantum \
        gnome-themes-extra gnome-themes-extra-data adwaita-icon-theme \
        gsettings-desktop-schemas libglib2.0-bin dconf-gsettings-backend \
        xdg-desktop-portal xdg-desktop-portal-gtk \
        aptitude timeshift tlp htop sysvinit-utils pm-utils \
        podman fuse fuse3 flatpak dbus-x11 \
        nala clamav clamav-freshclam chrony util-linux-extra pciutils usbutils

    # These packages are in the x86 installer but are hardware-, repository-
    # or architecture-dependent. Report each omission explicitly rather than
    # silently losing an application feature on ARM64.
    local optional_pkg
    for optional_pkg in \
        thermald fonts-ubuntu exfat-fuse kalk fastfetch \
        python3-pil python3-screeninfo python3-xlib \
        libcamera-ipa libcamera-tools podman-compose network-manager-gnome \
        xserver-xlibre-input-wacom \
        desktop-file-utils; do
        if _chroot apt-cache policy "$optional_pkg" 2>/dev/null | \
           awk '$1 == "Candidate:" && $2 != "(none)" { found=1 } END { exit !found }'; then
            if ! _chroot apt-get -y --no-install-recommends \
                -o Dpkg::Options::=--force-confold install "$optional_pkg"; then
                _warn "Optional ARM64 package ${optional_pkg} was available but failed to install."
            fi
        else
            _warn "No arm64 ${SUITE} package for optional x86-installer component ${optional_pkg}; skipping."
        fi
    done

    # The x86 installer treats Nala as mandatory because os-check-update uses
    # it. Verify the executable, not merely dpkg's package status.
    _chroot dpkg --configure -a ||
        _die 'dpkg could not finish configuring packages after optional ARM64 installs'
    _chroot apt-get -y --no-install-recommends -f install ||
        _die 'APT dependency repair failed after optional ARM64 package installs'

    # Install local packages directly from the selected AlternixDE checkout.
    # IMPORTANT: this runs before the source tree is copied into
    # ${MNT}/tmp/alternixde-src, so read from ALT_SRC/installers here.
    # Never try to install an x86 package into the ARM64 image.
    local deb deb_arch deb_package deb_dir="${ALT_SRC}/installers"
    local local_touchegg_installed=0
    if [[ -d "$deb_dir" ]]; then
        shopt -s nullglob
        local local_debs=( "$deb_dir"/*.deb )
        shopt -u nullglob

        for deb in "${local_debs[@]}"; do
            if ! deb_arch=$(dpkg-deb -f "$deb" Architecture 2>/dev/null); then
                _warn "Could not read package architecture; skipping $(basename "$deb")."
                continue
            fi
            deb_package=$(dpkg-deb -f "$deb" Package 2>/dev/null || true)

            case "$deb_arch" in
                arm64|all)
                    install -D -m 0644 "$deb" "${MNT}/tmp/alternix-arm-debs/$(basename "$deb")"
                    _info "Installing local ARM-compatible package: $(basename "$deb") [${deb_arch}]"
                    _chroot apt-get install -y --no-install-recommends \
                        "/tmp/alternix-arm-debs/$(basename "$deb")" ||
                        _die "ARM-compatible local package failed: $(basename "$deb")"
                    if [[ "$deb_package" == touchegg ]]; then
                        local_touchegg_installed=1
                    fi
                    ;;
                amd64|i386)
                    _warn "Skipping x86-only local package $(basename "$deb") (Architecture: ${deb_arch})."
                    ;;
                *)
                    _warn "Skipping local package $(basename "$deb") with unsupported architecture: ${deb_arch}."
                    ;;
            esac
        done
    else
        _info "No local installers directory at ${deb_dir}."
    fi

    # Prefer the architecture-matched local Touchegg package supplied with
    # AlternixDE. Use the Devuan ARM64 package only when no local Touchegg
    # package was installed from that directory.
    if [[ "$local_touchegg_installed" == 0 ]]; then
        if _chroot apt-cache policy touchegg 2>/dev/null | \
           awk '$1 == "Candidate:" && $2 != "(none)" { found=1 } END { exit !found }'; then
            if _chroot apt-get -y --no-install-recommends \
                -o Dpkg::Options::=--force-confold install touchegg; then
                local_touchegg_installed=1
                _ok 'Installed Touchegg from the Devuan ARM64 package repository (no local ARM64 package was supplied).'
            else
                _warn 'Touchegg was not installed: local package install and Devuan repository fallback both failed.'
            fi
        else
            _warn 'No local ARM64 Touchegg package or Devuan ARM64 repository candidate was available.'
        fi
    fi

    if [[ "$local_touchegg_installed" == 1 ]]; then
        [[ -x "${MNT}/usr/bin/touchegg" ]] ||
            _die 'Touchegg package was selected but /usr/bin/touchegg is missing from the ARM64 image.'
        _ok 'Touchegg executable is present in the ARM64 image.'
    fi

    # Upstream x86 setup installs Starship and Brave. Install Starship from
    # Devuan when a native ARM64 candidate exists; do not run a remote shell
    # installer or silently substitute an x86 browser binary.
    if _chroot apt-cache policy starship 2>/dev/null | \
       awk '$1 == "Candidate:" && $2 != "(none)" { found=1 } END { exit !found }'; then
        _apt install starship
        [[ -x "${MNT}/usr/bin/starship" || -x "${MNT}/usr/local/bin/starship" ]] ||
            _die 'Starship package installed without a usable ARM64 executable'
    else
        _warn 'Starship has no Devuan Excalibur ARM64 package candidate; bash prompt integration is not installed.'
    fi
    # Brave's official repository explicitly publishes arm64 packages. Add
    # the signed repository with an architecture restriction instead of
    # running the x86 installer or downloading an unverified browser binary.
    install -d -m 0755 "${MNT}/usr/share/keyrings" "${MNT}/etc/apt/sources.list.d"
    curl -fsSL https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg \
        -o "${MNT}/usr/share/keyrings/brave-browser-archive-keyring.gpg" ||
        _die 'Could not download Brave APT signing key'
    chmod 0644 "${MNT}/usr/share/keyrings/brave-browser-archive-keyring.gpg"
    cat > "${MNT}/etc/apt/sources.list.d/brave-browser-release.sources" <<'BRAVE_SOURCES'
Types: deb
URIs: https://brave-browser-apt-release.s3.brave.com
Suites: stable
Components: main
Architectures: arm64
Signed-By: /usr/share/keyrings/brave-browser-archive-keyring.gpg
BRAVE_SOURCES
    _apt update
    _apt install brave-browser

    # Brave's ARM64 Debian package can expose its browser binary under a
    # package-specific path/name. Resolve the executable from the installed
    # package manifest rather than assuming /usr/bin/brave-browser exists.
    # Keep /usr/bin/brave-browser as the stable command used by all existing
    # WebApp desktop entries and game launchers.
    local brave_files brave_candidate brave_executable="" brave_link_target=""
    brave_files=$(_chroot dpkg-query -L brave-browser 2>/dev/null) ||
        _die 'Brave ARM64 package is installed but its file manifest cannot be read'
    while IFS= read -r brave_candidate; do
        case "${brave_candidate##*/}" in
            brave|brave-browser|brave-browser-stable)
                if [[ -x "${MNT}${brave_candidate}" && ! -d "${MNT}${brave_candidate}" ]]; then
                    brave_executable="$brave_candidate"
                    [[ "$brave_executable" == /usr/bin/brave-browser ]] && break
                fi
                ;;
        esac
    done <<< "$brave_files"

    [[ -n "$brave_executable" ]] ||
        _die 'Brave ARM64 package contains no executable browser binary (checked its dpkg file manifest)'
    if [[ "$brave_executable" != /usr/bin/brave-browser ]]; then
        install -d -m 0755 "${MNT}/usr/bin"
        # Use a relative link: an absolute /opt/... symlink would be
        # interpreted against the BUILD HOST root when checked outside chroot.
        brave_link_target=$(realpath --relative-to="${MNT}/usr/bin" "${MNT}${brave_executable}") ||
            _die "Could not resolve Brave package executable path: ${brave_executable}"
        ln -sfn "$brave_link_target" "${MNT}/usr/bin/brave-browser" ||
            _die "Could not create /usr/bin/brave-browser -> ${brave_link_target}"
    fi
    [[ -x "${MNT}/usr/bin/brave-browser" && ! -d "${MNT}/usr/bin/brave-browser" ]] ||
        _die 'Brave ARM64 launcher /usr/bin/brave-browser is missing or not executable after resolution'
    BRAVE_INSTALLED=1
    _ok "Brave ARM64 executable resolved: ${brave_executable}; stable launcher /usr/bin/brave-browser is executable."
    # The x86 installer installs Bauh through pip. Keep it isolated from the
    # target system Python and use ARM64-native wheels/source distributions.
    if _chroot python3 -m venv --system-site-packages /opt/alternix/bauh-venv; then
        if _chroot /opt/alternix/bauh-venv/bin/pip install --no-cache-dir bauh &&
           [[ -x "${MNT}/opt/alternix/bauh-venv/bin/bauh" ]]; then
            cat > "${MNT}/usr/local/bin/bauh" <<'BAUH_WRAPPER'
#!/bin/sh
exec /opt/alternix/bauh-venv/bin/bauh "$@"
BAUH_WRAPPER
            chmod 0755 "${MNT}/usr/local/bin/bauh"
            cat > "${MNT}/usr/share/applications/bauh.desktop" <<'BAUH_DESKTOP'
[Desktop Entry]
Type=Application
Name=Apps (bauh)
Comment=Application Manager
Exec=bauh
Icon=bauh
Categories=System;
BAUH_DESKTOP
        else
            _warn 'Bauh pip installation failed on ARM64; its launcher will not be created.'
            rm -rf "${MNT}/opt/alternix/bauh-venv"
        fi
    else
        _warn 'Could not create the optional ARM64 Bauh environment.'
    fi
    _warn 'Optional Flatpak application groups are not preinstalled in the non-interactive SBC image.'
    _info 'ARM CPU frequency scaling uses the kernel CPUFreq governor at boot (ondemand, with schedutil fallback). TLP remains available for device-level power management; no competing CPU governor daemon is installed.'

    _chroot /bin/sh -c 'command -v nala >/dev/null 2>&1' ||
        _die 'Nala is required by System Update but is missing on ARM64'
    _chroot nala --version >/dev/null 2>&1 ||
        _die 'Nala is installed but cannot execute on ARM64'

    # Keep the image's no-xterm policy aligned with the x86 installer.
    mkdir -p "${MNT}/etc/apt/preferences.d"
    cat > "${MNT}/etc/apt/preferences.d/alternix-no-xterm.pref" <<'EOF'
Package: xterm
Pin: version *
Pin-Priority: -1
EOF

    # Fetch the exact pinned source releases on the BUILD HOST. A DNS failure
    # inside the emulated ARM chroot must not be misreported by pip as a missing
    # PyPI release. Source distributions are architecture-neutral inputs;
    # pip builds/installs them under the ARM64 interpreter in the target root.
    local qtile_dist_dir
    [[ -s "$QTILE_SDIST_PATH" && -s "$QTILE_EXTRAS_WHEEL_PATH" ]] ||
        _die 'Pinned Qtile source archives were not prefetched on the build host'
    qtile_dist_dir="${MNT}/tmp/alternix-qtile-sdists"
    install -d -m 0755 "$qtile_dist_dir"
    install -m 0644 "$QTILE_SDIST_PATH" "$QTILE_EXTRAS_WHEEL_PATH" "$qtile_dist_dir/" ||
        _die 'Could not stage verified Qtile source distributions into the ARM64 rootfs'

    # Keep Devuan's compiled X11/XCB dependencies available, but install the
    # upstream Qtile and Qtile-Extras versions into an isolated venv. All
    # source files are staged locally and pip is forced offline; --no-build-
    # isolation uses the target's APT-installed setuptools/setuptools-scm,
    # wheel and native Python dependencies. dbus-fast is supplied by APT.
    _chroot python3 -m venv --system-site-packages /opt/alternix/qtile-venv ||
        _die 'Could not create ARM64 Qtile Python environment'
    _step "Installing actual Qtile ${QTILE_VERSION} executable for ARM64 (offline from verified source)"
    if ! _chroot /opt/alternix/qtile-venv/bin/pip install --no-cache-dir \
        --no-index --no-deps --no-build-isolation --ignore-installed \
        "/tmp/alternix-qtile-sdists/$(basename "$QTILE_SDIST_PATH")" \
        >"${MNT}/var/log/alternix-qtile-install.log" 2>&1; then
        tail -n 45 "${MNT}/var/log/alternix-qtile-install.log" || :
        _die "ARM64 Qtile ${QTILE_VERSION} offline source installation failed; see build log above"
    fi
    if ! _chroot /opt/alternix/qtile-venv/bin/pip install --no-cache-dir \
        --no-index --no-deps \
        "/tmp/alternix-qtile-sdists/$(basename "$QTILE_EXTRAS_WHEEL_PATH")" \
        >"${MNT}/var/log/alternix-qtile-extras-install.log" 2>&1; then
        tail -n 45 "${MNT}/var/log/alternix-qtile-extras-install.log" || :
        _die "Qtile-Extras ${QTILE_VERSION} offline source installation failed; see build log above"
    fi
    _chroot /opt/alternix/qtile-venv/bin/python -c 'import dbus_fast' ||
        _die 'The ARM64 python3-dbus-fast APT package is not importable in the Qtile environment'

    # Verify the command (NOT just 'import libqtile'): a Python module can be
    # importable from /usr/lib even when the venv executable does not exist.
    local qtile_bin="${MNT}/opt/alternix/qtile-venv/bin/qtile"
    [[ -f "$qtile_bin" && -x "$qtile_bin" ]] ||
        _die "Qtile Python modules installed but executable is missing: /opt/alternix/qtile-venv/bin/qtile"
    if ! _chroot /opt/alternix/qtile-venv/bin/python -c \
        'import libqtile, qtile_extras, dbus_fast; from libqtile.backend.x11 import core' \
        >"${MNT}/var/log/alternix-qtile-import-check.log" 2>&1; then
        tail -n 35 "${MNT}/var/log/alternix-qtile-import-check.log"
        _die 'Qtile/X11 Python modules failed to import in the ARM64 environment'
    fi
    if ! _chroot /opt/alternix/qtile-venv/bin/qtile --help \
        >"${MNT}/var/log/alternix-qtile-cli-check.log" 2>&1; then
        tail -n 35 "${MNT}/var/log/alternix-qtile-cli-check.log"
        _die 'Qtile command-line executable cannot run on ARM64; refusing to produce a broken image'
    fi
    _ok "ARM64 Qtile ${QTILE_VERSION} command-line executable verified"
    _chroot /usr/bin/qtile --help >"${MNT}/var/log/alternix-system-qtile-check.log" 2>&1 || {
        tail -n 25 "${MNT}/var/log/alternix-system-qtile-check.log" || :
        _warn 'The distro Qtile executable is not usable as a second runtime fallback.'
    }

    # Only link the system-visible entry points once the target exists.
    ln -sfn /opt/alternix/qtile-venv/bin/qtile "${MNT}/usr/local/bin/qtile"
    mkdir -p "${MNT}/usr/lib/udev"
    ln -sfn /opt/alternix/qtile-venv/bin/qtile "${MNT}/usr/lib/udev/qtile"

    mkdir -p "${MNT}/tmp/alternixde-src" \
        "${MNT}/etc/skel/.config/Alternix" \
        "${MNT}/etc/skel/.config/qtile" \
        "${MNT}/etc/skel/.local/share/applications" \
        "${MNT}/usr/share/icons/hicolor/64x64/apps" \
        "${MNT}/usr/local/share/fonts/alternix" \
        "${MNT}/usr/share/alternix/auth"

    # Stage the same Alternix/ tree as the ISO builder, without its .git
    # metadata or precompiled host-architecture binaries. Ignore optional
    # missing folders rather than failing an otherwise valid image build.
    local sources=(apps configs scripts)
    local opt
    for opt in icons wallpapers sounds fonts themes extras installers; do
        [[ ! -d "$ALT_SRC/$opt" ]] || sources+=("$opt")
    done
    (cd "$ALT_SRC" && tar --exclude='./.git' --exclude='*/.git' \
        --exclude='*.o' --exclude='*.so' --exclude='__pycache__' \
        -cf - "${sources[@]}") | \
        (cd "${MNT}/tmp/alternixde-src" && tar -xf -) ||
        _die 'Could not stage AlternixDE source for ARM64 compilation'

    # osm-powerd.cpp is an AlternixDE application source, staged with the
    # rest of apps/ above and compiled from that checkout below. Keep the
    # AlternixOS builder independent of AlternixDE's source-file location.

    mkdir -p "${MNT}/tmp/rounded-corners-src" "${MNT}/tmp/fetch-src"
    (cd "$ROUNDED_SRC" && tar --exclude='./.git' --exclude='*/.git' -cf - .) | \
        (cd "${MNT}/tmp/rounded-corners-src" && tar -xf -) ||
        _die 'Could not stage Rounded Corners source'
    (cd "$FETCH_SRC" && tar --exclude='./.git' --exclude='*/.git' -cf - .) | \
        (cd "${MNT}/tmp/fetch-src" && tar -xf -) ||
        _die 'Could not stage fetch source'

    # Native config, scripts, wallpaper and UI assets are architecture-neutral.
    cp -a "${MNT}/tmp/alternixde-src/configs/." "${MNT}/etc/skel/.config/" ||
        _die 'Copy of desktop configuration failed'
    install -m 0644 "${MNT}/tmp/alternixde-src/configs/.alacritty.toml" \
        "${MNT}/etc/skel/.alacritty.toml" ||
        _die 'Could not install the Alternix Alacritty configuration'
    # Keep packaged program resources as shared, read-only files. useradd -m
    # would otherwise copy every script, wallpaper and sound separately onto
    # the slow Pi 3 SD card during first start. The historical ~/.config paths
    # still resolve through symlinks, without copying megabytes per user.
    mkdir -p "${MNT}/usr/share/alternix"
    cp -a "${MNT}/tmp/alternixde-src/scripts" \
        "${MNT}/usr/share/alternix/scripts"
    ln -sfn /usr/share/alternix/scripts \
        "${MNT}/etc/skel/.config/Alternix/scripts"
    mkdir -p "${MNT}/etc/skel/.local/bin"
    install -m 0755 \
        "${MNT}/usr/share/alternix/scripts/alternix-touchscroll.py" \
        "${MNT}/etc/skel/.local/bin/alternix-touchscroll.py"
    local input_script
    for input_script in alternix-rotate-monitor.sh alternix-rotate-setup.sh \
                        alternix-rotate-toggle.sh alternix-stylus-apply.sh \
                        alternix-audio-fix.sh alternix-waydroid-session alternix-exe; do
        if [[ -f "${MNT}/usr/share/alternix/scripts/$input_script" ]]; then
            chmod 0755 "${MNT}/usr/share/alternix/scripts/$input_script"
        fi
    done
    install -m 0755 \
        "${MNT}/usr/share/alternix/scripts/alternix-waydroid-session" \
        "${MNT}/usr/local/bin/alternix-waydroid-session"
    install -m 0755 \
        "${MNT}/usr/share/alternix/scripts/alternix-exe" \
        "${MNT}/usr/local/bin/alternix-exe"
    install -m 0755 \
        "${MNT}/usr/share/alternix/scripts/alternix-audio-fix.sh" \
        "${MNT}/usr/local/bin/alternix-audio-fix.sh"
    # Broad audio/firmware provisioning is explicitly safe in an image chroot:
    # this mode does not probe the x86 build host or alter a user's session.
    # CM4-family targets retain the normal audio packages and manual utility,
    # but skip automatic provisioning because their carrier determines audio.
    if board_requires_audio_provisioning; then
        _chroot /bin/bash /usr/share/alternix/scripts/alternix-audio-fix.sh --image-prep ||
            _warn 'Alternix audio image preparation reported unavailable firmware packages; see /var/log/alternix/audio-*.log.'
    else
        _info "Skipping automatic audio image provisioning for ${BOARD_NAME}; provisioning is disabled for SBC images."
    fi
    # Create symlinks to individual bundled assets, not read-only directory
    # symlinks: users can still add their own wallpapers and UI sounds to the
    # familiar personal folders without copying the bundled binary contents.
    link_shared_assets() {
        local source_root="$1" user_root="$2" target_root="$3"
        local file relative
        mkdir -p "$user_root"
        while IFS= read -r -d '' file; do
            relative="${file#"$source_root"/}"
            mkdir -p "$user_root/$(dirname "$relative")"
            ln -sfn "$target_root/$relative" "$user_root/$relative"
        done < <(find "$source_root" \( -type f -o -type l \) -print0)
    }
    for source_dir in sounds wallpapers fonts icons extras; do
        [[ -d "${MNT}/tmp/alternixde-src/${source_dir}" ]] || continue
        case "$source_dir" in
            sounds)
                cp -a "${MNT}/tmp/alternixde-src/sounds" \
                    "${MNT}/usr/share/alternix/sounds"
                link_shared_assets "${MNT}/usr/share/alternix/sounds" \
                    "${MNT}/etc/skel/.config/Alternix/sounds" \
                    /usr/share/alternix/sounds ;;
            wallpapers)
                cp -a "${MNT}/tmp/alternixde-src/wallpapers" \
                    "${MNT}/usr/share/alternix/wallpapers"
                link_shared_assets "${MNT}/usr/share/alternix/wallpapers" \
                    "${MNT}/etc/skel/Pictures/wallpapers" \
                    /usr/share/alternix/wallpapers ;;
            fonts) cp -a "${MNT}/tmp/alternixde-src/fonts/." \
                "${MNT}/usr/local/share/fonts/alternix/" ;;
            icons)
                find "${MNT}/tmp/alternixde-src/icons" -maxdepth 1 -type f \
                    -name '*.png' -exec cp -t \
                    "${MNT}/usr/share/icons/hicolor/64x64/apps" {} + ;;
            extras)
                cp -a "${MNT}/tmp/alternixde-src/extras" \
                    "${MNT}/usr/share/alternix/extras"
                ln -sfn /usr/share/alternix/extras "${MNT}/etc/skel/extras" ;;
        esac
    done

    # Match the x86 installer: keep a system copy and seed /etc/skel so
    # first-run account creation receives ~/Alternix/version without network.
    install -D -m 0644 "$OS_SRC/version" "${MNT}/usr/share/alternix/os-version"
    install -D -m 0644 "$OS_SRC/version" "${MNT}/etc/skel/Alternix/version"
    cat > "${MNT}/etc/profile.d/alternixos-version.sh" <<'ALT_OS_VERSION_PROFILE'
#!/bin/sh
ALT_OS_VERSION_FILE=/usr/share/alternix/os-version
if [ "$(id -u 2>/dev/null)" != 0 ] && [ -n "${HOME:-}" ] && \
   [ -d "$HOME" ] && [ -s "$ALT_OS_VERSION_FILE" ] && \
   [ ! -e "$HOME/Alternix/version" ] && [ ! -L "$HOME/Alternix/version" ]; then
    ( umask 022
      mkdir -p -- "$HOME/Alternix" &&
      cp -n -- "$ALT_OS_VERSION_FILE" "$HOME/Alternix/version"
    ) 2>/dev/null || :
fi
unset ALT_OS_VERSION_FILE
ALT_OS_VERSION_PROFILE
    chmod 0644 "${MNT}/etc/profile.d/alternixos-version.sh"

    # AlternixOS's repository-owned Starship prompt profile. Do not create
    # an init hook when no ARM64 Starship package was available.
    if [[ -n "$OS_SRC" && -s "$OS_SRC/starship.toml" ]] && \
       [[ -x "${MNT}/usr/bin/starship" || -x "${MNT}/usr/local/bin/starship" ]]; then
        install -D -m 0644 "$OS_SRC/starship.toml" \
            "${MNT}/etc/skel/.config/starship.toml"
        touch "${MNT}/etc/skel/.bashrc"
        if ! grep -Fq 'eval "$(starship init bash)"' "${MNT}/etc/skel/.bashrc"; then
            printf '\neval "$(starship init bash)"\n' >> "${MNT}/etc/skel/.bashrc"
        fi
    fi

    # Unified AlternixDark theme used by Qt5/Kvantum and legacy GTK2.
    local theme_root="${MNT}/tmp/alternixde-src/themes/unified"
    if [[ -d "$theme_root" ]]; then
        install -D -m 0644 "$theme_root/Kvantum/AlternixDark/AlternixDark.svg" \
            "${MNT}/usr/share/Kvantum/AlternixDark/AlternixDark.svg"
        install -D -m 0644 "$theme_root/Kvantum/AlternixDark/AlternixDark.kvconfig" \
            "${MNT}/usr/share/Kvantum/AlternixDark/AlternixDark.kvconfig"
        install -D -m 0644 "$theme_root/gtk-2.0/AlternixDark/gtkrc" \
            "${MNT}/usr/share/themes/AlternixDark/gtk-2.0/gtkrc"
        mkdir -p "${MNT}/usr/share/glib-2.0/schemas"
        cat > "${MNT}/usr/share/glib-2.0/schemas/90_alternix-unified-dark.gschema.override" <<'ALT_DARK_GSETTINGS'
[org.gnome.desktop.interface]
gtk-theme='Adwaita-dark'
color-scheme='prefer-dark'
ALT_DARK_GSETTINGS
        _chroot glib-compile-schemas /usr/share/glib-2.0/schemas ||
            _warn 'Could not compile the unified dark-theme GSettings schema.'
        mkdir -p "${MNT}/etc/profile.d"
        cat > "${MNT}/etc/profile.d/alternix-unified-dark.sh" <<'ALT_DARK_PROFILE'
unset GTK_THEME
export QT_STYLE_OVERRIDE=kvantum
ALT_DARK_PROFILE
        chmod 0644 "${MNT}/etc/profile.d/alternix-unified-dark.sh"

        python3 - "${MNT}/etc/skel" <<'ALT_UNIFIED_THEME_USER_CONFIG'
import re
import sys
from pathlib import Path

home = Path(sys.argv[1])

def save(path, data):
    if path.is_symlink():
        raise RuntimeError(f"Refusing to overwrite symlinked appearance config: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists() or path.read_text(encoding="utf-8") != data:
        path.write_text(data, encoding="utf-8")
    path.chmod(0o644)

def set_ini(path, section, keys, suppress_app_exceptions=False):
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True) if path.is_file() else []
    result, active, seen, done = [], None, False, set()
    def finish():
        for key, value in keys.items():
            if key not in done:
                result.append(f"{key}={value}\n")
                done.add(key)
    for line in lines:
        header = re.match(r"^\s*\[([^]]+)\]\s*$", line)
        if header:
            if active == section:
                finish()
            active = header.group(1).strip()
            seen |= active == section
            result.append(line)
            continue
        if suppress_app_exceptions and active == "Applications":
            if line.strip() and not line.lstrip().startswith(("#", ";")):
                result.append("# Alternix unified dark (former app rule): " + line)
                continue
        if active == section:
            match = re.match(r"^\s*([A-Za-z0-9_.-]+)\s*=", line)
            if match and match.group(1) in keys:
                key = match.group(1)
                if key not in done:
                    result.append(f"{key}={keys[key]}\n")
                    done.add(key)
                continue
        result.append(line)
    if active == section:
        finish()
    if not seen:
        if result and not result[-1].endswith("\n"):
            result[-1] += "\n"
        result.append(f"\n[{section}]\n")
        finish()
    save(path, "".join(result))

def gtk2(path):
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True) if path.is_file() else []
    result, found = [], False
    for line in lines:
        if re.match(r"^\s*gtk-theme-name\s*=", line):
            if not found:
                result.append('gtk-theme-name="AlternixDark"\n')
            found = True
        else:
            result.append(line)
    if not found:
        result.append('gtk-theme-name="AlternixDark"\n')
    save(path, "".join(result))

def legacy_css(path):
    if not path.is_file() or path.is_symlink():
        return
    css = path.read_text(encoding="utf-8")
    old = r"^\s*\*\s*\{\s*background-color:\s*rgb\(40,\s*40,\s*40\);\s*color:\s*white;\s*font-size:\s*\d+px;\s*\}\s*$"
    if re.fullmatch(old, css, re.I | re.S):
        path.unlink()

set_ini(home/".config/Kvantum/kvantum.kvconfig", "General", {"theme": "AlternixDark"}, True)
for version in ("gtk-3.0", "gtk-4.0"):
    set_ini(home/f".config/{version}/settings.ini", "Settings",
            {"gtk-theme-name": "Adwaita-dark", "gtk-application-prefer-dark-theme": "1"})
gtk2(home/".gtkrc-2.0")
legacy_css(home/".config/gtk-3.0/gtk.css")
set_ini(home/".config/vlc/vlcrc", "core", {"intf": "qt"})
set_ini(home/".config/vlc/vlcrc", "qt",
        {"qt-video-autoresize": "0", "embedded-video": "1", "qt-minimal-view": "0"})
set_ini(home/".config/vlc/vlc-qt-interface.conf", "MainWindow", {"QtStyle": "kvantum"})
for version in ("qt5ct", "qt6ct"):
    path = home/f".config/{version}/{version}.conf"
    if path.exists():
        set_ini(path, "Appearance", {"style": "kvantum"})
print("[Theme] Kvantum, GTK3/4, GTK2 and VLC preferences seeded without discarding unrelated settings.")
ALT_UNIFIED_THEME_USER_CONFIG
        [[ $? -eq 0 ]] || _die 'Could not seed the unified AlternixDark appearance preferences.'
    else
        _die 'Unified AlternixDark theme sources were not staged.'
    fi

    # Same initial X11 input/rotation restoration as the x86 installer,
    # but Qtile is system-installed rather than duplicated in every home.
    mkdir -p "${MNT}/etc/alternix"
    if [[ "$WITH_WAVESHARE_625" == 1 ]]; then
        : > "${MNT}/etc/alternix/waveshare-625-enabled"
    else
        rm -f "${MNT}/etc/alternix/waveshare-625-enabled"
    fi
    cat > "${MNT}/etc/skel/.xinitrc" <<'EOF'
#!/bin/sh
[ ! -s "$HOME/.Xresources" ] || xrdb -merge "$HOME/.Xresources"
# The Waveshare panel is an embedded display, not a desktop monitor that
# should enter X11 DPMS standby. Disable X screen blanking/DPMS before Qtile.
if [ -e /etc/alternix/waveshare-625-enabled ]; then
    mkdir -p "$HOME/.cache/Alternix"
    if command -v xset >/dev/null 2>&1; then
        xset s off >/dev/null 2>&1 || :
        xset s noblank >/dev/null 2>&1 || :
        xset -dpms >/dev/null 2>&1 || :
        xset q > "$HOME/.cache/Alternix/waveshare-xset.log" 2>&1 || :
    fi
    if command -v xrandr >/dev/null 2>&1; then
        # Preserve the real output/modes/transform for diagnosing any Qtile
        # placement offset. Do not force a mode or rotation without this data.
        xrandr --verbose > "$HOME/.cache/Alternix/waveshare-xrandr.log" 2>&1 || :
    fi
    if command -v xinput >/dev/null 2>&1; then
        xinput --list --short > "$HOME/.cache/Alternix/waveshare-xinput.log" 2>&1 || :
    fi
    # Alternix's optional auto-rotation hook runs shortly after the session
    # starts. Capture the resulting geometry as well as the initial geometry.
    (sleep 5; xrandr --verbose > "$HOME/.cache/Alternix/waveshare-xrandr-after-startup.log" 2>&1 || :; \
     xinput --list --short > "$HOME/.cache/Alternix/waveshare-xinput-after-startup.log" 2>&1 || :) &
fi
ALT_INPUT_LOGIN_DIR="$HOME/.config/Alternix/scripts"
if [ -s "$HOME/.config/Alternix/stylus.conf" ] && \
   [ -x "$ALT_INPUT_LOGIN_DIR/alternix-stylus-apply.sh" ]; then
    (sleep 1; /bin/bash "$ALT_INPUT_LOGIN_DIR/alternix-stylus-apply.sh" apply) >/dev/null 2>&1 &
fi
if [ -x "$ALT_INPUT_LOGIN_DIR/alternix-rotate-toggle.sh" ]; then
    if [ -f "$HOME/.config/autostart/alternix-auto-rotate.desktop" ]; then
        touch "$HOME/.config/Alternix/rotate-autostart-migrated"
        (sleep 1; /bin/bash "$ALT_INPUT_LOGIN_DIR/alternix-rotate-toggle.sh" on --startup) >/dev/null 2>&1 &
    elif [ ! -e "$HOME/.config/Alternix/rotate-autostart-migrated" ] && \
         grep -Eq '^display_auto_rotate=true[[:space:]]*$' \
            "$HOME/.config/Alternix/osm-settings.conf" 2>/dev/null; then
        touch "$HOME/.config/Alternix/rotate-autostart-migrated"
        (sleep 1; /bin/bash "$ALT_INPUT_LOGIN_DIR/alternix-rotate-toggle.sh" on) >/dev/null 2>&1 &
    fi
fi
# First-login security and Welcome are started by Qtile's startup hook,
# after D-Bus is available. The helper waits for osm-lockd's successful
# unlock marker before showing the password-backed setup terminal or Welcome.
unset GTK_THEME
export QT_STYLE_OVERRIDE=kvantum
# D-Bus must wrap the entire window-manager session, including any
# fallback attempt. Otherwise widgets, notifications and authentication
# lose their session bus on the Raspberry Pi.
exec dbus-launch --exit-with-session /usr/local/bin/alternix-qtile-session
EOF
    chmod 0755 "${MNT}/etc/skel/.xinitrc"
    # Rootless Xorg/XLibre uses the caller's real console VT through elogind.
    # Keep the controlling tty while the server starts; do not run as root.
    cat > "${MNT}/etc/skel/.xserverrc" <<'ALT_XSERVER'
#!/bin/sh
server=/usr/bin/Xorg
[ ! -x /usr/bin/X ] || server=/usr/bin/X
exec "$server" -nolisten tcp -keeptty "$@"
ALT_XSERVER
    chmod 0755 "${MNT}/etc/skel/.xserverrc"
    cat > "${MNT}/usr/local/bin/alternix-qtile-session" <<'EOF'
#!/bin/sh
# Desktop session diagnostics: Qtile's 127 means an executable/interpreter
# or a command it invokes could not run. Keep the actual stderr and test
# both independent Qtile installations before blaming the X server.
venv=/opt/alternix/qtile-venv/bin/qtile
safe=/usr/share/alternix/qtile-safe.py
config=${XDG_CONFIG_HOME:-$HOME/.config}/qtile/config.py
logdir=$HOME/.cache/Alternix
mkdir -p "$logdir"
log=$logdir/qtile-session.log
{
    printf '
===== Qtile startup: %s =====
' "$(date -Is)"
    printf 'DISPLAY=%s XDG_RUNTIME_DIR=%s
' "${DISPLAY:-missing}" "${XDG_RUNTIME_DIR:-missing}"
    printf 'Qtile venv: '; ls -l "$venv" 2>&1 || :
    printf 'Qtile Python: '; ls -l /opt/alternix/qtile-venv/bin/python3 2>&1 || :
    printf 'D-Bus: %s
' "${DBUS_SESSION_BUS_ADDRESS:-missing}"
    printf 'Qtile config: '; ls -l "$config" 2>&1 || :
} >> "$log"

run_qtile() {
    label=$1
    shift
    printf 'AlternixOS: starting %s
' "$label" | tee -a "$log" >&2
    "$@" 2>&1 | tee -a "$log"
    rc=${PIPESTATUS:-}   # POSIX sh does not have PIPESTATUS; use a subshell below instead
}

# Use plain redirection rather than a pipe: this preserves Qtile's TRUE exit
# status, including 127, and ensures all errors appear in startx.log too.
launch() {
    label=$1
    shift
    echo "AlternixOS: $label" | tee -a "$log" >&2
    "$@" >> "$log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "AlternixOS: $label exited $rc; last diagnostics:" >&2
        tail -n 35 "$log" >&2
    fi
    return "$rc"
}

if [ -x "$venv" ]; then
    if [ -s "$config" ] && launch 'checking repository Qtile config' "$venv" check -c "$config"; then
        launch 'repository Qtile session' "$venv" start -b x11 && exit 0
    else
        echo 'AlternixOS: using safe config because the repository config did not validate.' >&2
    fi
    launch 'venv Qtile safe session' "$venv" start -b x11 -c "$safe" && exit 0
else
    echo "AlternixOS: missing or non-executable Qtile venv binary: $venv" >&2
fi

# The apt Qtile executable is a separate installation; unlike retrying the
# same venv a third time, it can recover from a broken Python environment.
if [ -x /usr/bin/qtile ]; then
    launch 'Devuan Qtile safe session' /usr/bin/qtile start -b x11 -c "$safe" && exit 0
fi
echo 'AlternixOS: all Qtile sessions failed. Read ~/.cache/Alternix/qtile-session.log.' >&2
exit 1
EOF
    chmod 0755 "${MNT}/usr/local/bin/alternix-qtile-session"
    _chroot /usr/bin/python3 -m py_compile /etc/skel/.config/qtile/config.py ||
        _die 'AlternixDE Qtile configuration has a Python syntax error'
    cat > "${MNT}/usr/share/alternix/qtile-safe.py" <<'ALT_QTILE_SAFE'
"""Safe ARM64 Qtile session; used only if the repository config cannot start."""
from libqtile import bar, layout, widget
from libqtile.config import Group, Key, Screen
from libqtile.lazy import lazy
mod = "mod4"
terminal = "alacritty"
keys = [Key([mod], "Return", lazy.spawn(terminal)),
        Key([mod, "control"], "r", lazy.reload_config())]
groups = [Group(str(n)) for n in range(1, 5)]
layouts = [layout.Columns(), layout.Max()]
widget_defaults = dict(font="sans", fontsize=12, padding=4)
extension_defaults = widget_defaults.copy()
screens = [Screen(top=bar.Bar([widget.TextBox("AlternixOS safe session"),
                               widget.GroupBox(), widget.WindowName(),
                               widget.Clock(format="%H:%M")], 28))]
ALT_QTILE_SAFE
    chmod 0644 "${MNT}/usr/share/alternix/qtile-safe.py"
    if ! _chroot /opt/alternix/qtile-venv/bin/qtile check -c \
            /usr/share/alternix/qtile-safe.py \
            >"${MNT}/var/log/alternix-qtile-safe-check.log" 2>&1; then
        tail -n 35 "${MNT}/var/log/alternix-qtile-safe-check.log"
        _die 'Even the minimal Qtile fallback configuration failed validation; refusing to ship an unusable desktop'
    fi
    # Importing the config (rather than only py_compile) finds missing
    # Python modules or outdated API names while still in the build stage.
    if ! _chroot /opt/alternix/qtile-venv/bin/qtile check -c \
            /etc/skel/.config/qtile/config.py \
            >"${MNT}/var/log/alternix-qtile-build-check.log" 2>&1; then
        _warn 'The repository Qtile config did not pass qtile check; safe configuration will be available at boot.'
        tail -n 25 "${MNT}/var/log/alternix-qtile-build-check.log"
    fi

    # areofyl/fetch is a single-file C terminal application; build it inside
    # the arm64 root so the result can never be an x86 host executable.
    _chroot /bin/bash -c 'make -C /tmp/fetch-src && make -C /tmp/fetch-src test && make -C /tmp/fetch-src install' ||
        _die 'ARM64 compilation/tests/installation of areofyl/fetch failed'
    [[ -x "${MNT}/usr/local/bin/fetch" ]] ||
        _die 'fetch Makefile completed without installing /usr/local/bin/fetch'

    # Run the upstream Rounded Corners installer in its documented image
    # prebuild mode. It writes /root templates only; copy those into /etc/skel
    # so each real user gets their own settings and XDG shortcuts on first login.
    _chroot /usr/bin/env ALTERNIX_ISO_PREBUILD=1 TARGET_USER=root HOME=/root \
        /bin/bash /tmp/rounded-corners-src/install_corners.sh ||
        _die 'Rounded Corners image prebuild failed'
    [[ -x "${MNT}/usr/bin/rounded_corners" ]] ||
        _die 'Rounded Corners installer did not install /usr/bin/rounded_corners'
    mkdir -p "${MNT}/etc/skel/.config/autostart" \
        "${MNT}/etc/skel/.local/share/applications"
    [[ -s "${MNT}/root/.config/autostart/rounded_corners.desktop" ]] ||
        _die 'Rounded Corners did not generate its autostart entry'
    [[ -s "${MNT}/root/.local/share/applications/rounded_corners.desktop" ]] ||
        _die 'Rounded Corners did not generate its application entry'
    install -m 0644 "${MNT}/root/.config/autostart/rounded_corners.desktop" \
        "${MNT}/etc/skel/.config/autostart/rounded_corners.desktop"
    install -m 0644 "${MNT}/root/.local/share/applications/rounded_corners.desktop" \
        "${MNT}/etc/skel/.local/share/applications/rounded_corners.desktop"
    cat > "${MNT}/usr/local/bin/alternix-rounded-corners-autostart" <<'ALT_ROUNDED_AUTOSTART'
#!/usr/bin/python3
import json
import os
from pathlib import Path
import subprocess

settings = {"enabled": True, "start_on_boot": True}
config_home = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
path = config_home / "rounded_corners/settings.json"
try:
    loaded = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(loaded, dict):
        settings.update({key: loaded[key] for key in ("enabled", "start_on_boot")
                         if isinstance(loaded.get(key), bool)})
except (OSError, ValueError):
    pass
if settings["enabled"] and settings["start_on_boot"]:
    subprocess.Popen(
        ["/usr/bin/python3", "/usr/bin/rounded_corners", "--overlay"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True,
    )
ALT_ROUNDED_AUTOSTART
    chmod 0755 "${MNT}/usr/local/bin/alternix-rounded-corners-autostart"

    # The current repository config contains the intended startup services,
    # but the launcher Popen call is a single string ("osm-launcher --daemon")
    # and therefore attempts to execute a file containing a space. Correct
    # that call in the installed copy only, then add the keyboard's startup_once
    # hook exactly as the x86 installer does. The source checkout is untouched.
    local qtile_config="${MNT}/etc/skel/.config/qtile/config.py"
    local start_cm4_powerd=0
    if is_cm4_power_button_enabled; then start_cm4_powerd=1; fi
    python3 - "$qtile_config" "$start_cm4_powerd" <<'ALT_QTILE_ARM_PATCH'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
start_cm4_powerd = sys.argv[2] == "1"
source = path.read_text(encoding="utf-8")
source = source.replace(
    "subprocess.Popen(['osm-launcher --daemon'])",
    "subprocess.Popen(['/usr/local/bin/osm-launcher', '--daemon'])",
)
# Let picom use its normal per-user XDG config: ~/.config/picom/picom.conf.
# Qtile's startup hook runs again after a WM restart. startup_once keeps the
# long-lived desktop daemons from being spawned a second time on that restart.
startup_hook = "@hook.subscribe.startup\ndef autostart():"
startup_once_hook = "@hook.subscribe.startup_once\ndef autostart():"
if startup_hook in source:
    source = source.replace(startup_hook, startup_once_hook, 1)
elif startup_once_hook not in source:
    raise SystemExit("Could not locate Qtile autostart() hook to make it restart-safe")
start = "# --- AlternixOS osm-keyboard startup ---"
end = "# --- End AlternixOS osm-keyboard startup ---"
block = '''# --- AlternixOS osm-keyboard startup ---
# Start after Qtile creates its desktop session so AT-SPI sees the session bus.
from libqtile import hook as _alternix_keyboard_hook
import subprocess as _alternix_keyboard_subprocess
@_alternix_keyboard_hook.subscribe.startup_once
def _alternix_start_osm_keyboard():
    _alternix_keyboard_subprocess.Popen(
        ['/usr/local/bin/osm-keyboard', '--daemon'],
        stdout=_alternix_keyboard_subprocess.DEVNULL,
        stderr=_alternix_keyboard_subprocess.DEVNULL,
    )
# --- End AlternixOS osm-keyboard startup ---

# --- AlternixOS Rounded Corners startup ---
# Respect the user's Rounded Corners start_on_boot/enabled settings.
@_alternix_keyboard_hook.subscribe.startup_once
def _alternix_start_rounded_corners():
    _alternix_keyboard_subprocess.Popen(
        ['/usr/local/bin/alternix-rounded-corners-autostart'],
        stdout=_alternix_keyboard_subprocess.DEVNULL,
        stderr=_alternix_keyboard_subprocess.DEVNULL,
    )
# --- End AlternixOS Rounded Corners startup ---

# --- AlternixOS first-login flow startup ---
# Run inside the live Qtile/D-Bus session. The helper waits until the first
# lockscreen has been unlocked before asking for password-backed enrolment.
@_alternix_keyboard_hook.subscribe.startup_once
def _alternix_start_first_login_flow():
    _alternix_keyboard_subprocess.Popen(
        ['/usr/local/bin/alternix-first-login-flow'],
        stdout=_alternix_keyboard_subprocess.DEVNULL,
        stderr=_alternix_keyboard_subprocess.DEVNULL,
    )
# --- End AlternixOS first-login flow startup ---'''
if source.count(start) != source.count(end) or source.count(start) > 1:
    raise SystemExit("Malformed/duplicate osm-keyboard startup markers in Qtile config")
if start in source:
    first = source.index(start)
    last = source.index(end) + len(end)
    source = source[:first] + block + source[last:]
else:
    source = source.rstrip("\n") + "\n\n" + block + "\n"

if start_cm4_powerd:
    powerd_start = "# --- AlternixOS CM4 physical power button ---"
    powerd_end = "# --- End AlternixOS CM4 physical power button ---"
    powerd_block = '''# --- AlternixOS CM4 physical power button ---
# The listener runs as the desktop user (member of the input group), not
# setuid-root. It inherits DISPLAY/XAUTHORITY/D-Bus and opens the GPIO KEY_POWER
# event. The listener filters the wake gesture after resume so the lockscreen
# remains active rather than opening the power menu on top of it.
import os as _alternix_powerd_os
_alternix_powerd_os.makedirs(
    _alternix_powerd_os.path.expanduser("~/.cache/Alternix"), exist_ok=True
)
_alternix_powerd_log = open(
    _alternix_powerd_os.path.expanduser("~/.cache/Alternix/osm-powerd.log"),
    "a", buffering=1
)
@_alternix_keyboard_hook.subscribe.startup_once
def _alternix_start_osm_powerd():
    _alternix_keyboard_subprocess.Popen(
        ["/usr/local/bin/osm-powerd"],
        stdin=_alternix_keyboard_subprocess.DEVNULL,
        stdout=_alternix_powerd_log,
        stderr=_alternix_keyboard_subprocess.STDOUT,
        start_new_session=True,
    )
# --- End AlternixOS CM4 physical power button ---'''
    if source.count(powerd_start) != source.count(powerd_end) or source.count(powerd_start) > 1:
        raise SystemExit("Malformed/duplicate CM4 power-button startup markers in Qtile config")
    if powerd_start in source:
        first = source.index(powerd_start)
        last = source.index(powerd_end) + len(powerd_end)
        source = source[:first] + powerd_block + source[last:]
    else:
        source = source.rstrip("\n") + "\n\n" + powerd_block + "\n"

ast.parse(source, filename=str(path))
path.write_text(source, encoding="utf-8")
ALT_QTILE_ARM_PATCH
    [[ $? -eq 0 ]] || _die 'Could not patch/validate the installed Qtile startup configuration.'

    # Picom remains a per-user XDG setting. The original AlternixDE config
    # was copied from configs/ into /etc/skel above; preserve all of its other
    # compositor settings and change only the backend for ARM SBCs. The GLX
    # backend is unsuitable for this ARM image profile, so line 165 (or wherever
    # the backend directive moves in a later config revision) is forced to XRender.
    local arm_picom_config="${MNT}/etc/skel/.config/picom/picom.conf"
    python3 - "$arm_picom_config" <<'ALT_ARM_PICOM_PATCH'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
if not path.is_file():
    raise SystemExit(f"Expected per-user Picom config is missing: {path}")
source = path.read_text(encoding="utf-8")
pattern = re.compile(
    r'(?m)^([ \t]*backend[ \t]*=[ \t]*)"[^"\r\n]*"([ \t]*;?[ \t]*(?:#.*)?)$'
)
matches = list(pattern.finditer(source))
if len(matches) != 1:
    raise SystemExit(
        f"Expected exactly one active backend directive in {path}; found {len(matches)}"
    )
match = matches[0]
# Retain indentation, statement terminator and any trailing comment.
updated_line = match.group(1) + '"xrender"' + match.group(2)
source = source[:match.start()] + updated_line + source[match.end():]
path.write_text(source, encoding="utf-8")
if not re.search(r'(?m)^[ \t]*backend[ \t]*=[ \t]*"xrender"[ \t]*;?[ \t]*(?:#.*)?$', source):
    raise SystemExit(f"Failed to set the ARM Picom backend to XRender in {path}")
print(f"  Patched {path}: backend = \"xrender\"")
ALT_ARM_PICOM_PATCH
    [[ $? -eq 0 ]] || _die 'Could not patch the per-user ARM Picom backend to XRender.'
    chmod 0644 "$arm_picom_config"
    if ! _chroot /opt/alternix/qtile-venv/bin/qtile check -c \
            /etc/skel/.config/qtile/config.py \
            >"${MNT}/var/log/alternix-qtile-final-check.log" 2>&1; then
        tail -n 35 "${MNT}/var/log/alternix-qtile-final-check.log"
        _die 'Patched AlternixDE Qtile configuration failed its final qtile check'
    fi

    # Compile Qt5 programs against arm64 libraries installed above.
    # The original user source is never altered.
    cat > "${MNT}/tmp/alternix-arm-compile" <<'ALT_COMPILER'
#!/bin/bash
set -euo pipefail
cd /tmp/alternixde-src
CXX=${CXX:-g++}
QT_MODULES='Qt5Widgets Qt5Gui Qt5Core Qt5DBus'
COMMON_LIBS='-lX11 -lXext -lXtst -lXi -lXrender -lXrandr -lXfixes -ldl -ludev'
fail() { echo "Alternix ARM build error: $*" >&2; exit 1; }
build_bin() {
    local name="$1" source="$2" modules="$QT_MODULES"
    local -a extra_cxxflags=()
    [ -s "$source" ] || fail "missing $source"
    # Match the x86 installer: only osm-viewer needs Poppler's Qt5 API.
    # Poppler's QLinkedList declarations are deprecated by Qt5, but are
    # upstream header warnings rather than ARM build errors. Suppress just
    # that known warning for the viewer, not the compiler's real errors.
    if [[ "$name" == osm-viewer ]]; then
        modules="$modules poppler-qt5"
        extra_cxxflags=(-Wno-deprecated-declarations)
    fi
    echo "[ARM64] Building $name from $source"
    $CXX -O2 -std=c++17 -fPIC "${extra_cxxflags[@]}" \
        -Iapps -Iapps/osm-settings \
        "$source" -o "/tmp/$name" \
        $(pkg-config --cflags --libs $modules) $COMMON_LIBS ||
        fail "compilation failed for $name (see preceding error lines)"
    install -m 0755 "/tmp/$name" "/usr/local/bin/$name"
    rm -f "/tmp/$name"
}
build_module() {
    local name="$1" source="$2" destination="$3"
    [ -s "$source" ] || fail "missing $source"
    echo "[ARM64] Building $name"
    $CXX -O2 -std=c++17 -fPIC -shared \
        -Iapps -Iapps/osm-settings -Iapps/osm-widgets \
        "$source" -o "/tmp/$name" \
        $(pkg-config --cflags --libs $QT_MODULES) $COMMON_LIBS ||
        fail "compilation failed for $name"
    install -D -m 0755 "/tmp/$name" "$destination"
    rm -f "/tmp/$name"
}

build_bin osm-launcher apps/osm-launcher.cpp

# The current x86 installer builds the system-wide touch keyboard with
# AT-SPI support and ships its public Qt widget header for other applications.
if ! pkg-config --exists Qt5Widgets Qt5Network x11 xtst atspi-2 gobject-2.0; then
    fail 'osm-keyboard ARM64 dependencies are missing (Qt5Network, XTest, AT-SPI or GObject)'
fi
$CXX -O2 -std=c++17 -fPIC -DOSM_USE_ATSPI apps/osm-keyboard.cpp \
    -o /tmp/osm-keyboard \
    $(pkg-config --cflags --libs Qt5Widgets Qt5Network x11 xtst atspi-2 gobject-2.0) ||
    fail 'compilation failed for osm-keyboard'
install -m 0755 /tmp/osm-keyboard /usr/local/bin/osm-keyboard
install -D -m 0644 apps/osm-keyboard.h /usr/local/include/alternix/osm-keyboard.h
rm -f /tmp/osm-keyboard

# Touch-friendly first-login introduction.
$CXX -O2 -std=c++17 -fPIC apps/welcome.cpp -o /tmp/welcome \
    $(pkg-config --cflags --libs Qt5Widgets) -lX11 -lXext -lXi ||
    fail 'compilation failed for welcome'
install -m 0755 /tmp/welcome /usr/local/bin/welcome
install -D -m 0644 icons/welcome.png /usr/share/icons/hicolor/256x256/apps/welcome.png
rm -f /tmp/welcome

build_bin osm-lock apps/osm-lock.cpp
build_bin osm-running apps/osm-running.cpp
build_bin osm-notify apps/osm-notify.cpp
build_bin osm-status apps/osm-status.cpp
build_bin osm-clock apps/osm-clock.cpp
build_bin osm-paper apps/osm-paper.cpp
build_bin osm-styling apps/osm-styling.cpp
build_bin osm-files apps/osm-files.cpp
build_bin osm-viewer apps/osm-viewer.cpp
build_bin osm-draw apps/osm-draw.cpp
build_bin osm-rocker apps/osm-rocker.cpp
build_bin osm-power apps/osm-power.cpp
build_bin osm-lockscreen apps/osm-lockscreen.cpp
build_bin osm-kernels apps/osm-kernels.cpp
build_bin osm-settings apps/osm-settings/osm-settings.cpp
build_bin osm-widgets apps/osm-widgets/osm-widgets.cpp
build_bin osm-widgets-settings apps/osm-widgets/osm-widgets-settings.cpp

for mod in wifi bluetooth apps mobile location date-time battery emulation \
           security ethernet display sound kernel storage accounts system ui reticulum; do
    build_module "$mod.so" "apps/osm-settings/$mod.cpp" "/usr/local/bin/$mod.so"
done
for widget in clock calendar moon-calendar tzolkin; do
    build_module "$widget.so" "apps/osm-widgets/widgets/$widget.cpp" \
        "/usr/local/lib/alternix/widgets/$widget.so"
done

# Do not turn an unreviewed ARM build of osm-powerd into a setuid root binary.
if [ -s apps/osm-powerd.cpp ]; then
    $CXX -O2 -std=c++17 apps/osm-powerd.cpp -o /tmp/osm-powerd ||
        fail 'osm-powerd compilation failed'
    install -o root -g root -m 0755 /tmp/osm-powerd /usr/local/bin/osm-powerd
fi
for script in apps/osm-sudo apps/osm-paper-restore; do
    [ -f "$script" ] || fail "missing required helper $script"
    install -m 0755 "$script" /usr/local/bin/
done
[ -s apps/osm-launcher-lockclean ] || fail 'missing apps/osm-launcher-lockclean'
install -m 0755 apps/osm-launcher-lockclean /usr/local/bin/osm-launcher-lockclean

# This supervisor is deliberately a per-user X-session process, not a
# SysV service: it needs the caller's DISPLAY and X authority to show the lock.
cat > /usr/local/bin/osm-lockd <<'LOCKD'
#!/bin/bash
exec 9>"/tmp/osm-lockd-$(id -u).lock"
flock -n 9 || exit 0
FLAG="/tmp/osm_unlock_success"
while true; do
    rm -f "$FLAG"
    /usr/local/bin/osm-lockscreen 9>&-
    if [ -f "$FLAG" ]; then
        rm -f "$FLAG"
        touch /tmp/osm_boot_unlocked 2>/dev/null
        chmod 666 /tmp/osm_boot_unlocked 2>/dev/null
        exit 0
    fi
    sleep 0.05
done
LOCKD
chmod 0755 /usr/local/bin/osm-lockd
if [ -s apps/alternix-auth-setup.sh ] && [ -s apps/alternix-auth.c ]; then
    install -D -m 0755 apps/alternix-auth-setup.sh \
        /usr/share/alternix/auth/alternix-auth-setup.sh
    install -D -m 0644 apps/alternix-auth.c \
        /usr/share/alternix/auth/alternix-auth.c
    install -D -m 0644 apps/osm-lock.cpp \
        /usr/share/alternix/auth/osm-lock.cpp
fi
ALT_COMPILER
    chmod 0755 "${MNT}/tmp/alternix-arm-compile"
    _chroot /bin/bash /tmp/alternix-arm-compile ||
        _die 'ARM64 AlternixDE app compilation failed; see build log above'

    # First desktop session enrolment (rather than a shared factory pattern).
    # The x86 installer calls alternix-auth-setup.sh USER SOURCE_DIR only
    # after installing all other components. Copy to a PRIVATE root-owned
    # stage before invoking it; a failure must never enable PAM halfway.
    cat > "${MNT}/usr/local/bin/alternix-first-login-auth" <<'ALT_AUTH_FIRST'
#!/bin/bash
set -euo pipefail
if [[ "$(id -u)" == 0 ]] || [[ -z "${DISPLAY:-}" ]] ||
   [[ ! -x /usr/share/alternix/auth/alternix-auth-setup.sh ]]; then
    exit 0
fi
mkdir -p "$HOME/.config/Alternix"
marker="$HOME/.config/Alternix/.auth-enrolled-arm"
[[ ! -e "$marker" ]] || exit 0
printf '\nAlternixOS first-start security\n'
printf 'Your normal Linux password remains your recovery password.\n'
printf 'Next, enrol your graphical pattern and PIN for osm-sudo.\n'
printf 'This happens once, using your own desktop session.\n\n'
printf 'Enter your Linux account password (not a root password) to authorise setup.\n\n'
# Root-only staging prevents unprivileged changes to the PAM helper source.
# Pass DISPLAY and XAUTHORITY only for the legitimate local X session.
if /usr/bin/sudo -k -- /bin/bash -c '
    set -euo pipefail
    user="$1"; display="$2"; authority="$3"
    export DISPLAY="$display" XAUTHORITY="$authority"
    stage=$(mktemp -d /var/tmp/alternix-auth.XXXXXXXX)
    chmod 0700 "$stage"
    trap '\''rm -rf -- "$stage"'\'' EXIT
    for f in alternix-auth-setup.sh alternix-auth.c osm-lock.cpp; do
        install -m 0600 "/usr/share/alternix/auth/$f" "$stage/$f"
    done
    /bin/bash "$stage/alternix-auth-setup.sh" "$user" "$stage"
' _ "$(id -un)" "$DISPLAY" "${XAUTHORITY:-$HOME/.Xauthority}"; then
    touch "$marker"
    echo 'Alternix graphical authentication is configured.'
else
    echo 'Authentication setup was not completed. Linux password sudo is retained.' >&2
    echo 'The setup screen will appear again on the next desktop login.' >&2
    printf 'Press Enter to close this window. '
    read -r _ || :
    exit 1
fi
ALT_AUTH_FIRST
    chmod 0755 "${MNT}/usr/local/bin/alternix-first-login-auth"

    # Use a dedicated readable terminal profile for the one-time sudo/auth
    # prompt. Do not modify the user's normal Alacritty theme or preferences.
    mkdir -p "${MNT}/etc/alternix"
    cat > "${MNT}/etc/alternix/alacritty-first-login.toml" <<'ALT_AUTH_TERMINAL'
[window]
opacity = 1.0

[font]
size = 12.0

[font.normal]
family = "DejaVu Sans Mono"

[colors.primary]
background = "#171b24"
foreground = "#f2f4f8"
ALT_AUTH_TERMINAL

    # This helper is launched by Qtile, not by .xinitrc: it therefore inherits
    # the real X11 and D-Bus session environment. osm-lockd creates the marker
    # only after the initial lockscreen successfully unlocks. The auth terminal
    # is then interactive, and Welcome follows only a successful setup.
    cat > "${MNT}/usr/local/bin/alternix-first-login-flow" <<'ALT_FIRST_LOGIN_FLOW'
#!/bin/bash
set -euo pipefail
umask 077

# Match the exact config path used by alternix-first-login-auth.
config_dir="$HOME/.config/Alternix"
mkdir -p "$config_dir"
complete_marker="$config_dir/.first-login-flow-complete-arm"
auth_marker="$config_dir/.auth-enrolled-arm"
[[ ! -e "$complete_marker" ]] || exit 0

exec 9>"$config_dir/.first-login-flow.lock"
flock -n 9 || exit 0
[[ ! -e "$complete_marker" ]] || exit 0

# /tmp is cleared at boot. This marker is created by osm-lockd only after
# osm-lockscreen returns successfully, so no first-login window can appear
# over the lockscreen or steal its keyboard/mouse input.
while [[ ! -e /tmp/osm_boot_unlocked ]]; do
    sleep 1
done

# When the graphical auth setup is present, collect the Linux account
# password in a visible, interactive terminal and complete pattern/PIN setup.
# A cancelled or failed setup exits non-zero and deliberately defers Welcome.
if [[ -x /usr/share/alternix/auth/alternix-auth-setup.sh && ! -e "$auth_marker" ]]; then
    /usr/bin/alacritty \
        --config-file /etc/alternix/alacritty-first-login.toml \
        --title "AlternixOS first-login security" \
        -e /usr/local/bin/alternix-first-login-auth
fi

# Show the guide only after the initial unlock and any available password-
# backed authentication setup have completed successfully.
if [[ -x /usr/local/bin/welcome ]]; then
    /usr/local/bin/welcome --once --startup-delay >/dev/null 2>&1 &
fi
touch "$complete_marker"
ALT_FIRST_LOGIN_FLOW
    chmod 0755 "${MNT}/usr/local/bin/alternix-first-login-flow"

    # Launchers inherited by the new user, with icon assets from repository.
    local app label exec_args
    for app in osm-launcher osm-clock osm-paper osm-files osm-viewer osm-draw \
               osm-settings osm-widgets-settings osm-kernels osm-power; do
        case "$app" in
            osm-launcher) label='Applications' ;;
            osm-clock) label='Clock' ;;
            osm-paper) label='Wallpapers' ;;
            osm-files) label='Files' ;;
            osm-viewer) label='File Editor/Viewer' ;;
            osm-draw) label='Draw' ;;
            osm-settings) label='Settings' ;;
            osm-widgets-settings) label='Widgets' ;;
            osm-kernels) label='Kernels' ;;
            osm-power) label='Power' ;;
        esac
        exec_args="/usr/local/bin/$app"
        [[ "$app" == osm-files || "$app" == osm-viewer || "$app" == osm-draw ]] && \
            exec_args="$exec_args %U"
        cat > "${MNT}/etc/skel/.local/share/applications/${app}.desktop" <<ALT_DESKTOP
[Desktop Entry]
Type=Application
Name=${label}
Exec=${exec_args}
Icon=${app}
Terminal=false
Categories=Utility;
ALT_DESKTOP
    done

    # Global touch keyboard launchers are visible to every account and to
    # osm-launcher, which scans the system application directory.
    mkdir -p "${MNT}/usr/share/applications" "${MNT}/etc/xdg/autostart"
    cat > "${MNT}/usr/share/applications/osm-keyboard.desktop" <<'ALT_KEYBOARD_DESKTOP'
[Desktop Entry]
Version=1.0
Type=Application
Name=On-Screen Keyboard
Comment=Show or hide the Alternix touch keyboard
Exec=/usr/local/bin/osm-keyboard --toggle
Icon=input-keyboard
Terminal=false
Categories=Utility;Accessibility;
Keywords=keyboard;touch;tablet;onscreen;
StartupNotify=false
ALT_KEYBOARD_DESKTOP
    cat > "${MNT}/usr/share/applications/osm-keyboard-settings.desktop" <<'ALT_KEYBOARD_SETTINGS'
[Desktop Entry]
Version=1.0
Type=Application
Name=Customise On-Screen Keyboard
Comment=Change the keyboard theme, key popups and behaviour
Exec=/usr/local/bin/osm-keyboard --settings
Icon=preferences-desktop-keyboard
Terminal=false
Categories=Settings;Accessibility;
Keywords=keyboard;touch;theme;customise;
StartupNotify=false
ALT_KEYBOARD_SETTINGS
    cat > "${MNT}/etc/xdg/autostart/osm-keyboard-autostart.desktop" <<'ALT_KEYBOARD_AUTOSTART'
[Desktop Entry]
Version=1.0
Type=Application
Name=Touch Keyboard Service
Comment=Start the on-screen keyboard in the background
Exec=/usr/local/bin/osm-keyboard --daemon
Icon=input-keyboard
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
ALT_KEYBOARD_AUTOSTART
    cat > "${MNT}/usr/share/applications/welcome.desktop" <<'ALT_WELCOME_DESKTOP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Welcome
GenericName=Welcome Guide
Comment=Touch-friendly introduction to AlternixOS
Exec=/usr/local/bin/welcome
Icon=welcome
Terminal=false
StartupNotify=false
Categories=Utility;Education;
ALT_WELCOME_DESKTOP
    # Brave WebApps matching the x86 installer's layout and destinations.
    # Their stable Exec path is backed by the verified ARM64 package launcher
    # created above, so desktop entries never point at an assumed package path.
    if [[ "$BRAVE_INSTALLED" == 1 ]]; then
        if [[ -s "${MNT}/tmp/alternixde-src/icons/youtube.png" ]]; then
            install -D -m 0644 "${MNT}/tmp/alternixde-src/icons/youtube.png" \
                "${MNT}/usr/share/icons/hicolor/256x256/apps/youtube.png"
        fi
        cat > "${MNT}/etc/skel/.local/share/applications/youtube-webapp.desktop" <<'ALT_YOUTUBE_WEBAPP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Youtube
Comment=Youtube WebApp (Brave)
Exec=/usr/bin/brave-browser --app=https://www.youtube.com/ --new-window --disable-frame --force-device-scale-factor=1.3
Icon=youtube
Terminal=false
Categories=Network;WebBrowser;Utility;
StartupNotify=true
ALT_YOUTUBE_WEBAPP
        cat > "${MNT}/etc/skel/.local/share/applications/alternitech-forums.desktop" <<'ALT_FORUM_WEBAPP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Alternitech Forums
Comment=Alternitech Community Forum WebApp (Brave)
Exec=/usr/bin/brave-browser --app=https://alternitech.freeforums.net/ --new-window --force-device-scale-factor=1.3
Icon=alternitech-forum
Terminal=false
Categories=Network;WebBrowser;Utility;
StartupNotify=true
ALT_FORUM_WEBAPP
        cat > "${MNT}/etc/skel/.local/share/applications/openmap.desktop" <<'ALT_OPENMAP_WEBAPP'
[Desktop Entry]
Version=1.0
Type=Application
Name=OpenStreetMap
Comment=OpenStreetMap WebApp (Brave)
Exec=/usr/bin/brave-browser --app=https://openstreetmap.org/ --new-window --force-device-scale-factor=1.3
Icon=openmap
Terminal=false
Categories=Network;WebBrowser;Utility;
StartupNotify=true
ALT_OPENMAP_WEBAPP
        if [[ -s "${MNT}/usr/share/alternix/extras/games/breakout.html" ]]; then
            [[ ! -s "${MNT}/usr/share/alternix/extras/games/breakout.png" ]] || \
                install -m 0644 "${MNT}/usr/share/alternix/extras/games/breakout.png" \
                    "${MNT}/usr/share/icons/hicolor/64x64/apps/breakout.png"
            cat > "${MNT}/usr/local/bin/alternix-breakout" <<'ALT_BREAKOUT_LAUNCHER'
#!/bin/sh
exec /usr/bin/brave-browser --app="file://${HOME}/extras/games/breakout.html" \
    --new-window --force-device-scale-factor=1.3
ALT_BREAKOUT_LAUNCHER
            chmod 0755 "${MNT}/usr/local/bin/alternix-breakout"
            cat > "${MNT}/etc/skel/.local/share/applications/breakout.desktop" <<'ALT_BREAKOUT_WEBAPP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Breakout
Comment=Break the block game
Exec=/usr/local/bin/alternix-breakout
Icon=breakout
Terminal=false
Categories=Game;
StartupNotify=true
ALT_BREAKOUT_WEBAPP
        else
            _warn 'Breakout WebApp source is not present in AlternixDE extras; skipping its launcher.'
        fi
        if [[ -s "${MNT}/usr/share/alternix/extras/games/Pong2.html" ]]; then
            [[ ! -s "${MNT}/usr/share/alternix/extras/games/Pong2.png" ]] || \
                install -m 0644 "${MNT}/usr/share/alternix/extras/games/Pong2.png" \
                    "${MNT}/usr/share/icons/hicolor/64x64/apps/Pong2.png"
            cat > "${MNT}/usr/local/bin/alternix-pong2" <<'ALT_PONG_LAUNCHER'
#!/bin/sh
exec /usr/bin/brave-browser --app="file://${HOME}/extras/games/Pong2.html" \
    --new-window --force-device-scale-factor=1.3
ALT_PONG_LAUNCHER
            chmod 0755 "${MNT}/usr/local/bin/alternix-pong2"
            cat > "${MNT}/etc/skel/.local/share/applications/Pong2.desktop" <<'ALT_PONG_WEBAPP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Pong2
Comment=Protect your goal
Exec=/usr/local/bin/alternix-pong2
Icon=Pong2
Terminal=false
Categories=Game;
StartupNotify=true
ALT_PONG_WEBAPP
        else
            _warn 'Pong2 WebApp source is not present in AlternixDE extras; skipping its launcher.'
        fi
    fi

    local update_root
    for update_root in "$ALT_CHECKOUT/update" "$ALT_SRC/update"; do
        [[ ! -s "$update_root/os-check-update" ]] || \
            install -m 0755 "$update_root/os-check-update" "${MNT}/usr/bin/os-check-update"
        [[ ! -s "$update_root/version.txt" ]] || \
            install -D -m 0644 "$update_root/version.txt" \
                "${MNT}/usr/share/alternix/version.txt"
    done
    if [[ -x "${MNT}/usr/bin/os-check-update" ]]; then
        cat > "${MNT}/usr/share/applications/os-check-update.desktop" <<'ALT_UPDATE_DESKTOP'
[Desktop Entry]
Name=System Update
Exec=alacritty -e /usr/bin/os-check-update
Icon=os-check-update
Type=Application
Terminal=false
Categories=System;
ALT_UPDATE_DESKTOP
    fi
    if [[ -s "${MNT}/tmp/alternixde-src/icons/fetch.png" ]]; then
        install -m 0644 "${MNT}/tmp/alternixde-src/icons/fetch.png" \
            "${MNT}/usr/share/icons/hicolor/64x64/apps/fetch.png"
    fi
    cat > "${MNT}/usr/share/applications/fetch.desktop" <<'ALT_FETCH_DESKTOP'
[Desktop Entry]
Type=Application
Name=About
Comment=System information
Exec=alacritty -e fetch
Terminal=false
Icon=fetch
Categories=System;
ALT_FETCH_DESKTOP
    cat > "${MNT}/usr/share/applications/htop.desktop" <<'ALT_HTOP_DESKTOP'
[Desktop Entry]
Type=Application
Name=htop
Comment=System monitor
Exec=alacritty -e htop
Terminal=false
Icon=htop
Categories=System;
ALT_HTOP_DESKTOP

    # Build-time application validation. This catches missing binaries,
    # unresolved ARM64 shared libraries and broken desktop Exec paths before
    # the image is compressed and handed to the user.
    local required_bin app_path ldd_result
    local required_bins=(
        osm-launcher osm-keyboard osm-lock osm-running osm-notify osm-status
        osm-clock osm-paper osm-styling osm-files osm-viewer osm-draw osm-rocker
        osm-power osm-lockscreen osm-kernels osm-settings osm-widgets
        osm-widgets-settings osm-lockd osm-launcher-lockclean osm-paper-restore
        osm-sudo welcome osm-powerd fetch
    )
    for required_bin in "${required_bins[@]}"; do
        app_path="${MNT}/usr/local/bin/${required_bin}"
        [[ -x "$app_path" ]] || _die "Required Alternix executable is missing/not executable: /usr/local/bin/${required_bin}"
        case "$required_bin" in
            osm-lockd|osm-launcher-lockclean|osm-paper-restore|osm-sudo) ;;
            *)
                ldd_result=$(_chroot ldd "/usr/local/bin/${required_bin}" 2>&1) ||
                    _die "Could not inspect ARM64 shared libraries for ${required_bin}: ${ldd_result}"
                if grep -q 'not found' <<< "$ldd_result"; then
                    printf '%s\n' "$ldd_result" | grep 'not found' | sed 's/^/      /'
                    _die "Unresolved shared library dependency for ${required_bin}"
                fi
                ;;
        esac
    done
    # Validate the generated desktop launchers against the actual target root,
    # including bare command names and absolute paths. This prevents menu items
    # from surviving with an executable that was never installed.
    python3 - "$MNT" <<'ALT_DESKTOP_VALIDATE'
from pathlib import Path
import shlex, sys

root = Path(sys.argv[1])
files = list((root / "etc/skel/.local/share/applications").glob("*.desktop"))
files += [
    root / "usr/share/applications/osm-keyboard.desktop",
    root / "usr/share/applications/osm-keyboard-settings.desktop",
    root / "usr/share/applications/welcome.desktop",
    root / "usr/share/applications/fetch.desktop",
    root / "usr/share/applications/htop.desktop",
    root / "etc/xdg/autostart/osm-keyboard-autostart.desktop",
    root / "etc/skel/.local/share/applications/rounded_corners.desktop",
]
for optional in (
    "os-check-update.desktop", "bauh.desktop",
):
    candidate = root / "usr/share/applications" / optional
    if candidate.is_file():
        files.append(candidate)
for path in files:
    if not path.is_file():
        raise SystemExit(f"missing desktop entry: {path}")
    exec_line = next((line[5:].strip() for line in path.read_text(
        encoding="utf-8", errors="replace").splitlines()
        if line.startswith("Exec=")), "")
    if not exec_line:
        raise SystemExit(f"desktop entry has no Exec=: {path}")
    try:
        command = shlex.split(exec_line)[0]
    except (ValueError, IndexError):
        raise SystemExit(f"invalid Exec= field in {path}: {exec_line}")
    if command.startswith("/"):
        executable = root / command.lstrip("/")
    else:
        executable = next((base / command for base in (
            root / "usr/bin", root / "usr/local/bin", root / "bin", root / "sbin"
        ) if (base / command).exists()), None)
    if executable is None or not executable.is_file() or not (executable.stat().st_mode & 0o111):
        raise SystemExit(f"desktop Exec target is missing/not executable: {path}: {command}")
ALT_DESKTOP_VALIDATE
    [[ $? -eq 0 ]] || _die 'One or more generated Alternix desktop entries have invalid Exec paths.'

    for required_bin in wifi bluetooth apps mobile location date-time battery emulation \
        security ethernet display sound kernel storage accounts system ui reticulum; do
        [[ -s "${MNT}/usr/local/bin/${required_bin}.so" ]] ||
            _die "Required Alternix Settings module is missing: ${required_bin}.so"
    done
    for required_bin in clock calendar moon-calendar tzolkin; do
        widget_module="${MNT}/usr/local/lib/alternix/widgets/${required_bin}.so"
        [[ -s "$widget_module" ]] ||
            _die "Required Alternix widget module is missing: ${required_bin}.so"
        command -v nm >/dev/null 2>&1 ||
            _die 'binutils (nm) is required to validate Alternix widget plugin exports'
        widget_symbols="$(nm -D --defined-only "$widget_module" 2>/dev/null)" ||
            _die "Could not inspect exported symbols in ${required_bin}.so"
        for symbol in osm_widget_info osm_widget_create osm_widget_config; do
            grep -Eq "[[:space:]]${symbol}$" <<<"$widget_symbols" ||
                _die "${required_bin}.so does not export required symbol ${symbol}"
        done
        widget_ldd=$(_chroot ldd "/usr/local/lib/alternix/widgets/${required_bin}.so" 2>&1) ||
            _die "Could not inspect ARM64 shared-library dependencies for ${required_bin}.so: ${widget_ldd}"
        if grep -q 'not found' <<<"$widget_ldd"; then
            printf '%s\\n' "$widget_ldd" | grep 'not found' | sed 's/^/      /'
            _die "Unresolved shared-library dependency for widget ${required_bin}.so"
        fi
    done
    grep -Fq "osm-keyboard" "${MNT}/etc/skel/.config/qtile/config.py" ||
        _die 'Qtile on-screen keyboard startup hook is missing'
    grep -Fq "alternix-first-login-flow" "${MNT}/etc/skel/.config/qtile/config.py" ||
        _die 'Qtile first-login sequencing hook is missing'
    [[ -x "${MNT}/usr/local/bin/alternix-first-login-flow" ]] ||
        _die 'First-login unlock/password sequencing helper is missing'
    [[ -s "${MNT}/etc/alternix/alacritty-first-login.toml" ]] ||
        _die 'Readable first-login authentication terminal profile is missing'
    grep -Fq '/tmp/osm_boot_unlocked' "${MNT}/usr/local/bin/alternix-first-login-flow" ||
        _die 'First-login flow is not gated on successful lockscreen unlock'
    grep -Fq 'welcome --once --startup-delay' "${MNT}/usr/local/bin/alternix-first-login-flow" ||
        _die 'Welcome is not scheduled after first-login authentication'
    if _chroot dpkg-query -W -f='${db:Status-Status}' onboard 2>/dev/null | grep -qx installed; then
        _die 'Legacy Onboard package is installed; osm-keyboard must be the only on-screen keyboard'
    fi
    [[ ! -e "${MNT}/usr/share/onboard" ]] ||
        _die 'Legacy Onboard assets were copied into the SBC image'
    grep -Fq "alternix-rounded-corners-autostart" "${MNT}/etc/skel/.config/qtile/config.py" ||
        _die 'Qtile Rounded Corners startup hook is missing'
    [[ -x "${MNT}/usr/bin/rounded_corners" ]] ||
        _die 'Rounded Corners application is missing'
    [[ -x "${MNT}/usr/local/bin/alternix-rounded-corners-autostart" ]] ||
        _die 'Rounded Corners preference-aware startup helper is missing'
    _chroot /usr/bin/python3 -c 'import tkinter; from PIL import Image, ImageDraw; import screeninfo; from Xlib import display' ||
        _die 'Rounded Corners Python/Tk/Xlib runtime dependencies are incomplete'
    grep -Fq "osm-lockd" "${MNT}/etc/skel/.config/qtile/config.py" ||
        _die 'Qtile lockscreen supervisor startup is missing'
    if is_cm4_power_button_enabled; then
        grep -Fq 'AlternixOS CM4 physical power button' \
            "${MNT}/etc/skel/.config/qtile/config.py" ||
            _die 'Qtile CM4 power-button listener startup hook is missing'
        [[ -s "${MNT}/usr/share/alternix/device-tree/alternix-power-button.dts" ]] ||
            _die 'CM4 power-button overlay source is missing'
        [[ -x "${MNT}/usr/local/bin/osm-powerd" ]] ||
            _die 'CM4 power-button listener binary is missing'
    fi
    grep -A1 -F '@hook.subscribe.startup_once' "${MNT}/etc/skel/.config/qtile/config.py" |
        grep -Fq 'def autostart()' ||
        _die 'Qtile long-lived service startup is not protected against duplicate launches on WM restart'
    [[ -x "${MNT}/usr/local/bin/alternix-waydroid-session" ]] ||
        _die 'Alternix Android desktop helper is missing'
    [[ -x "${MNT}/usr/local/bin/alternix-exe" ]] ||
        _die 'Alternix Windows desktop helper is missing'
    [[ -x "${MNT}/usr/local/bin/alternix-audio-fix.sh" ]] ||
        _die 'Alternix audio provisioning/diagnostic utility is missing'
    grep -Fq "subprocess.Popen(['picom', '-b'])" "${MNT}/etc/skel/.config/qtile/config.py" ||
        _die 'Qtile is not configured to launch picom using its per-user XDG configuration'
    [[ -s "${MNT}/etc/skel/.config/picom/picom.conf" ]] ||
        _die 'Per-user ARM picom configuration is missing'
    grep -Eq '^[[:space:]]*backend[[:space:]]*=[[:space:]]*"xrender"[[:space:]]*;?([[:space:]]*#.*)?$' \
        "${MNT}/etc/skel/.config/picom/picom.conf" ||
        _die 'ARM Picom config does not select the required XRender backend'
    [[ ! -e "${MNT}/etc/alternix/picom.conf" ]] ||
        _die 'Legacy system-wide ARM picom configuration must not be installed'
    [[ -s "${MNT}/usr/share/applications/osm-keyboard.desktop" ]] ||
        _die 'On-screen keyboard desktop entry is missing'
    [[ -s "${MNT}/usr/share/applications/welcome.desktop" ]] ||
        _die 'Welcome desktop entry is missing'
    if [[ "$BRAVE_INSTALLED" == 1 ]]; then
        [[ -s "${MNT}/etc/skel/.local/share/applications/youtube-webapp.desktop" ]] ||
            _die 'Brave YouTube desktop entry is missing'
        grep -Fq 'Exec=/usr/bin/brave-browser ' \
            "${MNT}/etc/skel/.local/share/applications/youtube-webapp.desktop" ||
            _die 'Brave desktop entry does not use the stable ARM64 launcher'
        [[ -x "${MNT}/usr/bin/brave-browser" && ! -d "${MNT}/usr/bin/brave-browser" ]] ||
            _die 'Brave desktop entries point to a missing/non-executable ARM64 launcher'
    fi
    _chroot update-desktop-database /usr/share/applications >/dev/null 2>&1 || :
    _ok 'AlternixDE binaries, Settings modules, widgets, desktop entries and shared-library dependencies validated.'

    # Keep the image clean, like the x86 installer's checkout cleanup.
    rm -rf "${MNT}/tmp/alternixde-src" "${MNT}/tmp/alternix-arm-compile" \
        "${MNT}/tmp/alternix-arm-debs" "${MNT}/tmp/rounded-corners-src" \
        "${MNT}/tmp/fetch-src"
    _chroot fc-cache -f >/dev/null 2>&1 || true
    _ok 'AlternixDE native arm64 applications and user configs installed.'
    _ok 'Pattern/PIN enrolment scheduled after the first real desktop login.'
}

# ═══════════════════════════════════════════════════════════════
# First boot
# ═══════════════════════════════════════════════════════════════

write_arm_cpufreq_init() {  # $1 root directory
    local root="$1"
    mkdir -p "${root}/etc/init.d"
    cat > "${root}/etc/init.d/alternix-cpufreq" <<'ALT_CPUFREQ_INIT'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          alternix-cpufreq
# Required-Start:    $local_fs
# Should-Start:      tlp
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Select a dynamic Linux CPUFreq governor on ARM SBCs
### END INIT INFO

POLICY_ROOT=/sys/devices/system/cpu/cpufreq
LOG_FILE=/var/log/alternix/cpufreq-policy.log

log_policy() {
    mkdir -p /var/log/alternix 2>/dev/null || :
    printf '%s %s\n' "$(date -Is 2>/dev/null || date)" "$*" >> "$LOG_FILE" 2>/dev/null || :
}

start_policy() {
    if [ ! -d "$POLICY_ROOT" ]; then
        log_policy 'CPUFreq policy interface not exposed; retaining kernel defaults.'
        return 0
    fi

    # Some kernels build governors as modules. Loading them is harmless when
    # they are already built in; unavailable modules are handled by fallback.
    if command -v modprobe >/dev/null 2>&1; then
        modprobe cpufreq_ondemand >/dev/null 2>&1 || :
        modprobe cpufreq_schedutil >/dev/null 2>&1 || :
    fi

    found_policy=0
    for policy in "$POLICY_ROOT"/policy*; do
        [ -d "$policy" ] || continue
        found_policy=1
        available="$policy/scaling_available_governors"
        governor_file="$policy/scaling_governor"
        [ -w "$governor_file" ] || continue

        selected=
        if [ -r "$available" ] && grep -qw ondemand "$available"; then
            # Raspberry Pi's documented dynamic CPUFreq setup uses ondemand.
            selected=ondemand
        elif [ -r "$available" ] && grep -qw schedutil "$available"; then
            selected=schedutil
        fi

        if [ -z "$selected" ]; then
            log_policy "$(basename "$policy"): no ondemand/schedutil governor advertised; retaining $(cat "$governor_file" 2>/dev/null || echo unknown)."
            continue
        fi

        current=$(cat "$governor_file" 2>/dev/null || echo unknown)
        if [ "$current" = "$selected" ]; then
            log_policy "$(basename "$policy"): $selected already active."
        elif printf '%s\n' "$selected" > "$governor_file"; then
            log_policy "$(basename "$policy"): selected $selected (was $current)."
        else
            log_policy "$(basename "$policy"): could not select $selected; current governor is $current."
        fi
    done

    [ "$found_policy" -eq 1 ] ||
        log_policy 'No CPUFreq policy directories found; retaining kernel defaults.'
    return 0
}

case "${1:-}" in
    start|restart|force-reload)
        start_policy
        ;;
    status)
        if [ -d "$POLICY_ROOT" ]; then
            for policy in "$POLICY_ROOT"/policy*; do
                [ -d "$policy" ] || continue
                printf '%s: governor=%s available=%s\n' \
                    "$(basename "$policy")" \
                    "$(cat "$policy/scaling_governor" 2>/dev/null || echo unavailable)" \
                    "$(cat "$policy/scaling_available_governors" 2>/dev/null || echo unavailable)"
            done
        else
            echo 'CPUFreq policy interface is not exposed by this kernel.'
        fi
        ;;
    stop)
        # The governor is kernel-managed; stopping this one-shot hook does
        # not force a fixed frequency or change the active policy.
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|force-reload|status}" >&2
        exit 2
        ;;
esac
exit 0
ALT_CPUFREQ_INIT
    chmod 0755 "${root}/etc/init.d/alternix-cpufreq"
}

write_audio_firstboot() {  # $1 root directory
    local root="$1"
    mkdir -p "${root}/etc/init.d"
    cat > "${root}/etc/init.d/alternix-audio-firstboot" <<'ALT_AUDIO_INIT'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          alternix-audio-firstboot
# Required-Start:    $local_fs $network
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Provision audio support for the detected SBC hardware
### END INIT INFO
case "${1:-}" in
    start)
        if [ -f /var/log/alternix/audio-install-complete ]; then
            update-rc.d -f alternix-audio-firstboot remove >/dev/null 2>&1 || :
            exit 0
        fi
        mkdir -p /var/log/alternix
        if /usr/local/bin/alternix-audio-fix.sh --install >>/var/log/alternix/audio-firstboot.log 2>&1; then
            echo "Alternix audio hardware provisioning completed."
            update-rc.d -f alternix-audio-firstboot remove >/dev/null 2>&1 || :
        else
            echo "Alternix audio provisioning incomplete; it will retry on a later boot."                 >>/var/log/alternix/audio-firstboot.log
        fi
        ;;
    stop|restart|force-reload) ;;
esac
exit 0
ALT_AUDIO_INIT
    chmod 0755 "${root}/etc/init.d/alternix-audio-firstboot"
}

write_boot_diagnostics() {  # $1 root directory
    local root="$1"
    mkdir -p "${root}/usr/local/sbin" "${root}/etc/init.d"
    cat > "${root}/usr/local/sbin/alternix-boot-diagnostics" <<'ALT_BOOT_DIAG'
#!/bin/sh
LOG=/var/log/alternix/boot-hardware.log
mkdir -p /var/log/alternix
{
    printf '\n===== Alternix boot diagnostics: %s =====\n' "$(date -Is 2>/dev/null || date)"
    printf 'Kernel: '; uname -a
    printf '\nRoot mount:\n'; findmnt /
    printf '\nBoot command line:\n'; cat /proc/cmdline
    printf '\nUSB devices:\n'; lsusb 2>&1 || :
    printf '\nUSB sysfs devices:\n'; ls -l /sys/bus/usb/devices 2>&1 || :
    printf '\nDRM devices/connectors:\n'
    ls -l /dev/dri 2>&1 || :
    for c in /sys/class/drm/card*-HDMI-A-*; do
        [ -d "$c" ] || continue
        printf '\nConnector: %s\n' "$c"
        for attr in status enabled dpms modes; do
            [ -r "$c/$attr" ] && printf '  %s: %s\n' "$attr" "$(tr '\n' ' ' < "$c/$attr")"
        done
        if [ -r "$c/edid" ]; then
            printf '  EDID bytes: '; wc -c < "$c/edid"
            printf '  EDID data: '; od -An -tx1 -N128 "$c/edid" | tr '\n' ' '; printf '\n'
        else
            printf '  EDID: unavailable from DRM connector\n'
        fi
    done
    printf '\nGraphics/USB modules:\n'
    lsmod 2>&1 | grep -E '^(vc4|v3d|drm|xhci|usbhid|hid_generic|usb_storage|uas)' || :
    printf '\nCPUFreq policies:\n'
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        printf '%s governor=%s available=%s current_khz=%s\n' \
            "$(basename "$p")" \
            "$(cat "$p/scaling_governor" 2>/dev/null || echo unavailable)" \
            "$(cat "$p/scaling_available_governors" 2>/dev/null || echo unavailable)" \
            "$(cat "$p/scaling_cur_freq" 2>/dev/null || echo unavailable)"
    done
    printf '\nRelevant kernel messages:\n'
    dmesg 2>&1 | grep -Ei 'usb|xhci|hid|vc4|v3d|drm|hdmi|edid|mode|crtc|hvs|fbcon|simpledrm|firmware|mmc' | tail -n 200 || :
    printf '\nFirmware config:\n'
    grep -E '^(\[pi3\]|\[cm4\]|dtoverlay=vc4|device_tree=|otg_mode=|hdmi_|max_framebuffer)' /boot/firmware/config.txt 2>&1 || :
} >> "$LOG" 2>&1
ALT_BOOT_DIAG
    chmod 0755 "${root}/usr/local/sbin/alternix-boot-diagnostics"
    cat > "${root}/etc/init.d/alternix-boot-diagnostics" <<'ALT_BOOT_INIT'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          alternix-boot-diagnostics
# Required-Start:    $local_fs
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Record SBC boot, USB and display diagnostics
### END INIT INFO
case "${1:-}" in
    start) /usr/local/sbin/alternix-boot-diagnostics ;;
    stop|restart|force-reload) ;;
esac
exit 0
ALT_BOOT_INIT
    chmod 0755 "${root}/etc/init.d/alternix-boot-diagnostics"
}

# The image is deliberately small. On first boot this grows the root
# partition and filesystem to fill the card, then removes itself.
# Growing a mounted ext4 filesystem is supported, so this can run late
# in boot with everything else already up.
write_firstboot() {      # $1 root directory
    mkdir -p "$1/etc/init.d"
    cat > "$1/etc/init.d/alternix-firstboot" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          alternix-firstboot
# Required-Start:    $local_fs
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Grow the root filesystem to fill the card, once
### END INIT INFO

[ "$1" = "start" ] || exit 0

ROOTDEV=$(findmnt -n -o SOURCE /)
PART=$(basename "$ROOTDEV")
NUM=$(cat "/sys/class/block/${PART}/partition" 2>/dev/null)
DISK="/dev/$(basename "$(readlink -f "/sys/class/block/${PART}/..")")"

if [ -n "$NUM" ] && [ -b "$DISK" ]; then
    echo "alternix-firstboot: growing ${ROOTDEV} to fill ${DISK}"
    # growpart exits 1 with "NOCHANGE" when there is nothing to grow,
    # which is not an error worth stopping for.
    growpart "$DISK" "$NUM" || true
    resize2fs "$ROOTDEV" || echo "alternix-firstboot: resize2fs failed" >&2
fi

# Unique machine identity, generated on the real hardware.
[ -s /etc/machine-id ] || dbus-uuidgen --ensure=/etc/machine-id
mkdir -p /var/lib/dbus
[ -e /var/lib/dbus/machine-id ] || ln -s /etc/machine-id /var/lib/dbus/machine-id

# Run once only.
command -v rc-update >/dev/null && rc-update del alternix-firstboot default >/dev/null 2>&1
update-rc.d -f alternix-firstboot remove >/dev/null 2>&1
rm -f /etc/init.d/alternix-firstboot
exit 0
EOF
    chmod 755 "$1/etc/init.d/alternix-firstboot"
}

# First-start setup runs only on tty1, before any user exists. It is a
# keyboard-friendly full-screen dialog rather than a root-owned X session.
# The account's regular Linux password is kept for recovery, console login
# and authorised administrative actions; it is never saved as plaintext.
write_account_setup() {    # $1 root directory
    local root="$1"
    mkdir -p "${root}/usr/local/sbin" "${root}/usr/local/bin" \
             "${root}/etc/profile.d" "${root}/etc/skel/.config/qtile"

    cat > "${root}/usr/local/sbin/alternix-firststart" <<'EOF'
#!/bin/sh
# Runs as root on the initial tty1 only; /sbin/agetty takes over afterwards.
set -u
umask 077
export TERM=linux
# Use a dark, readable newt theme instead of the default bright-blue
# whiptail screen. These are newt's supported named palette entries.
export NEWT_COLORS='
root=white,black
border=lightgray,black
window=white,black
shadow=black,black
title=brightcyan,black
button=black,lightgray
actbutton=white,blue
entry=white,black
label=white,black
textbox=white,black
helpline=lightgray,black
'

# Keep tty1 on the setup screen if a user cancels; do not expose root login.
if ! command -v whiptail >/dev/null 2>&1; then
    echo 'The first-start dialog is missing (whiptail). Setup cannot proceed.'
    sleep 20
    exit 1
fi

message() {
    whiptail --title 'AlternixOS - First start' --msgbox "$1" 12 70
}

while [ ! -s /etc/alternix-autologin-user ]; do
    clear
    message 'Welcome to AlternixOS

Create your own non-root account. This device will automatically log in to that account and open the desktop on every boot.

Your Linux account password is kept for recovery and administrative authentication; it will NOT be requested at normal startup.'

    username=$(whiptail --title 'AlternixOS - Your username' \
        --inputbox 'Choose a username (lowercase letters, digits, - and _).
This will be your Linux account name.' \
        12 70 '' 3>&1 1>&2 2>&3) || continue

    case "$username" in
        ''|*[!a-z0-9_-]*)
            message 'Use only lowercase letters, digits, hyphens and underscores.'
            continue ;;
        [a-z]*) : ;;
        *) message 'The username must start with a lowercase letter.'; continue ;;
    esac
    if [ "${#username}" -gt 32 ] || getent passwd "$username" >/dev/null; then
        message 'That username is too long (32 characters max) or already exists.'
        continue
    fi

    password=$(whiptail --title 'AlternixOS - Recovery password' \
        --passwordbox 'Set your normal Linux account password (minimum 8 characters).
You will need it for recovery and administrative actions, not for automatic login.' \
        12 70 3>&1 1>&2 2>&3) || continue
    if [ "${#password}" -lt 8 ]; then
        unset password
        message 'Choose a password containing at least 8 characters.'
        continue
    fi
    confirm=$(whiptail --title 'AlternixOS - Confirm password' \
        --passwordbox 'Enter your Linux account password again.' \
        11 70 3>&1 1>&2 2>&3) || { unset password; continue; }
    if [ "$password" != "$confirm" ]; then
        unset password confirm
        message 'The passwords do not match. Please try again.'
        continue
    fi
    unset confirm

    if ! whiptail --title 'AlternixOS - Create account' --yesno \
        "Username: $username

Automatically log in on tty1 and launch Qtile (if installed).

Create this account?" \
        12 70; then
        unset password
        continue
    fi

    # Grant only ordinary desktop/device groups that exist in this image.
    # The sudo group requires the password; autologin NEVER gives root.
    groups='sudo'
    for group in audio video render input plugdev netdev dialout; do
        if getent group "$group" >/dev/null 2>&1; then
            groups="$groups,$group"
        fi
    done

    whiptail --title 'AlternixOS - Setting up' --infobox \
        'Creating your account and securing your password...' 8 64
    # The image skeleton is deliberately lightweight: wallpapers, sounds
    # and executable helpers live in /usr/share/alternix, linked into home.
    if ! useradd -m -s /bin/bash -G "$groups" "$username"; then
        unset password
        message 'Account creation failed. Please choose another username.'
        continue
    fi
    if ! printf '%s:%s\n' "$username" "$password" | chpasswd; then
        unset password
        passwd -l "$username" >/dev/null 2>&1 || :
        userdel -r "$username" >/dev/null 2>&1 || :
        message 'Could not set the account password. No automatic login was enabled.'
        continue
    fi
    unset password

    # Commit last: an interrupted or failed account setup never enables
    # password-free login to a partially initialised account.
    printf '%s\n' "$username" > /etc/alternix-autologin-user.new
    chmod 0644 /etc/alternix-autologin-user.new
    mv -f /etc/alternix-autologin-user.new /etc/alternix-autologin-user

    if command -v startx >/dev/null 2>&1; then
        message "Account '$username' created.

The Qtile desktop will now start automatically.

Press OK to continue."
    else
        message "Account '$username' created.

This is a console-only image; no graphical desktop is installed.

Press OK to continue."
    fi
    exit 0
done
exit 0
EOF
    chmod 0755 "${root}/usr/local/sbin/alternix-firststart"

    # SysV init respawns this tty1 launcher. Only the getty (after setup)
    # invokes login/PAM and drops privileges to the non-root account.
    cat > "${root}/usr/local/sbin/alternix-tty1" <<'EOF'
#!/bin/sh
set -u
if [ ! -s /etc/alternix-autologin-user ]; then
    # setsid -c creates a controlling tty for whiptail, -w waits for exit.
    # A cancelled/interrupted wizard never falls through to root login.
    while [ ! -s /etc/alternix-autologin-user ]; do
        /usr/bin/setsid -w -c /usr/local/sbin/alternix-firststart \
            </dev/tty1 >/dev/tty1 2>&1
        [ -s /etc/alternix-autologin-user ] || sleep 2
    done
fi

username=$(sed -n '1p' /etc/alternix-autologin-user)
case "$username" in
    ''|*[!a-z0-9_-]*) exec /sbin/agetty --noclear tty1 linux ;;
esac
if ! getent passwd "$username" >/dev/null 2>&1 || [ "$username" = root ]; then
    exec /sbin/agetty --noclear tty1 linux
fi
exec /sbin/agetty --autologin "$username" --noclear tty1 linux
EOF
    chmod 0755 "${root}/usr/local/sbin/alternix-tty1"

    # Capture both X server and Qtile failures. The first boot can have an
    # incomplete network/time setup; don't repeatedly restart a failing X
    # server, and don't hide the reason from the logged-in desktop user.
    cat > "${root}/usr/local/bin/alternix-start-desktop" <<'EOF'
#!/bin/bash
set -o pipefail
umask 077
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
logdir="$HOME/.cache/Alternix"
mkdir -p "$logdir" || exit 1
log="$logdir/startx.log"
{
    printf '\n===== AlternixOS X startup: %s =====\n' "$(date -Is)"
    printf 'user=%s uid=%s tty=%s\n' "$(id -un)" "$(id -u)" "$(tty)"
    printf 'HOME=%s XDG_RUNTIME_DIR=%s\n' "$HOME" "${XDG_RUNTIME_DIR:-unset}"
    printf 'X server: %s\n' "$(command -v Xorg || command -v X || echo missing)"
    printf 'Qtile: %s\n' "$(command -v qtile || echo missing)"
    printf 'X session file: '; ls -l "$HOME/.xinitrc" 2>&1 || :
    printf 'X server launcher: '; ls -l "$HOME/.xserverrc" 2>&1 || :
    printf 'DRM devices: '; ls -l /dev/dri/card* /dev/dri/renderD* 2>&1 || :
    printf 'Graphics modules: '; lsmod 2>&1 | grep -E '^(vc4|v3d|drm|gpu_sched)' || :
    printf 'Active kernel: '; uname -r
    printf 'Firmware config: '; grep -E '^(\[pi3\]|dtoverlay=vc4|device_tree=)' /boot/firmware/config.txt 2>&1 || :
    printf 'Current sessions:\n'; loginctl list-sessions --no-pager 2>&1 || :
} >> "$log"
# Show a concise diagnostic header before X takes the display.
printf 'Starting AlternixOS Qtile on tty1 (log: %s)\n' "$log"
if [ ! -s "$HOME/.xinitrc" ]; then
    echo 'ERROR: ~/.xinitrc is missing; Qtile has no X session entry point.' | tee -a "$log"
    exit 1
fi
if [ ! -x /usr/bin/startx ]; then
    echo 'ERROR: xinit/startx is missing.' | tee -a "$log"
    exit 1
fi
# Capture the real X exit status rather than that of tee. Avoid a silent
# return to login after an XLibre crash on a slow Pi 3 SD card.
startx -- -nolisten tcp vt1 2>&1 | tee -a "$log"
result=${PIPESTATUS[0]}
if [ "$result" -ne 0 ]; then
    {
        echo
        printf 'AlternixOS: XLibre/Qtile startup failed (exit %s).\n' "$result"
        echo "Full startup log: $log"
        for xlog in "$HOME/.local/share/xorg/Xorg.0.log" /var/log/Xorg.0.log; do
            if [ -r "$xlog" ]; then
                printf '\nX server errors from %s:\n' "$xlog"
                grep -Ei '\(EE\)|Fatal server error|no screens found|Permission denied|Cannot open|No devices detected|No matching' "$xlog" | tail -n 25 || :
                echo "Full X log: $xlog"
            fi
        done
        for qlog in "$HOME/.cache/Alternix/qtile-session.log" "$HOME/.local/share/qtile/qtile.log" "$HOME/.config/qtile/qtile.log"; do
            if [ -r "$qlog" ]; then
                printf '\nQtile errors from %s:\n' "$qlog"
                tail -n 35 "$qlog"
            fi
        done
        echo 'Please collect startx.log and qtile-session.log before changing the graphics configuration.'
        echo 'The desktop did not start; this console is available for diagnostics.'
    } | tee -a "$log"
fi
exit "$result"
EOF
    chmod 0755 "${root}/usr/local/bin/alternix-start-desktop"
    # Match the working x86 ISO: Bash login starts X from ~/.bash_profile,
    # AFTER PAM has completed the login and /etc/profile has initialized the
    # session. A global /etc/profile.d hook can run too early in login setup.
    # Account creation copies this file, including hidden dotfiles, from skel.
    rm -f "${root}/etc/profile.d/alternix-startx.sh"
    cat > "${root}/etc/skel/.bash_profile" <<'EOF'
# Normal login initialization; only the selected autologin account on tty1
# may launch X. Remote logins and root never start a graphical session.
[ ! -r "$HOME/.profile" ] || . "$HOME/.profile"
if [ -z "${DISPLAY:-}" ] && [ -z "${SSH_CONNECTION:-}" ] && \
   [ "$(tty 2>/dev/null)" = /dev/tty1 ] && \
   [ "$(id -u)" -ne 0 ] && [ -x /usr/bin/startx ] && \
   [ -r /etc/alternix-autologin-user ] && \
   [ "$(id -un)" = "$(cat /etc/alternix-autologin-user)" ]; then
    /usr/local/bin/alternix-start-desktop
fi
EOF
    chmod 0644 "${root}/etc/skel/.bash_profile"

    # useradd -m copies this home skeleton, so `startx` launches Qtile,
    # never the default Debian fallback xterm client.
    if [[ ! -s "${root}/etc/skel/.xinitrc" ]]; then
        cat > "${root}/etc/skel/.xinitrc" <<'EOF'
#!/bin/sh
[ -f "$HOME/.Xresources" ] && xrdb -merge "$HOME/.Xresources"
exec dbus-launch --exit-with-session qtile start -b x11
EOF
        chmod 0755 "${root}/etc/skel/.xinitrc"
    fi
    if [[ ! -s "${root}/etc/skel/.xserverrc" ]]; then
        cat > "${root}/etc/skel/.xserverrc" <<'EOF'
#!/bin/sh
server=/usr/bin/Xorg
[ ! -x /usr/bin/X ] || server=/usr/bin/X
exec "$server" -nolisten tcp -keeptty "$@"
EOF
        chmod 0755 "${root}/etc/skel/.xserverrc"
    fi

    if [[ ! -s "${root}/etc/skel/.config/qtile/config.py" ]]; then
        cat > "${root}/etc/skel/.config/qtile/config.py" <<'EOF'
"""Minimal stage-one AlternixOS Qtile session for ARM64."""
from libqtile import bar, layout, widget
from libqtile.config import Drag, Group, Key, Screen
from libqtile.lazy import lazy

mod = "mod4"
terminal = "alacritty"
keys = [
    Key([mod], "Return", lazy.spawn(terminal)),
    Key([mod], "Tab", lazy.next_layout()),
    Key([mod], "h", lazy.layout.left()),
    Key([mod], "l", lazy.layout.right()),
    Key([mod], "j", lazy.layout.down()),
    Key([mod], "k", lazy.layout.up()),
    Key([mod, "shift"], "h", lazy.layout.shuffle_left()),
    Key([mod, "shift"], "l", lazy.layout.shuffle_right()),
    Key([mod, "shift"], "j", lazy.layout.shuffle_down()),
    Key([mod, "shift"], "k", lazy.layout.shuffle_up()),
    Key([mod, "shift"], "space", lazy.window.toggle_floating()),
    Key([mod, "shift"], "q", lazy.window.kill()),
    Key([mod, "control"], "r", lazy.reload_config()),
]
groups = [Group(str(number)) for number in range(1, 6)]
for group in groups:
    keys.extend([
        Key([mod], group.name, lazy.group[group.name].toscreen()),
        Key([mod, "shift"], group.name, lazy.window.togroup(group.name)),
    ])
layouts = [
    layout.Columns(margin=4, border_width=2),
    layout.Max(),
]
widget_defaults = dict(font="DejaVu Sans", fontsize=12, padding=4)
extension_defaults = widget_defaults.copy()
screens = [Screen(top=bar.Bar([
    widget.TextBox("AlternixOS", foreground="#ffffff", padding=12),
    widget.GroupBox(active="#ffffff", inactive="#aaaaaa"),
    widget.WindowName(),
    widget.Clock(format="%a %d %b  %H:%M"),
], 28, background="#18232f"))]
mouse = []
floating_layout = layout.Floating(float_rules=layout.Floating.default_float_rules)
auto_fullscreen = True
focus_on_window_activation = "smart"
EOF
        chmod 0644 "${root}/etc/skel/.config/qtile/config.py"
    fi

    # The standard tty2-tty6 logins remain password-protected for recovery.
    local inittab="${root}/etc/inittab"
    [[ -f "$inittab" ]] || _die "SysVinit /etc/inittab is missing; cannot enable non-root autologin"
    if grep -Eq '^1:[^:]*:respawn:' "$inittab"; then
        sed -i -E 's#^1:[^:]*:respawn:.*#1:2345:respawn:/usr/local/sbin/alternix-tty1#' "$inittab"
    else
        echo '1:2345:respawn:/usr/local/sbin/alternix-tty1' >> "$inittab"
    fi
    [[ "$(grep -c '^1:2345:respawn:/usr/local/sbin/alternix-tty1$' "$inittab")" -eq 1 ]] || \
        _die "Could not configure tty1 first-start / autologin getty"
}

configure_firstboot() {
    _step "Configuring first boot and non-root login"
    write_firstboot "$MNT"
    _svc_enable alternix-firstboot
    write_arm_cpufreq_init "$MNT"
    _svc_enable alternix-cpufreq
    if board_requires_audio_provisioning; then
        write_audio_firstboot "$MNT"
        _svc_enable alternix-audio-firstboot
        [[ -x "${MNT}/etc/init.d/alternix-audio-firstboot" ]] ||
            _die 'First-boot hardware-aware audio provisioning service is missing after installation'
    else
        _info "Skipping first-boot audio provisioning for ${BOARD_NAME}; provisioning is disabled for SBC images."
    fi
    write_boot_diagnostics "$MNT"
    _svc_enable alternix-boot-diagnostics
    write_account_setup "$MNT"

    # No factory/default root password. The new normal account is created
    # with a chosen password at first start, before any autologin is enabled.
    _chroot usermod -L root || _die "Could not lock the root password"
    _ok "First-boot resize and tty1 account setup installed; root password locked."
    if [[ "$WITH_XLIBRE" == "1" ]]; then
        _ok "After setup: tty1 autologin starts Qtile from ~/.bash_profile."
        _ok "X startup diagnostics: ~/.cache/Alternix/startx.log (also printed on tty1)."
    else
        _ok "Console-only image: tty1 automatically logs into the user (no startx)."
    fi
}

# ═══════════════════════════════════════════════════════════════
# Finish
# ═══════════════════════════════════════════════════════════════
finalise() {
    _step "Finalising image"

    # The finished system uses Devuan's round-robin, whatever mirror
    # was used to build it.
    cat > "${MNT}/etc/apt/sources.list" <<EOF
deb [signed-by=${DEVUAN_ARM_KEY}] http://deb.devuan.org/merged ${SUITE} main contrib non-free non-free-firmware
deb [signed-by=${DEVUAN_ARM_KEY}] http://deb.devuan.org/merged ${SUITE}-security main contrib non-free non-free-firmware
deb [signed-by=${DEVUAN_ARM_KEY}] http://deb.devuan.org/merged ${SUITE}-updates main contrib non-free non-free-firmware
EOF

    _chroot apt-get clean
    rm -rf "${MNT}/var/lib/apt/lists/"*
    rm -f "${MNT}/etc/dpkg/dpkg.cfg.d/99-alternix-build" \
          "${MNT}/etc/apt/apt.conf.d/99-alternix-build" \
          "${MNT}/usr/sbin/policy-rc.d" \
          "${MNT}/usr/bin/$(basename "$QEMU_BIN")"

    # Identity that must be unique per board, matching install_copy.sh.
    : > "${MNT}/etc/machine-id"
    rm -f "${MNT}/var/lib/dbus/machine-id"
    : > "${MNT}/etc/resolv.conf"

    # Start the first boot from the build time rather than 1970.
    _chroot fake-hwclock save >/dev/null 2>&1 || true

    # ORDER MATTERS: check the filesystem after unmounting it but before
    # releasing the loop device. Detaching first leaves nothing to check.
    sync
    _unmount_all
    e2fsck -fy "${LOOP}p2" >/dev/null 2>&1
    [[ $? -le 1 ]] || _warn "e2fsck reported problems on the root filesystem"
    _detach

    if [[ "$COMPRESS" == "1" ]]; then
        _info "Compressing (xz)..."
        xz -T0 -3 -f "$IMG" || _die "Compression failed; the raw image is at ${IMG}"
        IMG="${IMG}.xz"
    fi
    _ok "Image written: ${IMG} ($(du -h "$IMG" | cut -f1))"
}

main() {
    trap _cleanup EXIT
    mkdir -p "$BUILD_DIR"
    select_board "$@"
    IMG_HOSTNAME="alternix-${BOARD_ID}"
    check_host
    check_alternix_source
    # Check host DNS/PyPI access before creating a multi-gigabyte image. The
    # target chroot will install these verified source archives offline.
    if [[ "$WITH_ALTERNIXDE" == 1 && "$WITH_XLIBRE" == 1 ]]; then
        _step "Prefetching pinned Qtile ${QTILE_VERSION} sources on build host"
        fetch_pypi_sdist qtile "$QTILE_VERSION" QTILE_SDIST_PATH
        fetch_pypi_py3_wheel qtile-extras "$QTILE_VERSION" QTILE_EXTRAS_WHEEL_PATH
    fi
    create_image
    bootstrap_base
    configure_apt
    install_kernel
    configure_system
    install_xlibre
    install_alternixde
    configure_firstboot
    finalise

    if is_cm4_family_board; then
        local notes="${SCRIPT_DIR}/alternix-${BOARD_ID}-flashing.txt"
        if is_waveshare_cm4_nano_b; then
            cat > "$notes" <<EOF
AlternixOS ARM64 — ${BOARD_NAME}
================================

This profile is specifically for the Waveshare CM4-NANO-B prototype carrier.
It keeps the Nano B USB host setup isolated from generic/final CM4 carrier
profiles. The Waveshare 6.25-inch HDMI touchscreen is enabled by default.

CM4 Lite (microSD)
------------------
1. Write ${IMG##*/} to a microSD card with Raspberry Pi Imager, Rufus in DD
   mode, or dd.
2. Set the Nano B BOOT switch to OFF (normal SD boot; Type-A USB host).
3. Insert the microSD card and install the CM4 Lite module in the carrier.
4. Connect the Nano B's mini-HDMI output to the LCD's HDMI input.
5. Connect the LCD Touch USB cable to the Nano B USB-A host port.
6. Power the Nano B from a stable 5V/2A supply. Ensure the LCD's USB Touch/
   power connection can provide at least 5V/400mA at the panel.

CM4 eMMC
--------
1. Set the Nano B BOOT switch to ON to route USB to the Type-C programming
   interface, then connect it to the host and power the carrier as required.
2. Run Raspberry Pi usbboot/rpiboot on the host so the module eMMC appears
   as a USB mass-storage device.
3. Write this same image to the exposed eMMC device (select it carefully;
   this overwrites its contents).
4. Disconnect the host, set BOOT back to OFF, and power on normally.

The builder only creates the image. It does not invoke rpiboot or write to
an attached SD/eMMC device.

Hardware checks after flashing:
- 6.25-inch HDMI output at 720x1560 and stable panel power
- USB touchscreen/HID detection
- USB host detection in /var/log/alternix/boot-hardware.log
- XLibre/Qtile display geometry in ~/.cache/Alternix/waveshare-xrandr.log
- X11 DPMS state in ~/.cache/Alternix/waveshare-xset.log
EOF
        else
            cat > "$notes" <<EOF
AlternixOS ARM64 — ${BOARD_NAME}
================================

This image targets a CM4-family module with a carrier-specific boot profile.
The Waveshare 6.25-inch HDMI touchscreen is enabled by default. USB host
wiring and recovery access depend on the actual carrier board.

CM4 Lite (microSD)
-----------------
1. Write ${IMG##*/} to a microSD card with Raspberry Pi Imager, Rufus in DD
   mode, or dd.
2. Insert the card into the carrier's microSD slot and boot with the carrier
   configured for normal SD boot.

CM4 eMMC
--------
1. Use the carrier's documented USB boot/recovery method to expose the CM4
   eMMC to the host (where that carrier supports USB boot).
2. Run Raspberry Pi usbboot/rpiboot on the host so the module eMMC appears
   as a USB mass-storage device.
3. Write this same image to the exposed eMMC device (select it carefully;
   this overwrites its contents).
4. Restore the carrier's normal boot mode and power on.

The builder only creates the image. It does not invoke rpiboot or write to
an attached SD/eMMC device. Carrier-specific USB host/recovery wiring must
be checked against that carrier's hardware documentation.

Hardware checks after flashing:
- Carrier HDMI output and USB host/HID detection
- Waveshare 6.25-inch HDMI mode and USB touchscreen
- /var/log/alternix/boot-hardware.log
- XLibre/Qtile display geometry in ~/.cache/Alternix/waveshare-xrandr.log
- X11 DPMS state in ~/.cache/Alternix/waveshare-xset.log
EOF
        fi
        _ok "CM4 flashing notes written: ${notes}"
    fi

    echo ""
    echo "  ══════════════════════════════════════════════════════════"
    echo "  Alternix SBC image built for ${BOARD_NAME}: ${IMG}"
    echo ""
    echo "  Write it with Raspberry Pi Imager (\"Use custom\"), Rufus,"
    echo "  or:  xzcat ${IMG} | sudo dd of=/dev/sdX bs=4M status=progress"
    echo ""
    if is_cm4_family_board; then
        echo "  CM4 Lite: microSD; CM4 eMMC: USB boot/recovery + rpiboot (see flashing notes)."
        echo "  No eMMC flashing is performed by the builder."
    elif [[ "$BOOT_SCHEME" == pi ]]; then
        echo "  Raspberry Pi firmware boot image; write to SD or supported USB storage."
    else
        echo "  U-Boot was embedded for ${BOARD_NAME}; test boot on real hardware."
    fi
    echo ""
    echo "  First boot: create your non-root user and recovery password on tty1."
    echo "  Future boots: automatic user login and Qtile desktop (if X is enabled)."
    if [[ "$WITH_ALTERNIXDE" == 1 ]]; then
        echo "  AlternixDE native ARM app builds came from: ${ALT_SRC}"
    fi
    echo "  Ctrl+Alt+F2: password-protected recovery console (tty2)."
    echo "  In Qtile: Super+Enter launches Alacritty."
    echo "  ══════════════════════════════════════════════════════════"
}

# Run only when executed, not when sourced, so the functions above can
# be tested individually.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    mkdir -p "$BUILD_DIR"
    main "$@" 2>&1 | tee "$LOG"
    exit "${PIPESTATUS[0]}"
fi
