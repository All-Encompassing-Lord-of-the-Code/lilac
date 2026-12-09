#!/usr/bin/env bash
#
# lilac-ctl.sh - automates building lilac and applying it on a ChromeOS device.
#
# Usage:
#   ./lilac-ctl.sh build
#       Run on a normal Linux build host. Installs protobuf/openssl dev
#       packages if missing, generates the protobuf bindings, and builds
#       ./lilac (the compiled binary lives in the repo root, one level up
#       from this script).
#
#   ./lilac-ctl.sh deploy [options]
#       Run AS ROOT on the ChromeOS device itself, in the dev-mode shell
#       (crosh -> shell -> sudo bash scripts/lilac-ctl.sh deploy), with
#       rootfs verification already removed. Sets the release channel,
#       adds the chrome flag, patches every policy.* file in
#       /var/lib/devicesettings, and (optionally) restarts the UI.
#
# deploy options:
#   --bin PATH             path to the lilac binary (default: auto-detected
#                          next to this script, or in the repo root)
#   --devicesettings DIR   policy directory (default: /var/lib/devicesettings)
#   --restart              also disable wifi and run `restart ui` at the end
#   --dry-run              show what would change, write nothing
#   --yes                  skip confirmation prompts
#   -h, --help             show this help
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

log()  { echo "[lilac-ctl] $*"; }
err()  { echo "[lilac-ctl] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# ---------------------------------------------------------------------------
# build: run on a normal Linux build host
# ---------------------------------------------------------------------------
cmd_build() {
    log "checking build dependencies..."

    local need_pkgs=()
    command -v protoc  >/dev/null 2>&1 || need_pkgs+=("protoc")
    command -v g++     >/dev/null 2>&1 || need_pkgs+=("g++")
    command -v pkg-config >/dev/null 2>&1 || need_pkgs+=("pkg-config")
    pkg-config --exists protobuf 2>/dev/null || need_pkgs+=("protobuf-dev")
    [ -f /usr/include/openssl/evp.h ] || need_pkgs+=("openssl-dev")

    if [ "${#need_pkgs[@]}" -gt 0 ]; then
        log "missing: ${need_pkgs[*]}"
        install_packages
    else
        log "all build dependencies present."
    fi

    log "generating protobuf bindings..."
    (cd "$REPO_DIR" && make proto)

    log "building lilac..."
    (cd "$REPO_DIR" && make)

    if [ -x "$REPO_DIR/lilac" ]; then
        log "build succeeded: $REPO_DIR/lilac"
    else
        die "build finished but $REPO_DIR/lilac was not produced"
    fi
}

install_packages() {
    local sudo_cmd=""
    [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo_cmd="sudo"

    if command -v apt-get >/dev/null 2>&1; then
        log "detected apt (Debian/Ubuntu); installing build-essential, protobuf-compiler, libprotobuf-dev, libssl-dev, pkg-config..."
        $sudo_cmd apt-get update
        $sudo_cmd apt-get install -y build-essential protobuf-compiler libprotobuf-dev libssl-dev pkg-config
    elif command -v pacman >/dev/null 2>&1; then
        log "detected pacman (Arch); installing base-devel, protobuf, openssl, pkgconf..."
        $sudo_cmd pacman -Sy --needed --noconfirm base-devel protobuf openssl pkgconf
    elif command -v dnf >/dev/null 2>&1; then
        log "detected dnf (Fedora); installing gcc-c++, protobuf-compiler, protobuf-devel, openssl-devel, pkgconf-pkg-config..."
        $sudo_cmd dnf install -y gcc-c++ protobuf-compiler protobuf-devel openssl-devel pkgconf-pkg-config
    elif command -v zypper >/dev/null 2>&1; then
        log "detected zypper (openSUSE); installing gcc-c++, protobuf-devel, libopenssl-devel, pkg-config..."
        $sudo_cmd zypper install -y gcc-c++ protobuf-devel libopenssl-devel pkg-config
    else
        die "no supported package manager found (looked for apt-get, pacman, dnf, zypper); install protoc, a C++ toolchain, libprotobuf headers and libssl headers manually, then re-run."
    fi
}

# ---------------------------------------------------------------------------
# deploy: run AS ROOT on the ChromeOS device
# ---------------------------------------------------------------------------

LILAC_BIN=""
DEVICESETTINGS_DIR="/var/lib/devicesettings"
DO_RESTART=0
DRY_RUN=0
ASSUME_YES=0

find_lilac_bin() {
    if [ -n "$LILAC_BIN" ]; then
        # Resolve to an absolute path now: patch_policies() later cd's into
        # the devicesettings directory, so a relative --bin path would
        # otherwise stop working out from under us.
        [ -x "$LILAC_BIN" ] || die "--bin $LILAC_BIN is not an executable file"
        LILAC_BIN="$(cd "$(dirname "$LILAC_BIN")" && pwd)/$(basename "$LILAC_BIN")"
        return
    fi
    local candidates=(
        "$SCRIPT_DIR/lilac"
        "$REPO_DIR/lilac"
        "./lilac"
    )
    for c in "${candidates[@]}"; do
        if [ -x "$c" ]; then
            LILAC_BIN="$(cd "$(dirname "$c")" && pwd)/$(basename "$c")"
            return
        fi
    done
    die "couldn't find a built 'lilac' binary. Build it first (on a Linux box: ./lilac-ctl.sh build), copy it next to this script or onto the device, or pass --bin PATH."
}

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local prompt="$1"
    read -r -p "[lilac-ctl] $prompt [y/N] " reply
    case "$reply" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

run_or_dry() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

check_rootfs_writable() {
    if [ ! -w /etc ]; then
        die "/etc is not writable. Remove rootfs verification first:
    sudo /usr/share/vboot/bin/make_dev_ssd.sh --remove_rootfs_verification --partitions 4
    sudo reboot
then re-run this script."
    fi
    local testfile="/etc/.lilac-ctl-write-test"
    if ! ( touch "$testfile" 2>/dev/null && rm -f "$testfile" 2>/dev/null ); then
        die "/etc looks read-only (rootfs verification is probably still enabled). See the note above."
    fi
}

set_release_channel() {
    local f=/etc/lsb-release
    [ -f "$f" ] || die "$f not found; is this actually a ChromeOS device?"

    if [ "$DRY_RUN" -eq 0 ] && [ ! -f "${f}.lilac-orig" ]; then
        cp -p "$f" "${f}.lilac-orig"
        log "backed up $f -> ${f}.lilac-orig"
    fi

    if grep -q '^CHROMEOS_RELEASE_TRACK=' "$f"; then
        if grep -q '^CHROMEOS_RELEASE_TRACK=testimage-channel$' "$f"; then
            log "release channel already set to testimage-channel"
            return
        fi
        log "setting CHROMEOS_RELEASE_TRACK=testimage-channel in $f"
        if [ "$DRY_RUN" -eq 0 ]; then
            sed -i 's/^CHROMEOS_RELEASE_TRACK=.*/CHROMEOS_RELEASE_TRACK=testimage-channel/' "$f"
        else
            echo "[dry-run] sed -i 's/^CHROMEOS_RELEASE_TRACK=.*/CHROMEOS_RELEASE_TRACK=testimage-channel/' $f"
        fi
    else
        log "appending CHROMEOS_RELEASE_TRACK=testimage-channel to $f"
        run_or_dry bash -c "echo CHROMEOS_RELEASE_TRACK=testimage-channel >> $f"
    fi
}

set_chrome_flag() {
    local f=/etc/chrome_dev.conf
    local flag="--disable-policy-key-verification"

    if [ ! -f "$f" ]; then
        log "$f does not exist; creating it"
        run_or_dry bash -c "printf '%s\n' '$flag' > $f"
        return
    fi

    if [ "$DRY_RUN" -eq 0 ] && [ ! -f "${f}.lilac-orig" ]; then
        cp -p "$f" "${f}.lilac-orig"
        log "backed up $f -> ${f}.lilac-orig"
    fi

    if grep -qxF -- "$flag" "$f"; then
        log "chrome flag $flag already present in $f"
    else
        log "appending $flag to $f"
        run_or_dry bash -c "echo '$flag' >> $f"
    fi
}

patch_policies() {
    [ -d "$DEVICESETTINGS_DIR" ] || die "$DEVICESETTINGS_DIR not found"
    cd "$DEVICESETTINGS_DIR"

    # Run lilac with a *relative* filename (not an absolute path): lilac
    # writes its owner.key next to the input file by string-concatenating
    # the parent directory, which only comes out right for a relative
    # path run from inside the target directory.
    local files=()
    for f in policy.*; do
        [ -e "$f" ] || continue
        case "$f" in
            *.lilac-orig|*.key) continue ;;
        esac
        files+=("$f")
    done

    [ "${#files[@]}" -gt 0 ] || die "no policy.* files found in $DEVICESETTINGS_DIR"

    log "found ${#files[@]} policy file(s) in $DEVICESETTINGS_DIR: ${files[*]}"

    for f in "${files[@]}"; do
        if [ ! -f "${f}.lilac-orig" ]; then
            run_or_dry cp -p "$f" "${f}.lilac-orig"
        fi
        log "patching $f"
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] $LILAC_BIN $f patch"
        else
            "$LILAC_BIN" "$f" patch
        fi
    done

    if [ "$DRY_RUN" -eq 0 ]; then
        log "produced owner.key in $DEVICESETTINGS_DIR:"
        ls -l "$DEVICESETTINGS_DIR"/owner.key 2>/dev/null || log "(no owner.key found - check lilac's output above)"
    fi
}

