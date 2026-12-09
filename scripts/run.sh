#!/usr/bin/env bash
#
# run.sh - installs lilac from a prebuilt GitHub Release asset and applies
# it on a ChromeOS device.
#
# Run AS ROOT on the ChromeOS device itself, in the dev-mode shell
# (crosh -> shell -> sudo bash run.sh ...), with rootfs verification
# already removed. With NO ARGUMENTS it downloads the hardcoded release
# binary below, auto-installing anything it needs along the way, sets the
# release channel, adds the chrome flag, patches every policy.* file in
# /var/lib/devicesettings, and prints how to apply it. That's the normal
# way to run this: just `sudo bash run.sh`.
#
# Usage:
#   sudo bash run.sh
#   sudo bash run.sh [options]
#
# Download options (only needed to override the hardcoded default below):
#   --repo OWNER/NAME      public GitHub repo to fetch the release from
#   --tag TAG               release tag to use
#   --asset NAME            release asset name
#                         (passing any of --repo/--tag/--asset switches
#                         from the hardcoded direct link to a live GitHub
#                         API lookup, which needs python3)
#   --sha256 HASH           verify the downloaded binary against this
#                         sha256 before running it as root (defaults to
#                         the hardcoded release's hash; cleared if you
#                         override --repo/--tag/--asset without also
#                         passing a new --sha256)
#   --url URL               skip the GitHub API entirely and download the
#                         binary straight from this URL
#   --bin PATH               skip downloading; use this already-present
#                         local binary instead
#   --no-install-deps       don't try to auto-install missing tools
#                         (emerge/curl/wget/python3/sha256sum); just use
#                         whatever's already on the device, or fail
#
# Deploy options (same meaning as before):
#   --devicesettings DIR   policy directory (default: /var/lib/devicesettings)
#   --restart               also disable wifi and run `restart ui` at the end
#   --dry-run               show what would change, write nothing
#   --yes                   skip confirmation prompts
#   -h, --help               show this help
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log()  { echo "[run] $*"; }
err()  { echo "[run] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    sed -n '2,41p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# Hardcoded default: the release published for this repo. Running with no
# arguments at all uses this directly - no GitHub API call, no python3
# needed, just curl (or a fallback - see download_file()).
DEFAULT_REPO="All-Encompassing-Lord-of-the-Code/lilac"
DEFAULT_TAG="v1"
DEFAULT_ASSET="lilac"
DEFAULT_URL="https://github.com/$DEFAULT_REPO/releases/download/$DEFAULT_TAG/$DEFAULT_ASSET"
DEFAULT_SHA256="10bd1d3c600f0568229ec05fc5204cfd819c911231d1e2201d9bd4ed88397e80"

REPO="$DEFAULT_REPO"
TAG="$DEFAULT_TAG"
ASSET_NAME="$DEFAULT_ASSET"
EXPECT_SHA256="$DEFAULT_SHA256"
DIRECT_URL=""
LILAC_BIN=""
DEVICESETTINGS_DIR="/var/lib/devicesettings"
DO_RESTART=0
DRY_RUN=0
ASSUME_YES=0
INSTALL_DEPS=1
CUSTOMIZED=0    # set once --repo/--tag/--asset is passed: switches to a
                # live API lookup instead of the hardcoded direct link
SHA256_EXPLICIT=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repo) REPO="$2"; CUSTOMIZED=1; shift 2 ;;
        --tag) TAG="$2"; CUSTOMIZED=1; shift 2 ;;
        --asset) ASSET_NAME="$2"; CUSTOMIZED=1; shift 2 ;;
        --sha256) EXPECT_SHA256="$2"; SHA256_EXPLICIT=1; shift 2 ;;
        --url) DIRECT_URL="$2"; shift 2 ;;
        --bin) LILAC_BIN="$2"; shift 2 ;;
        --devicesettings) DEVICESETTINGS_DIR="$2"; shift 2 ;;
        --restart) DO_RESTART=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --yes) ASSUME_YES=1; shift ;;
        --no-install-deps) INSTALL_DEPS=0; shift ;;
        -h|--help) usage 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

