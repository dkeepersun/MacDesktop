#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'publish-certificate: %s\n' "$*" >&2
    exit 1
}

if [[ $# == 1 && $1 == --dry-run ]]; then
    cat <<'EOF'
Stage the ACME certificate chain and private key with root:mac-desktop-tls permissions.
Validate the chain, DNS hostname, and matching private key.
Publish the pair through /etc/mac-desktop/tls/current if the certificate changed.
Request a certificate reload from the running coturn service. Go reloads it on the next TLS handshake.
EOF
    exit 0
fi

[[ $# == 3 ]] || fail "usage: $0 --dry-run | FULLCHAIN KEY HOSTNAME"
[[ $(uname -s) == Linux && $(id -u) == 0 ]] || fail 'apply requires root on Linux with systemd'
umask 077

tls=/etc/mac-desktop/tls
current="$tls/current"
exec 9>"$tls/.publish.lock"
flock -x 9

if [[ -L $current ]]; then
    previous=$(readlink -- "$current")
    [[ $previous =~ ^version\.[A-Za-z0-9]{8}$ ]] || fail 'unexpected current certificate target'
elif [[ -e $current ]]; then
    fail 'the current certificate path must be a symlink'
else
    previous=
fi

if cmp -s -- "$1" "$current/fullchain.pem" && cmp -s -- "$2" "$current/privkey.pem"; then
    exit 0
fi

stage=$(mktemp -d "$tls/version.XXXXXXXX")
keep=no
cleanup() {
    if [[ $keep == no ]]; then
        rm -rf -- "$stage"
    fi
}
trap cleanup EXIT
install -m 0640 -o root -g mac-desktop-tls -- "$1" "$stage/fullchain.pem"
install -m 0640 -o root -g mac-desktop-tls -- "$2" "$stage/privkey.pem"
openssl verify -purpose sslserver -verify_hostname "$3" -untrusted "$stage/fullchain.pem" "$stage/fullchain.pem"
cert_pubkey=$(openssl x509 -in "$stage/fullchain.pem" -pubkey -noout)
key_pubkey=$(openssl pkey -in "$stage/privkey.pem" -passin pass: -pubout)
[[ $cert_pubkey == "$key_pubkey" ]] || fail 'private key does not match the certificate'

chgrp mac-desktop-tls "$stage"
chmod 0750 "$stage"
ln -s -- "${stage##*/}" "$stage/link"
mv -fT -- "$stage/link" "$current"
keep=yes

# A stopped coturn service will read the published pair when it starts.
if systemctl is-active --quiet mac-desktop-turn.service && ! systemctl reload mac-desktop-turn.service; then
    if [[ -n $previous ]]; then
        ln -s -- "$previous" "$stage/link"
        mv -fT -- "$stage/link" "$current"
    else
        rm -- "$current"
    fi
    keep=no
    fail 'could not signal coturn to reload. Publication will retry at the next run.'
fi

if [[ -n $previous ]]; then
    rm -rf -- "${tls:?}/$previous"
fi