wifi_off() {
    log "disabling wifi..."
    if command -v iw >/dev/null 2>&1; then
        local ifaces
        ifaces="$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}')"
        for i in $ifaces; do
            run_or_dry ip link set "$i" down
        done
    fi
    # Best effort; ChromeOS also runs its own connectivity stack.
    run_or_dry bash -c "stop wpasupplicant 2>/dev/null || true"
}

restart_ui() {
    log "restarting UI (this will end the current session)..."
    run_or_dry bash -c "restart ui"
}

cmd_deploy() {
    [ "$(id -u)" -eq 0 ] || die "deploy must be run as root (sudo bash $0 deploy ...)"

    find_lilac_bin
    log "using lilac binary: $LILAC_BIN"

    check_rootfs_writable

    if [ "$DRY_RUN" -eq 1 ]; then
        log "--dry-run: no files will be modified"
    fi

    if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        confirm "This will modify /etc/lsb-release, /etc/chrome_dev.conf, and every policy.* file in $DEVICESETTINGS_DIR. Continue?" \
            || die "aborted."
    fi

    set_release_channel
    set_chrome_flag
    patch_policies

    if [ "$DO_RESTART" -eq 1 ]; then
        if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
            confirm "About to turn off wifi and run 'restart ui', ending this session. Continue?" \
                || { log "skipping restart; run it yourself when ready."; return; }
        fi
        wifi_off
        restart_ui
    else
        cat <<EOF

[lilac-ctl] Done patching. To apply, when you're ready:
    sudo ip link set <wifi-iface> down   # or: sudo stop wpasupplicant
    sudo restart ui

(this will log you out / restart the Chrome session)
EOF
    fi
}

# ---------------------------------------------------------------------------
# arg parsing
# ---------------------------------------------------------------------------
[ "$#" -ge 1 ] || usage 1
cmd="$1"; shift

case "$cmd" in
    build)
        cmd_build
        ;;
    deploy)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --bin) LILAC_BIN="$2"; shift 2 ;;
                --devicesettings) DEVICESETTINGS_DIR="$2"; shift 2 ;;
                --restart) DO_RESTART=1; shift ;;
                --dry-run) DRY_RUN=1; shift ;;
                --yes) ASSUME_YES=1; shift ;;
                -h|--help) usage 0 ;;
                *) die "unknown deploy option: $1" ;;
            esac
        done
        cmd_deploy
        ;;
    -h|--help)
        usage 0
        ;;
    *)
        err "unknown command: $cmd"
        usage 1
        ;;
esac
