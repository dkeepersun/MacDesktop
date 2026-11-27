#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'install: %s\n' "$*" >&2
    exit 1
}

if [[ $# == 1 && $1 == --dry-run ]]; then
    cat <<'EOF'
Validate the Go, coturn, and lego binaries and local environment files.
Check Go HTTPS TCP (default 9443), coturn TCP/UDP 3478, TCP 5349, and UDP 61000–61099 for conflicts.
Create the mac-desktop and mac-desktop-turn system users and the mac-desktop-tls group.
Install the Go binary, render the coturn configuration, and install the certificate hook and systemd units.
Run DNS-01 certificate issuance/renewal and publish the certificate pair.
Restart mac-desktop.service and mac-desktop-turn.service and wait for HTTPS, TURN, and TURN over TLS.
Enable both services and the certificate timer.
EOF
    exit 0
fi

[[ $# == 4 ]] || fail "usage: $0 --dry-run | GO_BINARY TURN_BINARY LEGO_BINARY ENV_FILE"
[[ $(uname -s) == Linux && $(id -u) == 0 ]] || fail 'apply requires root on Linux with systemd'
umask 077

deploy_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
go_binary=$1
turn_binary=$2
lego_binary=$3
env_file=$4
config_dir=/etc/mac-desktop
install_dir=/usr/local/lib/mac-desktop
state_dir=/var/lib/mac-desktop
trust_roots=/etc/pki/tls/certs/ca-bundle.crt

for binary in "$go_binary" "$turn_binary" "$lego_binary"; do
    [[ -f $binary && -x $binary ]] || fail "provide an executable Linux binary at $binary"
done
[[ -f $env_file && $(stat -c '%u:%a' -- "$env_file") == 0:600 ]] ||
    fail 'ENV_FILE must be a root-owned regular file with mode 0600'

# Read the documented KEY=value subset of EnvironmentFile without executing it.
config_keys=(MAC_DESKTOP_PORT MAC_DESKTOP_ACCESS_KEY MAC_DESKTOP_DATA_DIR
             TLS_CERT_FILE TLS_KEY_FILE TLS_TRUST_ROOTS_FILE TURN_URLS
             TURN_SHARED_SECRET TURN_REALM TURN_PRIVATE_IP TURN_PUBLIC_IP)
for key in "${config_keys[@]}"; do
    unset "cfg_$key"
done
while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line || $line == "#"* ]] && continue
    key=${line%%=*}
    value=${line#*=}
    case " ${config_keys[*]} " in
        *" $key "*)
            setting=cfg_$key
            [[ $key =~ ^[A-Z_]+$ && $line == *=* && $value =~ ^[A-Za-z0-9_./,:?=+-]+$ && ! ${!setting+x} ]] ||
                fail "invalid or repeated assignment for $key"
            printf -v "$setting" '%s' "$value"
            ;;
        *) fail 'ENV_FILE contains an unsupported line (expected KEY=value or a comment)' ;;
    esac
done < "$env_file"

cfg_MAC_DESKTOP_DATA_DIR=${cfg_MAC_DESKTOP_DATA_DIR:-$state_dir}
[[ $cfg_MAC_DESKTOP_DATA_DIR == "$state_dir" ]] ||
    fail "MAC_DESKTOP_DATA_DIR must match systemd StateDirectory ($state_dir)"

for key in MAC_DESKTOP_ACCESS_KEY TURN_SHARED_SECRET; do
    setting=cfg_$key
    [[ ${!setting:-} =~ ^[[:xdigit:]]{64}$ ]] || fail "$key must be generated with openssl rand -hex 32"
done
[[ ${cfg_MAC_DESKTOP_ACCESS_KEY:-} != "${cfg_TURN_SHARED_SECRET:-}" ]] ||
    fail 'use different values for the access key and TURN secret'

turn_template="$deploy_dir/turnserver.conf.template"
read -r turn_port turn_tls_port relay_min relay_max < <(
    awk -F= '
        $1 == "listening-port" { port = $2 }
        $1 == "tls-listening-port" { tls = $2 }
        $1 == "min-port" { min = $2 }
        $1 == "max-port" { max = $2 }
        port && tls && min && max { print port, tls, min, max; exit }
    ' "$turn_template"
) || fail 'TURN template must define the listening and relay ports'

port=${cfg_MAC_DESKTOP_PORT:-}
if ! [[ $port =~ ^[1-9][0-9]{3,4}$ ]] || (( port < 1024 || port > 65535 )); then
    fail 'MAC_DESKTOP_PORT must be an unprivileged port (1024–65535)'
fi
case "$port" in
    1194) fail 'MAC_DESKTOP_PORT 1194 is reserved for OpenVPN' ;;
    "$turn_port"|"$turn_tls_port"|8443) fail "MAC_DESKTOP_PORT $port is reserved for coturn or xray" ;;
