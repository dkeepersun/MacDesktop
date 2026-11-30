#!/usr/bin/env bash
# Build the EC2 deploy bundle from this checkout: the same MacDesktop-Server-<version>-linux-amd64.tar.gz
# package that scripts/release.sh publishes, with the Git commit as its build number.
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

Builds MacDesktop-Server-<version>-linux-amd64.tar.gz (default DIR: .cache/deploy).
<version> is MARKETING_VERSION of the Xcode project; the Git commit is the build number.
Copy it to EC2, then run there:
  mkdir mac-desktop-bundle
  tar -xzf MacDesktop-Server-<version>-linux-amd64.tar.gz -C mac-desktop-bundle
  sudo bash mac-desktop-bundle/MacDesktop-Server-<version>-linux-amd64/install.sh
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

# The project-level MARKETING_VERSION is the version both apps and the release share.
version=$(awk '$1 == "MARKETING_VERSION" { sub(/;$/, "", $3); print $3; exit }' \
    "$repo_root/macOS/RemoteDesktop.xcodeproj/project.pbxproj")
[[ -n $version ]] || fail 'MARKETING_VERSION is missing from the Xcode project'
revision=$(git -C "$repo_root" describe --always --dirty --abbrev=12)

# EC2 t3.medium is x86_64.
archive=$("$repo_root/scripts/build-server-package.sh" "$version" "$revision" "$output" linux-amd64)
name=$(basename -- "$archive")
if command -v sha256sum >/dev/null; then
    (cd "$output" && sha256sum "$name") > "$archive.sha256"
else
    (cd "$output" && shasum -a 256 "$name") > "$archive.sha256"
fi
printf 'build-deploy-bundle: built %s\n' "$archive" >&2
printf '%s\n' "$archive"
