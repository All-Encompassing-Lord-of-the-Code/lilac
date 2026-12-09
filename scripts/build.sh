#!/usr/bin/env bash
#
# build.sh - builds ./lilac on a normal Linux build host, and optionally
# publishes it as a GitHub Release asset for run.sh to install later.
#
# Usage:
#   ./scripts/build.sh                         just build ./lilac
#   ./scripts/build.sh --static                attempt a statically linked
#                                              binary (more likely to run
#                                              unmodified on a ChromeOS
#                                              device that lacks matching
#                                              libprotobuf/libssl .so's;
#                                              requires static libs to be
#                                              installed - not guaranteed
#                                              to be available)
#   ./scripts/build.sh --release v1             also create/update a GitHub
#                                              release tagged v1 on --repo
#                                              and upload the binary to it
#   ./scripts/build.sh --release v1 --repo OWNER/NAME
#
# Options:
#   --static             pass -static to the linker (best effort)
#   --release TAG         after building, create (or update) a GitHub
#                         release at TAG and upload the binary as an asset
#                         named --asset (default: lilac). Requires the gh
#                         CLI, logged in with permission to the repo.
#   --repo OWNER/NAME     repo to publish the release to (default: inferred
#                         from the 'org' git remote, falling back to
#                         'origin')
#   --asset NAME           release asset name (default: lilac)
#   -h, --help             show this help
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

log()  { echo "[build] $*"; }
err()  { echo "[build] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

STATIC=0
RELEASE_TAG=""
TARGET_REPO=""
ASSET_NAME="lilac"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --static) STATIC=1; shift ;;
        --release) RELEASE_TAG="$2"; shift 2 ;;
        --repo) TARGET_REPO="$2"; shift 2 ;;
        --asset) ASSET_NAME="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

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

check_deps() {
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
}

build_lilac() {
    log "generating protobuf bindings..."
    (cd "$REPO_DIR" && make proto)

    log "building lilac..."
    if [ "$STATIC" -eq 1 ]; then
        log "--static requested: passing -static to the linker (this fails"
        log "cleanly if static libs for protobuf/openssl/abseil aren't"
        log "installed - that's expected on most distros)."
        (cd "$REPO_DIR" && make LDFLAGS="-L/usr/lib -static")
    else
        (cd "$REPO_DIR" && make)
    fi

    [ -x "$REPO_DIR/lilac" ] || die "build finished but $REPO_DIR/lilac was not produced"
    log "build succeeded: $REPO_DIR/lilac"

    echo
    log "shared library dependencies of the binary you just built:"
    ldd "$REPO_DIR/lilac" 2>&1 | sed 's/^/    /' || true
    echo
    if [ "$STATIC" -eq 0 ]; then
        log "NOTE: this is a dynamically linked binary. For run.sh to use it"
        log "on a ChromeOS device, that device needs matching versions of"
        log "every library listed above (protobuf, abseil, openssl, ...)."
        log "Stock ChromeOS does NOT ship these. Either build in an"
        log "environment that matches your target device's userland (e.g."
        log "via dev_install on a testimage-channel build), or retry with"
        log "--static if you have static libs available."
    fi
}

resolve_target_repo() {
    [ -n "$TARGET_REPO" ] && return
    if git -C "$REPO_DIR" remote get-url org >/dev/null 2>&1; then
        TARGET_REPO="$(git -C "$REPO_DIR" remote get-url org | sed -E 's#.*[:/]([^/]+/[^/.]+)(\.git)?$#\1#')"
    elif git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1; then
        TARGET_REPO="$(git -C "$REPO_DIR" remote get-url origin | sed -E 's#.*[:/]([^/]+/[^/.]+)(\.git)?$#\1#')"
    else
        die "couldn't infer a target repo (no 'org' or 'origin' git remote); pass --repo OWNER/NAME"
    fi
}

publish_release() {
    command -v gh >/dev/null 2>&1 || die "--release requires the gh CLI (https://cli.github.com/)"
    gh auth status >/dev/null 2>&1 || die "gh is not logged in (run: gh auth login)"

    resolve_target_repo
    log "publishing to $TARGET_REPO, tag $RELEASE_TAG, asset name '$ASSET_NAME'"

    if gh release view "$RELEASE_TAG" --repo "$TARGET_REPO" >/dev/null 2>&1; then
        log "release $RELEASE_TAG already exists; uploading asset (--clobber)"
        gh release upload "$RELEASE_TAG" "$REPO_DIR/lilac#$ASSET_NAME" --repo "$TARGET_REPO" --clobber
    else
        log "creating release $RELEASE_TAG"
        gh release create "$RELEASE_TAG" "$REPO_DIR/lilac#$ASSET_NAME" \
            --repo "$TARGET_REPO" \
            --title "$RELEASE_TAG" \
            --notes "lilac binary built $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi

    local sha
    sha="$(sha256sum "$REPO_DIR/lilac" | awk '{print $1}')"
    log "sha256: $sha"
    log "on the ChromeOS device, verify with:"
    log "    ./scripts/run.sh --repo $TARGET_REPO --tag $RELEASE_TAG --asset $ASSET_NAME --sha256 $sha ..."
}

check_deps
build_lilac

if [ -n "$RELEASE_TAG" ]; then
    publish_release
fi