esac

realm=${cfg_TURN_REALM:-}
[[ $realm =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || fail 'set TURN_REALM to the DNS hostname'
expected_urls="turn:$realm:$turn_port?transport=udp,turn:$realm:$turn_port?transport=tcp,turns:$realm:$turn_tls_port?transport=tcp"
[[ ${cfg_TURN_URLS:-} == "$expected_urls" ]] || fail 'set TURN_URLS to the three URLs in env.example using TURN_REALM'
[[ ${cfg_TLS_CERT_FILE:-} == "$config_dir/tls/current/fullchain.pem" &&
   ${cfg_TLS_KEY_FILE:-} == "$config_dir/tls/current/privkey.pem" &&
   ${cfg_TLS_TRUST_ROOTS_FILE:-} == "$trust_roots" ]] ||
    fail 'use the TLS paths in env.example'

valid_ipv4() {
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] &&
        (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 ))
}
public_ip=${cfg_TURN_PUBLIC_IP:-}
valid_ipv4 "$public_ip" || fail 'set TURN_PUBLIC_IP to the EC2 public IPv4 address'
route=$(ip -4 route get "$public_ip") || fail 'could not look up the EC2 IPv4 route'
private_ip=$(awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i+1); exit } }' <<< "$route")
valid_ipv4 "$private_ip" && [[ $private_ip != "$public_ip" && $private_ip != 127.* ]] ||
    fail 'could not detect the EC2 interface IPv4 address from the route to TURN_PUBLIC_IP'
[[ ${cfg_TURN_PRIVATE_IP:-$private_ip} == "$private_ip" ]] ||
    fail 'TURN_PRIVATE_IP does not match the detected IPv4 address. Remove the old override or update it.'
cfg_TURN_PRIVATE_IP=$private_ip

[[ -d $config_dir ]] || fail "prepare $config_dir as described in docs/deploy.md"
exec 9>"$config_dir/.install.lock"
flock -x 9

go_pid=$(systemctl show --property=MainPID --value mac-desktop.service)
turn_pid=$(systemctl show --property=MainPID --value mac-desktop-turn.service)

check_ports() {
    local protocol=$1 sockets=$2
    awk -v protocol="$protocol" -v port="$port" -v go_pid="$go_pid" -v turn_pid="$turn_pid" \
        -v turn_port="$turn_port" -v turn_tls_port="$turn_tls_port" \
        -v relay_min="$relay_min" -v relay_max="$relay_max" '
        {
            if (protocol == "tcp" && $1 != "LISTEN") next
            local_port = $4
            sub(/^.*:/, "", local_port)
            local_port += 0
            owner = ""
            if (protocol == "tcp" && local_port == port) owner = go_pid
            else if (local_port == turn_port || (protocol == "tcp" && local_port == turn_tls_port) ||
                     (protocol == "udp" && local_port >= relay_min && local_port <= relay_max)) owner = turn_pid
            else next

            socket = $0
            foreign = 0
            while (match(socket, /pid=[0-9]+/)) {
                pid = substr(socket, RSTART + 4, RLENGTH - 4)
                if (pid != owner || owner == 0) foreign = 1
                socket = substr(socket, RSTART + RLENGTH)
            }
            if (foreign) {
                printf "Port %s/%s is in use: %s\n", local_port, protocol, $0
                conflict = 1
            }
        }
        END { exit conflict }
    ' <<< "$sockets" >&2
}

tcp_sockets=$(ss -H -ltnp)
udp_sockets=$(ss -H -aunp)
if ! check_ports tcp "$tcp_sockets" || ! check_ports udp "$udp_sockets"; then
    fail 'resolve the port conflict before installing'
