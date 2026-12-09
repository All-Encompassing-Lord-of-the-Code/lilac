#!/usr/bin/env bash
#
# run.sh - installs lilac from a prebuilt GitHub Release asset and applies
# it on a ChromeOS device.
#
# Run AS ROOT on the ChromeOS device itself, in the dev-mode shell
# (crosh -> shell -> sudo bash run.sh ...), with rootfs verification
# already removed. Downloads the lilac binary from a GitHub release
# (no build toolchain needed on the device), then sets the release
# channel, adds the chrome flag, patches every policy.* file in
# /var/lib/devicesettings, and (optionally) restarts the UI.
#
# Usage:
#   sudo bash run.sh [options]
#
# Download options:
#   --repo OWNER/NAME      GitHub repo to fetch the release from
#                         (default: All-Encompassing-Lord-of-the-Code/lilac)
#   --tag TAG               release tag to use (default: latest)
#   --asset NAME            release asset name (default: lilac)
#   --token TOKEN           GitHub token, needed if the repo is private.
#                         Can also be set via the GH_TOKEN env var.
#   --sha256 HASH           verify the downloaded binary against this
#                         sha256 before running it as root
#   --url URL               skip the GitHub API entirely and download the
#                         binary straight from this URL (use this if the
#                         device has no python3, which the normal asset
#                         lookup needs to parse the release's JSON - copy
#                         the asset's download URL from the release page)
#   --bin PATH               skip downloading; use this already-present
#                         local binary instead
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
    sed -n '2,38p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

REPO="All-Encompassing-Lord-of-the-Code/lilac"
TAG="latest"
ASSET_NAME="lilac"
TOKEN="${GH_TOKEN:-}"
EXPECT_SHA256=""
DIRECT_URL=""
LILAC_BIN=""
DEVICESETTINGS_DIR="/var/lib/devicesettings"
DO_RESTART=0
DRY_RUN=0
ASSUME_YES=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repo) REPO="$2"; shift 2 ;;
        --tag) TAG="$2"; shift 2 ;;
        --asset) ASSET_NAME="$2"; shift 2 ;;
        --token) TOKEN="$2"; shift 2 ;;
        --sha256) EXPECT_SHA256="$2"; shift 2 ;;
        --url) DIRECT_URL="$2"; shift 2 ;;
        --bin) LILAC_BIN="$2"; shift 2 ;;
        --devicesettings) DEVICESETTINGS_DIR="$2"; shift 2 ;;
        --restart) DO_RESTART=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --yes) ASSUME_YES=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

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

verify_sha256() {
    local file="$1"
    [ -n "$EXPECT_SHA256" ] || return 0
    command -v sha256sum >/dev/null 2>&1 || die "--sha256 given but sha256sum is not available on this device"
    local actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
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

    command -v curl >/dev/null 2>&1 || die "curl is required to download the release asset (and no --bin was given)"

    local dest="/tmp/lilac.$$"
    local auth_header=()
    [ -n "$TOKEN" ] && auth_header=(-H "Authorization: Bearer $TOKEN")

    if [ -n "$DIRECT_URL" ]; then
        log "downloading from explicit --url ..."
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] curl -fL ${auth_header[*]:-} -o $dest $DIRECT_URL"
            LILAC_BIN="$dest"
            return
        fi
        curl -fL "${auth_header[@]}" -o "$dest" "$DIRECT_URL" || die "download failed"
    else
        command -v python3 >/dev/null 2>&1 || die \
            "python3 is not available on this device, which the normal release lookup needs to parse GitHub's API response. Use --url with the asset's direct download URL instead (copy it from the release page on github.com)."

        local api="https://api.github.com/repos/$REPO/releases"
        if [ "$TAG" = "latest" ]; then
            api="$api/latest"
        else
            api="$api/tags/$TAG"
        fi

        log "looking up release ($TAG) for $REPO ..."
        local release_json="/tmp/lilac-release.$$.json"
        curl -fsSL "${auth_header[@]}" -H "Accept: application/vnd.github+json" "$api" -o "$release_json" \
            || die "failed to fetch release metadata from $api (private repo? pass --token)"

        local asset_info
        asset_info="$(python3 - "$release_json" "$ASSET_NAME" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
if "message" in data and "assets" not in data:
    sys.stderr.write("GitHub API error: %s\n" % data["message"])
    sys.exit(1)
name = sys.argv[2]
for a in data.get("assets", []):
    if a["name"] == name:
        print(a["url"])
        print(a.get("browser_download_url", ""))
        print(data.get("tag_name", ""))
        sys.exit(0)
sys.stderr.write("no asset named %r in this release\n" % name)
sys.exit(1)
PY
)" || die "couldn't find asset '$ASSET_NAME' in the $TAG release of $REPO"
        rm -f "$release_json"

        local asset_api_url browser_url resolved_tag
        asset_api_url="$(sed -n 1p <<<"$asset_info")"
        browser_url="$(sed -n 2p <<<"$asset_info")"
        resolved_tag="$(sed -n 3p <<<"$asset_info")"
        log "found asset '$ASSET_NAME' in release $resolved_tag"

        if [ "$DRY_RUN" -eq 1 ]; then
            echo "[dry-run] curl -fL ${auth_header[*]:-} -H 'Accept: application/octet-stream' -o $dest $asset_api_url"
            LILAC_BIN="$dest"
            return
        fi

        # The asset's "api url" + Accept: application/octet-stream works for
        # both public and private repos (given a token for private ones);
        # the plain browser_download_url only works unauthenticated on
        # public repos.
        if ! curl -fL "${auth_header[@]}" -H "Accept: application/octet-stream" -o "$dest" "$asset_api_url"; then
            [ -n "$browser_url" ] || die "download failed and no fallback URL available"
            log "asset-api download failed, retrying with browser_download_url (only works for public repos)..."
            curl -fL -o "$dest" "$browser_url" || die "download failed"
        fi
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
