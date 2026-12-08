#!/usr/bin/env bash
# Build MacDesktop-Server-<version>-<platform>.tar.gz packages of the Go service.
# Each package unpacks to one directory with bin/mac-desktop-server, install.sh, uninstall.sh,
# README.md, VERSION and LICENSE. Prints each package path on stdout; progress goes to stderr.
set -euo pipefail

fail() {
    printf 'build-server-package: %s\n' "$*" >&2
    exit 1
}

usage='usage: scripts/build-server-package.sh VERSION BUILD OUTPUT_DIR PLATFORM...
PLATFORM is macos-universal, linux-amd64 or linux-arm64.'

repo_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
[[ $# -ge 4 ]] || fail "$usage"
version=$1
build=$2
output=$3
shift 3
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid version: $version"
[[ $build =~ ^[A-Za-z0-9][A-Za-z0-9.+-]*$ ]] || fail "invalid build number: $build"
for platform in "$@"; do
    case $platform in
        macos-universal|linux-amd64|linux-arm64) ;;
        *) fail "unknown platform $platform; $usage" ;;
    esac
done

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$output"

go_build() {
    local os=$1 arch=$2 binary=$3
    (
        cd "$repo_root/server"
        # The service is a static binary; the version reaches --version through the linker.
        CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" \
            GOPATH="${GOPATH:-$repo_root/.cache/go}" GOCACHE="${GOCACHE:-$repo_root/.cache/go-build}" \
            GOMODCACHE="${GOMODCACHE:-$repo_root/.cache/go-mod}" \
            go build -trimpath -ldflags "-X main.version=$version -X main.build=$build" -o "$binary" .
    ) >&2 || fail "go build for $os/$arch failed"
}

# Leave out macOS metadata (AppleDouble ._ files, xattrs) that GNU tar would warn about,
# and record root ownership instead of the builder's account.
# Not `tar --version | grep -q`: under pipefail, grep exiting early can fail tar with SIGPIPE (SC2337).
if grep -q bsdtar <<<"$(tar --version 2>/dev/null)"; then
    tar_options=(--no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname root --gname root)
else
    tar_options=(--no-xattrs --owner=0 --group=0 --numeric-owner)
fi

for platform in "$@"; do
    name="MacDesktop-Server-$version-$platform"
    package="$stage/$name"
    mkdir -p "$package/bin"
    printf 'build-server-package: building %s\n' "$name" >&2
    # Plain copies: keep the modes but not macOS extended attributes such as com.apple.provenance.
    case $platform in
        macos-universal)
            go_build darwin arm64 "$stage/server-arm64"
            go_build darwin amd64 "$stage/server-amd64"
            xcrun lipo -create "$stage/server-arm64" "$stage/server-amd64" \
                -output "$package/bin/mac-desktop-server"
            cp "$repo_root/scripts/install-macos-server.sh" "$package/install.sh"
            cp "$repo_root/scripts/uninstall-macos-server.sh" "$package/uninstall.sh"
            cp "$repo_root/packaging/server/macos/README.md" "$package/README.md"
            ;;
        linux-*)
            go_build linux "${platform#linux-}" "$package/bin/mac-desktop-server"
            cp "$repo_root"/deploy/* "$package/"
            cp "$repo_root/packaging/server/linux/README.md" "$package/README.md"
            ;;
    esac
    chmod 755 "$package/bin/mac-desktop-server" "$package/install.sh" "$package/uninstall.sh"
    printf '%s (%s)\n' "$version" "$build" >"$package/VERSION"
    cp "$repo_root/LICENSE" "$package/LICENSE"

    archive="$output/$name.tar.gz"
    COPYFILE_DISABLE=1 tar "${tar_options[@]}" -C "$stage" -czf "$archive.partial" "$name"
    mv -f "$archive.partial" "$archive"
    printf '%s\n' "$archive"
done
