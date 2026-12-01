#!/usr/bin/env bash
# Prepare coturn (built from source) and lego (official build for this machine) at pinned,
# checksum-verified versions for install.sh. Supports x86_64 and aarch64.
# Prints "TURNSERVER LEGO" paths on stdout; progress goes to stderr.
# Binaries already in CACHE_DIR were verified when they were cached and are reused;
# they are written to a temporary name first, so an interrupted run never leaves a partial binary.
set -euo pipefail

fail() {
    printf 'fetch-dependencies: %s\n' "$*" >&2
    exit 1
}

[[ $# == 1 ]] || fail "usage: $0 CACHE_DIR"
cache=$1

coturn_version=4.19.2
coturn_sha256=2c80e4dffd0eb410951ba469f5cf8bd9b4a0658afc72d816f5c519c0c988d75c
coturn_url="https://codeload.github.com/coturn/coturn/tar.gz/refs/tags/$coturn_version"
lego_version=v5.7.0
# Official release archives; the checksums are the digests GitHub lists for these assets (DKS-507).
machine=$(uname -m)
case $machine in
    x86_64)
        lego_arch=amd64
        lego_sha256=ffc7f0d75810a70affffb10fc20a8db4d6dd4917f8f88cda9b54fb08c82a1967
        ;;
    aarch64|arm64)
        lego_arch=arm64
        lego_sha256=e160829c92883a198adefc055b317b2200f5e11cd2ab8ec3e44aa9d6e12c9186
        ;;
    *) fail "no pinned lego build for $machine; use an x86_64 or aarch64 machine" ;;
esac
lego_url="https://github.com/go-acme/lego/releases/download/$lego_version/lego_${lego_version}_linux_${lego_arch}.tar.gz"

turnserver="$cache/coturn-$coturn_version/bin/turnserver"
lego="$cache/lego-$lego_version/lego"

install -d -m 0755 "$cache"
work=$(mktemp -d "$cache/.fetch.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

download() {
    local url=$1 sha256=$2 output=$3
    # --retry alone skips errors curl does not consider transient, such as the HTTP 618 GitHub returned (DKS-563).
    curl -fsSL --retry 3 --retry-delay 4 --retry-all-errors -o "$output" "$url" || fail "could not download $url"
    printf '%s  %s\n' "$sha256" "$output" | sha256sum -c --status - ||
        fail "checksum mismatch for $url; nothing was installed"
}

if [[ ! -x $lego ]]; then
    printf 'fetch-dependencies: downloading lego %s\n' "$lego_version" >&2
    download "$lego_url" "$lego_sha256" "$work/lego.tar.gz"
    tar -xzf "$work/lego.tar.gz" -C "$work" lego
    install -d -m 0755 "$(dirname -- "$lego")"
    install -m 0755 "$work/lego" "$lego.partial"
    mv -f "$lego.partial" "$lego"
fi

if [[ ! -x $turnserver ]]; then
    printf 'fetch-dependencies: building coturn %s (this takes a few minutes)\n' "$coturn_version" >&2
    download "$coturn_url" "$coturn_sha256" "$work/coturn.tar.gz"
    # Packages are system-wide: install them with the usual umask, not install.sh's 077.
    (
        umask 022
        dnf install -y gcc make pkgconf-pkg-config openssl openssl-devel \
            libevent-devel sqlite-devel systemd-devel ca-certificates
    ) >&2
    tar -xzf "$work/coturn.tar.gz" -C "$work"
    (
        cd "$work/coturn-$coturn_version"
        # coturn needs libsystemd to tell systemd when it is ready.
        pkg-config --exists --print-errors libsystemd
        TURN_NO_PROMETHEUS=1 ./configure
        make -j"$(nproc)" bin/turnserver
    ) >&2
    install -d -m 0755 "$(dirname -- "$turnserver")"
    install -m 0755 "$work/coturn-$coturn_version/bin/turnserver" "$turnserver.partial"
    mv -f "$turnserver.partial" "$turnserver"
fi

printf '%s %s\n' "$turnserver" "$lego"