# The hardcoded sha256 only matches the hardcoded release. If the user
# pointed at a different repo/tag/asset without also giving a new hash,
# verifying against the old one would always fail - drop it instead.
if [ "$CUSTOMIZED" -eq 1 ] && [ "$SHA256_EXPLICIT" -eq 0 ]; then
    EXPECT_SHA256=""
fi

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local prompt="$1"
    read -r -p "[run] $prompt [y/N] " reply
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

# ---------------------------------------------------------------------------
# dependencies.
#
# ChromeOS dev/test images can fetch packages on demand via dev_install
# (which bootstraps emerge, Gentoo's package manager) + emerge itself.
# Strategy for everything this script might need (curl, python3,
# sha256sum): 1) use it if it's already there, 2) otherwise get emerge
# working and emerge it, 3) if that's not possible (no dev_install, no
# network to the package server, whatever), fall back to doing the same
# job a different, more manual way instead of just giving up.
# ---------------------------------------------------------------------------
ensure_emerge() {
    command -v emerge >/dev/null 2>&1 && return 0
    [ "$INSTALL_DEPS" -eq 1 ] || return 1
    command -v dev_install >/dev/null 2>&1 || return 1
    log "bootstrapping dev_install to get emerge working..."
    run_or_dry bash -c "yes | dev_install" \
        || log "dev_install didn't exit cleanly (often fine if it's already set up); continuing"
    [ "$DRY_RUN" -eq 1 ] && return 0
    command -v emerge >/dev/null 2>&1
}

try_emerge() {
    local pkg="$1"
    [ "$INSTALL_DEPS" -eq 1 ] || return 1
    ensure_emerge || return 1
    log "emerging $pkg ..."
    run_or_dry emerge "$pkg"
}

# check_deps: best-effort, up front. Doesn't fail by itself - download_file
# and sha256_of each have their own fallback chain and only fail (clearly)
# if truly nothing usable is available when they're actually called.
check_deps() {
    [ "$INSTALL_DEPS" -eq 1 ] || { log "--no-install-deps: using whatever's already on this device"; return; }

    log "making sure dependencies are available (emerge, curl, ...)..."
    if ! command -v emerge >/dev/null 2>&1; then
        ensure_emerge || log "emerge isn't available (no dev_install on this device - not a testimage-channel build?); will fall back to whatever's already installed"
    fi
    command -v curl >/dev/null 2>&1 || try_emerge net-misc/curl || true
    if [ "$CUSTOMIZED" -eq 1 ] && [ -z "$DIRECT_URL" ]; then
        command -v python3 >/dev/null 2>&1 || try_emerge dev-lang/python || true
    fi
    if [ -n "$EXPECT_SHA256" ]; then
        command -v sha256sum >/dev/null 2>&1 || try_emerge sys-apps/coreutils || true
    fi
}

# download_file <url> <dest>: curl, else wget, else python3's urllib.
download_file() {
    local url="$1" dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL -o "$dest" "$url" && return 0
        die "download failed: $url"
    fi
    if command -v wget >/dev/null 2>&1; then
        log "curl not available, using wget"
        wget -qO "$dest" "$url" && return 0
        die "download failed: $url"
    fi
    if command -v python3 >/dev/null 2>&1; then
        log "curl/wget not available, using python3's urllib"
        python3 -c 'import urllib.request,sys; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' "$url" "$dest" && return 0
        die "download failed: $url"
    fi
    die "no way to download $url (no curl, wget or python3 on this device, and none could be installed)"
}

# sha256_of <file>: sha256sum, else `openssl dgst`, else python3's hashlib.
sha256_of() {
    local f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" | awk '{print $1}'
        return 0
    fi
    if command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$f" | awk '{print $NF}'
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$f"
        return 0
    fi
    die "no way to compute a sha256 of $f (no sha256sum, openssl or python3 on this device, and none could be installed)"
}

verify_sha256() {
    local file="$1"
    [ -n "$EXPECT_SHA256" ] || return 0
    local actual
    actual="$(sha256_of "$file")"
    if [ "$actual" != "$EXPECT_SHA256" ]; then
        die "sha256 mismatch for $file: expected $EXPECT_SHA256, got $actual"
    fi
    log "sha256 verified: $actual"
}

