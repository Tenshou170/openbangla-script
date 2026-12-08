#!/usr/bin/env bash
#
# OpenBangla Keyboard installer for fcitx5.
#
# Builds the upstream "develop" branch, which is the branch that carries
# fcitx5 support (the 2.0.0 release predates it and is not usable here).
#
# Usage: bash fcitx5.sh [--help] [--keep]

set -euo pipefail

readonly BACKEND="fcitx5"
readonly REPO_URL="https://github.com/OpenBangla/OpenBangla-Keyboard.git"
readonly REPO_BRANCH="develop"
readonly INSTALL_PREFIX="/usr"
readonly MIN_RUST="1.70.0"

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/openbangla-keyboard"
SRC_DIR="$CACHE_DIR/source"
BUILD_DIR="$CACHE_DIR/build"
LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/openbangla-keyboard/install.log"

KEEP_SOURCES=0
SUDO=""
PKG_MANAGER=""
BUILD_REV=""
JOBS="$(command -v nproc >/dev/null 2>&1 && nproc || echo 2)"


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    red=$'\e[1;31m' green=$'\e[1;32m' yellow=$'\e[1;33m'
    magenta=$'\e[1;1;35m' cyan=$'\e[1;36m' orange=$'\e[38;5;214m' end=$'\e[0m'
else
    red="" green="" yellow="" magenta="" cyan="" orange="" end=""
fi

attention() { printf '%s %s\n' "${orange}[ ATTENTION ]${end}"  "$*"; }
action()    { printf '%s %s\n' "${green}[ ACTION ]${end}"      "$*"; }
note()      { printf '%s %s\n' "${magenta}[ NOTE ]${end}"      "$*"; }
success()   { printf '%s %s\n' "${cyan}[ DONE ]${end}"         "$*"; }
warn()      { printf '%s %s\n' "${yellow}[ WARNING ]${end}"    "$*" >&2; }
die()       { printf '%s %s\n' "${red}[ ERROR ]${end}"         "$*" >&2; exit 1; }

usage() {
    cat <<EOF
OpenBangla Keyboard installer — fcitx5 backend
Builds and installs the upstream '$REPO_BRANCH' branch into $INSTALL_PREFIX.

Usage: bash fcitx5.sh [options]

Options:
  -h, --help    Show this help and exit
  -k, --keep    Keep the downloaded source and build tree
                ($CACHE_DIR)

The script installs build dependencies with your package manager, clones
upstream, and builds with -DENABLE_FCITX=ON -DENABLE_IBUS=OFF. It needs a
regular user account with sudo rights, an internet connection, and enough
disk space for a Qt5 + Rust build.

Log: $LOG_FILE
EOF
}

display_banner() {
    [[ -t 1 ]] || return 0
    clear 2>/dev/null || true
    cat << "EOF"
  ____                   ___                    __
 / __ \ ___  ___  ___   / _ ) ___ _ ___  ___ _ / /___ _
/ /_/ // _ \/ -_)/ _ \ / _  |/ _ `// _ \/ _ `// // _ `/
\____// .__/\__//_//_//____/ \_,_//_//_/\_, //_/ \_,_/
     /_/                               /___/
   __ __            __                      __
  / //_/___  __ __ / /  ___  ___ _ ____ ___/ /
 / ,<  / -_)/ // // _ \/ _ \/ _ `// __// _  /
/_/|_| \__/ \_, //_.__/\___/\_,_//_/   \_,_/
           /___/
EOF
    printf '\n\n'
}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log_run() {
    printf '\n$ %s\n' "$*" >>"$LOG_FILE"
    "$@" 2>&1 | tee -a "$LOG_FILE"
}

cleanup() {
    if (( KEEP_SOURCES == 0 )) && [[ -d "$CACHE_DIR" ]]; then
        rm -rf -- "$CACHE_DIR" || true
    fi
}

version_ge() {  # version_ge A B -> true when A >= B
    awk -v a="$1" -v b="$2" 'BEGIN {
        na = split(a, x, "."); nb = split(b, y, ".")
        for (i = 1; i <= 3; i++) { x[i] += 0; y[i] += 0 }
        for (i = 1; i <= 3; i++) {
            if (x[i] > y[i]) exit 0
            if (x[i] < y[i]) exit 1
        }
        exit 0
    }'
}

detect_package_manager() {
    local candidate
    for candidate in pacman dnf zypper xbps-install apt-get eopkg apk; do
        if command -v "$candidate" >/dev/null 2>&1; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

parse_args() {
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            -k|--keep) KEEP_SOURCES=1 ;;
            *) usage >&2; die "Unknown option: $1" ;;
        esac
        shift
    done
}


# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

