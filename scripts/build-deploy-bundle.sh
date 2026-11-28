#!/usr/bin/env bash
# Build the EC2 deploy bundle: the Linux Go service, deploy/ and a VERSION file.
# Prints the path of the .tar.gz on stdout; a .sha256 file is written next to it.
set -euo pipefail

fail() {
    printf 'build-deploy-bundle: %s\n' "$*" >&2
    exit 1
}

repo_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
output="$repo_root/.cache/deploy"

case "${1:-}" in
    -h|--help)
        cat <<'EOF'
Usage: scripts/build-deploy-bundle.sh [--output DIR]

Builds mac-desktop-deploy-<version>-linux-amd64.tar.gz (default DIR: .cache/deploy).
Copy it to EC2, then run there:
  mkdir mac-desktop-bundle
  tar -xzf mac-desktop-deploy-<version>-linux-amd64.tar.gz -C mac-desktop-bundle
  sudo bash mac-desktop-bundle/mac-desktop-deploy/install.sh
scripts/deploy-ec2.sh does both steps over SSH.
EOF
        exit 0
        ;;
    --output)
        [[ $# == 2 ]] || fail 'usage: scripts/build-deploy-bundle.sh [--output DIR]'
        output=$2
        ;;
    "") ;;
    *) fail 'usage: scripts/build-deploy-bundle.sh [--output DIR]' ;;
esac

version=$(git -C "$repo_root" describe --always --dirty --abbrev=12)
name="mac-desktop-deploy-$version-linux-amd64"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
bundle="$stage/mac-desktop-deploy"
mkdir -p "$bundle/bin" "$output"

# Plain copies: keep the modes but not macOS extended attributes such as com.apple.provenance.
cp "$repo_root"/deploy/* "$bundle/"
printf '%s\n' "$version" > "$bundle/VERSION"
(
    cd "$repo_root/server"
    # EC2 t3.medium is x86_64; the service is a static binary.
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
        GOPATH="${GOPATH:-$repo_root/.cache/go}" GOCACHE="${GOCACHE:-$repo_root/.cache/go-build}" \
        GOMODCACHE="${GOMODCACHE:-$repo_root/.cache/go-mod}" \
        go build -trimpath -o "$bundle/bin/mac-desktop" .
) >&2 || fail 'go build failed'

archive="$output/$name.tar.gz"
# Leave out macOS metadata (AppleDouble ._ files, xattrs) that GNU tar on EC2 would warn about,
# and record root ownership instead of the builder's account.
if tar --version 2>/dev/null | grep -q bsdtar; then
    tar_options=(--no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname root --gname root)
else
    tar_options=(--no-xattrs --owner=0 --group=0 --numeric-owner)
fi
COPYFILE_DISABLE=1 tar "${tar_options[@]}" -C "$stage" -czf "$archive.partial" mac-desktop-deploy
mv -f "$archive.partial" "$archive"
if command -v sha256sum >/dev/null; then
    (cd "$output" && sha256sum "$name.tar.gz") > "$archive.sha256"
else
    (cd "$output" && shasum -a 256 "$name.tar.gz") > "$archive.sha256"
fi
printf 'build-deploy-bundle: built %s\n' "$archive" >&2
printf '%s\n' "$archive"
