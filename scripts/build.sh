#!/usr/bin/env bash
#
# build.sh - builds lilac and publishes it as this repo's "v1" GitHub
# release, for run.sh to install with no arguments.
#
# No flags: it's a public repo, there's nothing to configure. Just:
#   ./scripts/build.sh
#
# Installs protobuf/openssl dev packages first if they're missing, builds
# ./lilac, then (requires the gh CLI, logged in with push access to this
# repo) creates or updates the "v1" release and uploads the binary to it.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

TARGET_REPO="All-Encompassing-Lord-of-the-Code/lilac"
RELEASE_TAG="v1"
ASSET_NAME="lilac"

log()  { echo "[build] $*"; }
err()  { echo "[build] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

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
    (cd "$REPO_DIR" && make)

    [ -x "$REPO_DIR/lilac" ] || die "build finished but $REPO_DIR/lilac was not produced"
    log "build succeeded: $REPO_DIR/lilac"

    echo
    log "shared library dependencies of the binary you just built:"
    ldd "$REPO_DIR/lilac" 2>&1 | sed 's/^/    /' || true
    echo
    log "NOTE: this is a dynamically linked binary. For run.sh to use it on"
    log "a ChromeOS device, that device needs matching versions of every"
    log "library listed above (protobuf, abseil, openssl, ...). Stock"
    log "ChromeOS does NOT ship these - build in an environment that"
    log "matches your target device's userland (e.g. via dev_install on a"
    log "testimage-channel build) if this doesn't just work."
}

publish_release() {
    command -v gh >/dev/null 2>&1 || die "publishing requires the gh CLI (https://cli.github.com/)"
    gh auth status >/dev/null 2>&1 || die "gh is not logged in (run: gh auth login)"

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
    if [ "$sha" != "$(grep '^DEFAULT_SHA256=' "$SCRIPT_DIR/run.sh" | sed -E 's/^DEFAULT_SHA256="([^"]+)"/\1/')" ]; then
        log "this does NOT match DEFAULT_SHA256 in run.sh - update it there,"
        log "or run.sh's no-argument default will reject this binary."
    else
        log "matches DEFAULT_SHA256 already hardcoded in run.sh - nothing else to do."
    fi
}

check_deps
build_lilac
publish_release