preflight() {
    (( BASH_VERSINFO[0] >= 4 )) || die "bash 4 or newer is required (found $BASH_VERSION)."

    mkdir -p "$(dirname "$LOG_FILE")"
    {
        printf '\n===== %s =====\n' "$(date -Is 2>/dev/null || date)"
        printf 'backend : %s\n' "$BACKEND"
        printf 'host    : %s\n' "$(uname -srm)"
        printf 'branch  : %s\n' "$REPO_BRANCH"
    } >>"$LOG_FILE"

    if [[ $EUID -eq 0 ]]; then
        SUDO=""
        warn "Running as root. Build output will be owned by root and rustup (if needed) installs into /root."
    else
        command -v sudo >/dev/null 2>&1 \
            || die "sudo is required. Install sudo and re-run as a regular user."
        SUDO="sudo"
        # Ask for the password now, so a 10-minute build cannot stall on a prompt.
        $SUDO -v || die "Could not obtain sudo privileges."
    fi

    # git itself is installed together with the other build dependencies.
    PKG_MANAGER="$(detect_package_manager)" \
        || die "No supported package manager found (looked for pacman, dnf, zypper, xbps-install, apt-get, eopkg, apk)."

    # 'pacman -Qq rust' also answers with rustup, which provides rust; only
    # the real package is a conflict.
    if [[ $PKG_MANAGER == pacman && "$(pacman -Qq rust 2>/dev/null)" == rust ]]; then
        warn "The 'rust' package is installed and conflicts with 'rustup'. If the dependency step fails, remove it with: sudo pacman -R rust"
    fi
}

install_dependencies() {
    attention "Installing build dependencies with $PKG_MANAGER."
    # Upstream's CMakeLists requires Qt5 Widgets, Network *and* Svg; Svg is a
    # separate development package on every distribution listed below.
    case "$PKG_MANAGER" in
        pacman)
            log_run $SUDO pacman -S --needed --noconfirm \
                base-devel rustup cmake qt5-base qt5-svg zstd git \
                fcitx5 fcitx5-configtool fcitx5-qt fcitx5-gtk \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        dnf)
            log_run $SUDO dnf install -y \
                @development-tools rust cargo cmake \
                qt5-qtbase-devel qt5-qtsvg-devel qt5-qtdeclarative-devel \
                libzstd-devel git \
                fcitx5 fcitx5-devel fcitx5-configtool \
                fcitx5-qt5 fcitx5-qt6 fcitx5-gtk3 fcitx5-gtk4 \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        zypper)
            log_run $SUDO zypper install -y \
                patterns-devel-base-devel_basis gcc gcc-c++ make cmake rust cargo \
                libQt5Core-devel libQt5Widgets-devel libQt5Network-devel libQt5Svg-devel \
                libzstd-devel libzstd1 git \
                fcitx5 fcitx5-devel fcitx5-configtool \
                fcitx5-qt5 fcitx5-qt6 fcitx5-gtk3 fcitx5-gtk4 \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        xbps-install)
            log_run $SUDO xbps-install -y \
                base-devel make cmake rust cargo \
                qt5-devel qt5-svg-devel qt5-declarative-devel libzstd-devel git \
                fcitx5 libfcitx5-devel fcitx5-configtool \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        apt-get)
            log_run $SUDO apt-get update \
                || die "apt-get update failed (see $LOG_FILE)"
            log_run $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y \
                build-essential pkg-config rustc cargo curl cmake \
                qtbase5-dev qtbase5-dev-tools libqt5svg5-dev libzstd-dev git \
                fcitx5 libfcitx5core-dev fcitx5-config-qt \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        eopkg)
            # eopkg refuses to install from a stale index, so refresh it first.
            log_run $SUDO eopkg update-repo \
                || die "eopkg update-repo failed (see $LOG_FILE)"
            log_run $SUDO eopkg install -y -c system.devel rust qt5-base-devel qt5-svg-devel \
                zstd-devel git fcitx5 fcitx5-devel fcitx5-qt fcitx5-configtool \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        apk)
            log_run $SUDO apk add \
                build-base gcc g++ cmake rust cargo pkgconf curl git zstd-dev \
                qt5-qtbase-dev qt5-qttools-dev qt5-qtdeclarative-dev qt5-qtsvg-dev \
                fcitx5 fcitx5-dev fcitx5-qt fcitx5-gtk3 fcitx5-configtool gettext-dev \
                || die "Dependency installation failed (see $LOG_FILE)"
            ;;
        *)
            die "Unsupported package manager: $PKG_MANAGER"
            ;;
    esac
}

