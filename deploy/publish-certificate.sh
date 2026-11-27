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
Check the certificate coturn serves on 127.0.0.1:5349, restarting coturn only if needed.
Go reloads the certificate on the next TLS handshake.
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

if ! cmp -s -- "$1" "$current/fullchain.pem" || ! cmp -s -- "$2" "$current/privkey.pem"; then
    stage=$(mktemp -d "$tls/version.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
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
    trap - EXIT
    if [[ -n $previous ]]; then
        rm -rf -- "${tls:?}/$previous"
    fi
fi

# On first install, the installer starts coturn after publication.
turn_unit=mac-desktop-turn.service
if ! systemctl is-active --quiet "$turn_unit" && ! systemctl is-enabled --quiet "$turn_unit"; then
    exit 0
fi

expected=$(openssl x509 -in "$current/fullchain.pem" -sha256 -fingerprint -noout)
coturn_has_certificate() {
    local handshake served
    handshake=$(timeout 3s openssl s_client -connect 127.0.0.1:5349 -servername "$1" </dev/null 2>/dev/null) &&
        served=$(openssl x509 -sha256 -fingerprint -noout 2>/dev/null <<< "$handshake") &&
        [[ $served == "$expected" ]]
}

if ! coturn_has_certificate "$3"; then
    printf 'publish-certificate: restarting coturn to load the published certificate\n' >&2
    systemctl restart "$turn_unit" ||
        fail 'coturn restart failed. The timer will retry certificate verification.'
    coturn_has_certificate "$3" ||
        fail 'coturn did not serve the published certificate after restart. The timer will retry.'
fi
