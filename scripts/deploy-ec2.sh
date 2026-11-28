#!/usr/bin/env bash
# One command from the Mac: build the deploy bundle, copy it to EC2 over SSH and run install.sh there.
# Running it again upgrades in place; install.sh backs up the previous installation first.
set -euo pipefail

fail() {
    printf 'deploy-ec2: %s\n' "$*" >&2
    exit 1
}

usage='usage: scripts/deploy-ec2.sh [--bundle FILE] [--rollback] SSH_TARGET'
repo_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
bundle=
rollback=no

while (( $# )); do
    case $1 in
        -h|--help)
            cat <<'EOF'
Usage: scripts/deploy-ec2.sh [--bundle FILE] [--rollback] SSH_TARGET

  SSH_TARGET   for example ec2-user@desktop.dkeepersun.com (uses your SSH config and keys)
  --bundle     install an existing bundle instead of building one from this checkout
  --rollback   restore the most recent backup on EC2 instead of installing

The first run creates /etc/mac-desktop/deploy.env and acme.env on EC2 and stops until
acme.env is filled in; then run the same command again. See docs/deploy.md.
EOF
            exit 0
            ;;
        --bundle)
            [[ $# -ge 2 ]] || fail "$usage"
            bundle=$2
            shift 2
            ;;
        --rollback)
            rollback=yes
            shift
            ;;
        -*) fail "$usage" ;;
        *)
            [[ -z ${target:-} ]] || fail "$usage"
            target=$1
            shift
            ;;
    esac
done
[[ -n ${target:-} ]] || fail "$usage"

# Ask for a remote terminal only when there is one here (so sudo can prompt); without one,
# `ssh -t` just prints "Pseudo-terminal will not be allocated".
tty_option=-T
if [[ -t 0 ]]; then
    tty_option=-t
fi

if [[ $rollback == yes ]]; then
    [[ -z $bundle ]] || fail '--rollback does not take --bundle'
    exec ssh "$tty_option" "$target" 'sudo bash /usr/local/lib/mac-desktop/install.sh --rollback'
fi

if [[ -z $bundle ]]; then
    bundle=$("$repo_root/scripts/build-deploy-bundle.sh")
fi
[[ -f $bundle ]] || fail "no bundle at $bundle"
name=$(basename -- "$bundle")
[[ $name =~ ^mac-desktop-deploy-[A-Za-z0-9.-]+-linux-amd64\.tar\.gz$ ]] ||
    fail "$name is not a bundle built by scripts/build-deploy-bundle.sh"

[[ -f $bundle.sha256 ]] || fail "no checksum at $bundle.sha256"

scp -q "$bundle" "$bundle.sha256" "$target:"
# Check the copy, then unpack into ~/mac-desktop-bundle, replacing the previous bundle only.
# (~/mac-desktop-deploy may hold an older manual deployment and is left alone.)
# $name expands here on purpose: it was checked against the bundle name pattern above.
# shellcheck disable=SC2029
ssh "$tty_option" "$target" "set -e; sha256sum -c '$name.sha256'; rm -rf mac-desktop-bundle; mkdir mac-desktop-bundle; tar -xzf '$name' -C mac-desktop-bundle; rm -f '$name' '$name.sha256'; sudo bash mac-desktop-bundle/mac-desktop-deploy/install.sh"