ensure_modern_rust() {
    local have="" configured=""

    have="$(rustc --version 2>/dev/null | awk '{print $2}')" || true
    if [[ -n $have ]] && version_ge "$have" "$MIN_RUST"; then
        note "Using the rustc already on this system: $have (minimum required: $MIN_RUST)."
        return 0
    fi

    if command -v rustup >/dev/null 2>&1; then
        # Guard: a rustup that is already configured belongs to its owner.
        # Never reinstall its toolchains and never change its default.
        configured="$(rustup default 2>/dev/null | awk '/\(default\)/ {print $1; exit}')" || true
        if [[ -n $configured ]]; then
            die "rustup is already configured on this machine (default toolchain: $configured) and provides rustc ${have:-that does not run}, which is older than the required $MIN_RUST.
       Refusing to modify your rustup setup. Fix it yourself and re-run, either:
           rustup update
           rustup default <a toolchain newer than $MIN_RUST>
       or use a newer toolchain for this build only:
           RUSTUP_TOOLCHAIN=<toolchain> (then run the script again)"
        fi
        note "rustup is installed but has no default toolchain; configuring the stable one."
    else
        note "rustc ${have:-is not installed}; installing rustup."
        log_run bash -c 'curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path' \
            || die "rustup installation failed (see $LOG_FILE)"
        export PATH="$HOME/.cargo/bin:$PATH"
        hash -r 2>/dev/null || true
    fi

    # Only reached when rustup has no default toolchain. Installing into a
    # stable toolchain that already exists would trigger an update of it.
    if ! rustup toolchain list 2>/dev/null | grep -q '^stable'; then
        log_run rustup toolchain install stable --profile minimal \
            || die "rustup could not install the stable toolchain (see $LOG_FILE)"
    fi
    log_run rustup default stable \
        || die "rustup could not set stable as the default toolchain (see $LOG_FILE)"
    hash -r 2>/dev/null || true

    have="$(rustc --version 2>/dev/null | awk '{print $2}')" || true
    [[ -n $have ]] && version_ge "$have" "$MIN_RUST" \
        || die "rustup did not provide rustc >= $MIN_RUST (got: ${have:-nothing})."
    success "rustc $have available via rustup."
}

build_and_install() {
    command -v git >/dev/null 2>&1 \
        || die "git is still missing after installing dependencies (see $LOG_FILE)"

    if [[ -d "$CACHE_DIR" ]]; then
        note "Removing the previous source and build tree at $CACHE_DIR"
        rm -rf -- "$CACHE_DIR" || die "Could not remove $CACHE_DIR"
    fi
    mkdir -p "$CACHE_DIR"

    action "Cloning OpenBangla Keyboard ($REPO_BRANCH branch)."
    log_run git clone --depth 1 --branch "$REPO_BRANCH" \
        --recurse-submodules --shallow-submodules "$REPO_URL" "$SRC_DIR" \
        || die "Could not clone $REPO_URL (see $LOG_FILE)"

    BUILD_REV="$(git -C "$SRC_DIR" describe --tags --always --long 2>/dev/null \
        || git -C "$SRC_DIR" rev-parse --short HEAD)"

    action "Configuring the build (backend: $BACKEND)."
    log_run cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$INSTALL_PREFIX" \
        -DENABLE_FCITX=ON \
        -DENABLE_IBUS=OFF \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        || die "CMake configuration failed (see $LOG_FILE)"

    action "Compiling with $JOBS jobs."
    log_run cmake --build "$BUILD_DIR" --parallel "$JOBS" \
        || die "Build failed (see $LOG_FILE)"

    action "Installing into $INSTALL_PREFIX."
    log_run $SUDO cmake --install "$BUILD_DIR" \
        || die "Installation failed (see $LOG_FILE)"
}

verify_install() {
    local found=0 path
    for path in \
        "$INSTALL_PREFIX"/lib*/fcitx5/*openbangla* \
        "$INSTALL_PREFIX"/lib*/fcitx5/*OpenBangla* \
        "$INSTALL_PREFIX"/share/fcitx5/addon/*openbangla* \
        "$INSTALL_PREFIX"/share/fcitx5/inputmethod/*openbangla*; do
        [[ -e $path ]] && found=1
    done

    if (( found )); then
        success "Verified: OpenBangla files are present under $INSTALL_PREFIX."
    else
        warn "Could not find the installed files at the expected paths; the upstream layout may have changed. Check $INSTALL_PREFIX/lib*/fcitx5."
    fi
}

print_next_steps() {
    success "OpenBangla Keyboard ($BUILD_REV) installed for fcitx5."
    note "Install log: $LOG_FILE"
    if [[ $PKG_MANAGER == eopkg ]]; then
        # Solus has no fcitx5-gtk package, so GTK apps never load an fcitx5 module.
        warn "Solus does not package fcitx5-gtk, so GTK applications (e.g. GNOME apps, GIMP) cannot use fcitx5 there. Typing Bengali in those apps may not work; Qt apps are covered by fcitx5-qt."
    fi
    cat <<EOF

Next steps:
  1. Log out and back in (or reboot) so fcitx5 picks up the new addon.
  2. Open 'fcitx5-configtool', go to "Input Method", search for "openbangla"
     and add it.
  3. In "Global Options", set a shortcut to switch input methods.
  4. KDE Plasma: System Settings -> Virtual Keyboard -> select fcitx5.
  5. If typing only fails in browsers or LibreOffice, add this to
     /etc/environment and log in again:
         GTK_IM_MODULE=fcitx
         QT_IM_MODULE=fcitx
         XMODIFIERS=@im=fcitx

Uninstall (sources are kept only when installed with --keep):
    cmake --build $BUILD_DIR --target uninstall

EOF
}

main() {
    parse_args "$@"
    display_banner
    trap cleanup EXIT
    preflight
    install_dependencies
    ensure_modern_rust
    build_and_install
    verify_install
    print_next_steps
}

main "$@"