# ---------------------------------------------------------------------------
# download the lilac binary
# ---------------------------------------------------------------------------
download_binary() {
    if [ -n "$LILAC_BIN" ]; then
        [ -x "$LILAC_BIN" ] || die "--bin $LILAC_BIN is not an executable file"
        LILAC_BIN="$(cd "$(dirname "$LILAC_BIN")" && pwd)/$(basename "$LILAC_BIN")"
        verify_sha256 "$LILAC_BIN"
        return
    fi

    local dest="/tmp/lilac.$$"

    if [ -n "$DIRECT_URL" ]; then
        log "downloading from explicit --url ..."
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] download_file $DIRECT_URL $dest"
            LILAC_BIN="$dest"
            return
        fi
        download_file "$DIRECT_URL" "$dest"
    elif [ "$CUSTOMIZED" -eq 0 ]; then
        log "using the hardcoded release: $DEFAULT_REPO @ $DEFAULT_TAG"
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] download_file $DEFAULT_URL $dest"
            LILAC_BIN="$dest"
            return
        fi
        download_file "$DEFAULT_URL" "$dest"
    else
        command -v python3 >/dev/null 2>&1 || die \
            "python3 is needed to look up a custom --repo/--tag/--asset release, and it's not available on this device (and couldn't be installed). Use --url with the asset's direct download URL instead."

        local api="https://api.github.com/repos/$REPO/releases"
        if [ "$TAG" = "latest" ]; then
            api="$api/latest"
        else
            api="$api/tags/$TAG"
        fi

        log "looking up release ($TAG) for $REPO ..."
        local release_json="/tmp/lilac-release.$$.json"
        download_file "$api" "$release_json"

        local download_url resolved_tag
        download_url="$(python3 - "$release_json" "$ASSET_NAME" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
if "message" in data and "assets" not in data:
    sys.stderr.write("GitHub API error: %s\n" % data["message"])
    sys.exit(1)
name = sys.argv[2]
for a in data.get("assets", []):
    if a["name"] == name:
        print(a["browser_download_url"])
        print(data.get("tag_name", ""))
        sys.exit(0)
sys.stderr.write("no asset named %r in this release\n" % name)
sys.exit(1)
PY
)" || die "couldn't find asset '$ASSET_NAME' in the $TAG release of $REPO"
        rm -f "$release_json"

        resolved_tag="$(sed -n 2p <<<"$download_url")"
        download_url="$(sed -n 1p <<<"$download_url")"
        log "found asset '$ASSET_NAME' in release $resolved_tag"

        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] download_file $download_url $dest"
            LILAC_BIN="$dest"
            return
        fi

        download_file "$download_url" "$dest"
    fi

    chmod +x "$dest"
    verify_sha256 "$dest"
    LILAC_BIN="$dest"
    log "downloaded lilac to $LILAC_BIN"
}

# ---------------------------------------------------------------------------
# deploy: same logic as before - set channel/flag, patch policies, restart
# ---------------------------------------------------------------------------
check_rootfs_writable() {
    if [ ! -w /etc ]; then
        die "/etc is not writable. Remove rootfs verification first:
    sudo /usr/share/vboot/bin/make_dev_ssd.sh --remove_rootfs_verification --partitions 4
    sudo reboot
then re-run this script."
    fi
    local testfile="/etc/.lilac-run-write-test"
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
    run_or_dry bash -c "stop wpasupplicant 2>/dev/null || true"
}

restart_ui() {
    log "restarting UI (this will end the current session)..."
    run_or_dry bash -c "restart ui"
}

main() {
    [ "$(id -u)" -eq 0 ] || die "run.sh must be run as root (sudo bash $0 ...)"

    check_deps
    download_binary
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

[run] Done patching. To apply, when you're ready:
    sudo ip link set <wifi-iface> down   # or: sudo stop wpasupplicant
    sudo restart ui

(this will log you out / restart the Chrome session)
EOF
    fi
}

main