fi

acme_env="$config_dir/acme.env"
[[ -f $acme_env && $(stat -c '%u:%a' -- "$acme_env") == 0:600 ]] ||
    fail 'create root-owned /etc/mac-desktop/acme.env with mode 0600'
[[ -r $trust_roots ]] || fail 'install ca-certificates as described in docs/deploy.md'

getent group mac-desktop-tls >/dev/null || groupadd --system mac-desktop-tls
for user in mac-desktop mac-desktop-turn; do
    getent passwd "$user" >/dev/null ||
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$user"
done

install -d -m 0755 "$install_dir"
install -d -m 0750 -o root -g mac-desktop-tls "$config_dir/tls"
config_stage=$(mktemp -d "$config_dir/.install.XXXXXXXX")
trap 'rm -rf -- "$config_stage" "${binary_stage:-}"' EXIT
binary_stage=$(mktemp -d "$install_dir/.install.XXXXXXXX")

while IFS= read -r line; do
    line=${line//@TURN_REALM@/$realm}
    line=${line//@TURN_PRIVATE_IP@/$private_ip}
    line=${line//@TURN_PUBLIC_IP@/$public_ip}
    line=${line//@TURN_SHARED_SECRET@/${cfg_TURN_SHARED_SECRET:-}}
    printf '%s\n' "$line"
done < "$turn_template" > "$config_stage/turnserver.conf"
chgrp mac-desktop-turn "$config_stage/turnserver.conf"
chmod 0640 "$config_stage/turnserver.conf"
for key in "${config_keys[@]}"; do
    setting=cfg_$key
    printf '%s=%s\n' "$key" "${!setting}"
done > "$config_stage/server.env"
install -m 0755 -o root -g root "$go_binary" "$binary_stage/server"
install -m 0755 -o root -g root "$turn_binary" "$binary_stage/turnserver"
install -m 0755 -o root -g root "$lego_binary" "$binary_stage/lego"
install -m 0755 -o root -g root "$deploy_dir/publish-certificate.sh" "$binary_stage/publish-certificate"

mv -fT "$config_stage/server.env" "$config_dir/server.env"
mv -fT "$config_stage/turnserver.conf" "$config_dir/turnserver.conf"
for binary in server turnserver lego publish-certificate; do
    mv -fT "$binary_stage/$binary" "$install_dir/$binary"
done
install -m 0644 -o root -g root "$deploy_dir"/mac-desktop*.service "$deploy_dir"/mac-desktop-certificate.timer /etc/systemd/system/

go_ready() {
    curl --noproxy '*' --insecure --silent --max-time 1 --output /dev/null "https://127.0.0.1:$port/"
}

turn_ready() {
    local pid tcp udp
    pid=$(systemctl show --property=MainPID --value mac-desktop-turn.service) &&
        [[ $pid =~ ^[1-9][0-9]*$ ]] &&
        tcp=$(ss -H -ltnp "sport = :$turn_port") &&
        udp=$(ss -H -lunp "sport = :$turn_port") &&
        [[ $tcp == *"pid=$pid,"* && $udp == *"pid=$pid,"* ]] &&
        timeout 1s openssl s_client -brief -connect "$private_ip:$turn_tls_port" -servername "$realm" \
            -verify_hostname "$realm" -verify_return_error -CAfile "$trust_roots" </dev/null >/dev/null 2>&1
}

startup_failed() {
    local unit=$1
    systemctl status --no-pager "$unit" >&2 || true
    journalctl -u "$unit" -n 30 --no-pager >&2 || true
    fail "$unit did not become ready"
}

restart_and_wait() {
    local unit=$1 deadline
    shift
    systemctl restart "$unit" || startup_failed "$unit"
    deadline=$((SECONDS + 30))
    while (( SECONDS < deadline )); do
        if "$@"; then
            return 0
        fi
        sleep 1
    done
    startup_failed "$unit"
}

systemctl daemon-reload
systemctl start mac-desktop-certificate.service
restart_and_wait mac-desktop.service go_ready
restart_and_wait mac-desktop-turn.service turn_ready
systemctl enable mac-desktop.service mac-desktop-turn.service
systemctl enable --now mac-desktop-certificate.timer
