#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'install: %s\n' "$*" >&2
    exit 1
}

usage="usage: $0 --dry-run | --rollback [BACKUP] | --uninstall | GO_BINARY TURN_BINARY LEGO_BINARY ENV_FILE
       $0 (no arguments, from a MacDesktop-Server-<version>-linux-<arch>.tar.gz package)"

if [[ $# == 1 && $1 == --dry-run ]]; then
    cat <<'EOF'
From a deploy bundle without arguments: on first run, create /etc/mac-desktop/deploy.env with generated secrets
and an acme.env template, and stop until acme.env is filled in.
Validate the Go, coturn, and lego binaries and local environment files; a line with an unsupported key is
refused by name before anything changes.
Check MAC_DESKTOP_MIN_PROTOCOL_VERSION and MAC_DESKTOP_MIN_APP_VERSION the way the Go service does;
an upgrade keeps their values in server.env unless the environment file sets them.
Check Go HTTPS TCP (default 9443), coturn TCP/UDP 3478, TCP 5349, and UDP 61000–61099 for conflicts.
From a deploy bundle: download lego for this machine (amd64 or arm64) and build coturn from source,
both at pinned, checksum-verified versions (cached for upgrades).
Before upgrading an existing installation, back up its configuration, binaries, units, and data directories
to /var/backups/mac-desktop, keeping the five most recent backups.
Create the mac-desktop and mac-desktop-turn system users and the mac-desktop-tls group.
Install the Go binary, render the coturn configuration, and install the certificate hook and systemd units.
Remove /var/lib/mac-desktop/owner-setup-code, which nothing reads since the admin opens accounts.
Install the tmpfiles rule for coturn's log directory /var/log/mac-desktop-turn, whose turn.log the Go service
reads for the admin console's relay traffic and empties, and create that directory. Enable
mac-desktop-turn-log.timer, which empties turn.log every minute while the Go service is not running or once it
is larger than 128 MiB; when systemctl cannot tell whether the Go service is running, only past 128 MiB.
Run DNS-01 certificate issuance/renewal and publish the certificate pair.
Restart mac-desktop.service and mac-desktop-turn.service and wait for HTTPS, TURN, and TURN over TLS.
Enable both services and the certificate timer.
--rollback restores the most recent backup (or the given one), restarts the services and the log timer,
and waits for Go HTTPS.
--uninstall (uninstall.sh) stops and disables the services and the timers, removes the units, the tmpfiles rule,
coturn's log directory and /usr/local/lib/mac-desktop, and keeps the configuration, data, certificates,
backups, and system users.
EOF
    exit 0
fi

deploy_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
config_dir=/etc/mac-desktop
install_dir=/usr/local/lib/mac-desktop
state_dir=/var/lib/mac-desktop
acme_state_dir=/var/lib/mac-desktop-acme
backup_dir=/var/backups/mac-desktop
cache_dir=/var/cache/mac-desktop
turn_log_dir=/var/log/mac-desktop-turn
tmpfiles_conf=/etc/tmpfiles.d/mac-desktop-turn.conf
# Bounds coturn's turn.log while the Go service does not read it (DKS-514).
log_timer=mac-desktop-turn-log.timer
trust_roots=/etc/pki/tls/certs/ca-bundle.crt
acme_env="$config_dir/acme.env"
keep_backups=5

in_progress="$install_dir/.upgrade-in-progress"

if [[ ${1:-} == --uninstall ]]; then
    [[ $# == 1 ]] || fail "$usage"
    [[ $(uname -s) == Linux && $(id -u) == 0 ]] || fail 'uninstall requires root on Linux with systemd'
    installed=()
    for unit in mac-desktop-certificate.timer "$log_timer" mac-desktop.service mac-desktop-turn.service; do
        if [[ -e /etc/systemd/system/$unit ]]; then
            installed+=("$unit")
        fi
    done
    if (( ${#installed[@]} == 0 )) && [[ ! -e $install_dir ]]; then
        printf 'install: nothing to uninstall\n' >&2
        exit 0
    fi
    if [[ -d $config_dir ]]; then
        exec 9>"$config_dir/.install.lock"
        flock -x 9
    fi
    # Stop the timer first so it cannot start a renewal while the services go away.
    for unit in "${installed[@]}"; do
        systemctl disable --now "$unit"
        if [[ $unit == *.timer ]]; then
            systemctl stop "${unit%.timer}.service"
        fi
    done
    rm -f -- /etc/systemd/system/mac-desktop*.service /etc/systemd/system/mac-desktop-certificate.timer \
        "/etc/systemd/system/$log_timer" "$tmpfiles_conf"
    systemctl daemon-reload
    # coturn's log holds client addresses and installation IDs; nothing reads it any more.
    rm -rf -- "$install_dir" "$turn_log_dir"
    for path in "$config_dir" "$state_dir" "$acme_state_dir" "$backup_dir"; do
        if [[ -e $path ]]; then
            printf 'install: kept %s\n' "$path" >&2
        fi
    done
    printf 'install: removed the Mac Desktop services; run install.sh again to reinstall with the kept settings and data\n' >&2
    exit 0
fi

# Archive the installation's configuration (with local secrets), programs, units, and data
# directories. Archives stay root-only. Lock files are left out so a restore cannot replace
# a lock another run holds.
archive_installation() {
    local archive=$1 path paths=() tar_options=(--exclude '*.lock') status=0
    install -d -m 0700 "$backup_dir"
    for path in "$config_dir" "$install_dir" "$state_dir" "$acme_state_dir" "$tmpfiles_conf" \
                /etc/systemd/system/mac-desktop*.service /etc/systemd/system/mac-desktop-certificate.timer \
                "/etc/systemd/system/$log_timer"; do
        if [[ -e $path ]]; then
            paths+=("$path")
        fi
    done
    # The running service may rewrite its data files while they are archived. GNU tar reports that
    # with exit status 1; each file is still archived whole because the service replaces files atomically.
    # Not `tar --version | grep -q`: under pipefail, grep exiting early can fail tar with SIGPIPE (SC2337).
    if grep -q 'GNU tar' <<<"$(tar --version 2>/dev/null)"; then
        tar_options+=(--warning=no-file-changed)
        tar "${tar_options[@]}" -czPf "$archive.partial" "${paths[@]}" || status=$?
        (( status != 1 )) || status=0
    else
        tar "${tar_options[@]}" -czPf "$archive.partial" "${paths[@]}" || status=$?
    fi
    if (( status != 0 )); then
        rm -f -- "$archive.partial"
        fail "could not back up the current installation to $backup_dir"
    fi
    mv -fT "$archive.partial" "$archive"
}

valid_go_port() {
    local port=$1
    [[ $port =~ ^[1-9][0-9]{3,4}$ ]] && (( port >= 1024 && port <= 65535 ))
}

has_tcp_listener() {
    local port=$1 pid=$2 tcp
    tcp=$(ss -H -ltnp "sport = :$port") && [[ $tcp == *"pid=$pid,"* ]]
}

go_ready() {
    local port=$1 pid
    pid=$(systemctl show --property=MainPID --value mac-desktop.service) &&
        [[ $pid =~ ^[1-9][0-9]*$ ]] &&
        has_tcp_listener "$port" "$pid" &&
        curl --noproxy '*' --insecure --silent --max-time 1 --output /dev/null "https://127.0.0.1:$port/"
}

wait_for_ready() {
    local deadline=$((SECONDS + 30))
    while (( SECONDS < deadline )); do
        if "$@"; then
            return 0
        fi
        if (( SECONDS < deadline )); then
            sleep 1
        fi
    done
    return 1
}

show_service_diagnostics() {
    local unit=$1
    systemctl status --no-pager "$unit" >&2 || true
    journalctl -u "$unit" -n 30 --no-pager >&2 || true
}

if [[ ${1:-} == --rollback ]]; then
    [[ $# -le 2 ]] || fail "$usage"
    [[ $(uname -s) == Linux && $(id -u) == 0 ]] || fail 'rollback requires root on Linux with systemd'
    umask 077
    if [[ $# == 2 ]]; then
        backup=$2
    else
        backups=("$backup_dir"/mac-desktop-*.tar.gz)
        backup=${backups[${#backups[@]} - 1]}
    fi
    [[ -f $backup ]] || fail "no backup to restore in $backup_dir"
    tar -tzf "$backup" >/dev/null 2>&1 || fail "$backup is not a readable backup; nothing was changed"
    exec 9>"$config_dir/.install.lock"
    flock -x 9
    # Keep what is being replaced, in case the rollback itself has to be undone.
    archive_installation "$backup_dir/pre-rollback.tar.gz"
    units=(mac-desktop.service mac-desktop-turn.service mac-desktop-certificate.timer "$log_timer")
    systemctl stop "$log_timer" "${log_timer%.timer}.service" mac-desktop-certificate.timer \
        mac-desktop-certificate.service mac-desktop.service mac-desktop-turn.service
    # If the restore stops halfway, bring the services back rather than leave them down.
    trap 'systemctl enable --now "${units[@]}" >/dev/null 2>&1 || true' EXIT
    tar -xpPzf "$backup"
    rm -f -- "$in_progress"
    # A certificate renewed after the backup leaves a version directory nothing points to.
    current=$(readlink -- "$config_dir/tls/current" 2>/dev/null || true)
    for version in "$config_dir"/tls/version.*; do
        if [[ -d $version && ${version##*/} != "$current" ]]; then
            rm -rf -- "$version"
        fi
    done
    systemctl daemon-reload
    if ! systemctl enable --now "${units[@]}"; then
        show_service_diagnostics mac-desktop.service
        fail "could not start the restored services and timers from $backup"
    fi
    trap - EXIT
    # The backup may use a different HTTPS port from the installation it replaced.
    if ! port=$(sed -n 's/^[[:space:]]*MAC_DESKTOP_PORT[[:space:]]*=[[:space:]]*//p' "$config_dir/server.env" | tail -n 1) ||
        ! valid_go_port "$port"; then
        show_service_diagnostics mac-desktop.service
        fail "no valid MAC_DESKTOP_PORT in $config_dir/server.env after restoring $backup"
    fi
    if ! wait_for_ready go_ready "$port"; then
        show_service_diagnostics mac-desktop.service
        fail "mac-desktop.service did not become ready on HTTPS port $port after restoring $backup"
    fi
    systemctl is-active --quiet mac-desktop-turn.service ||
        fail "mac-desktop-turn.service is not running after restoring $backup; see journalctl -u mac-desktop-turn.service"
    printf 'install: restored %s (the replaced state is in %s)\n' "$backup" "$backup_dir/pre-rollback.tar.gz" >&2
    exit 0
fi

case $# in
    0)
        bundle=yes
        go_binary="$deploy_dir/bin/mac-desktop-server"
        env_file="$config_dir/deploy.env"
        ;;
    4)
        bundle=no
        go_binary=$1
        turn_binary=$2
        lego_binary=$3
        env_file=$4
        ;;
    *) fail "$usage" ;;
esac
[[ $(uname -s) == Linux && $(id -u) == 0 ]] || fail 'apply requires root on Linux with systemd'
umask 077

# Create the two local configuration files on the first run from a bundle.
# Existing files are never modified.
first_run_setup() {
    local staged created=()
    install -d -m 0755 "$config_dir"
    if [[ ! -e $env_file ]]; then
        local turn_secret
        turn_secret=$(openssl rand -hex 32)
        staged=$(mktemp "$config_dir/.deploy.env.XXXXXXXX")
        sed -e "s/^TURN_SHARED_SECRET=\$/TURN_SHARED_SECRET=$turn_secret/" "$deploy_dir/env.example" > "$staged"
        mv -fT "$staged" "$env_file"
        created+=("$env_file")
    fi
    if [[ ! -e $acme_env ]]; then
        staged=$(mktemp "$config_dir/.acme.env.XXXXXXXX")
        cat > "$staged" <<'EOF'
# DNS-01 settings for the certificate (systemd EnvironmentFile syntax).
# Fill in every empty value, then run the same install command again.
# For another DNS provider, see docs/deploy.md.
ACME_EMAIL=
ACME_DNS_PROVIDER=route53
AWS_REGION=ap-northeast-2
AWS_HOSTED_ZONE_ID=
EOF
        mv -fT "$staged" "$acme_env"
        created+=("$acme_env")
    fi
    if (( ${#created[@]} )); then
        printf 'install: created %s\n' "${created[@]}" >&2
    fi
}

if [[ $bundle == yes ]]; then
    [[ -f $go_binary && -x $go_binary ]] ||
        fail "run install.sh without arguments from an unpacked MacDesktop-Server-<version>-linux-<arch>.tar.gz"
    first_run_setup
fi

[[ -f $env_file && $(stat -c '%u:%a' -- "$env_file") == 0:600 ]] ||
    fail 'ENV_FILE must be a root-owned regular file with mode 0600'
[[ -f $acme_env && $(stat -c '%u:%a' -- "$acme_env") == 0:600 ]] ||
    fail "create root-owned $acme_env with mode 0600"
missing=$(awk -F= '/^[[:space:]]*(#|$)/ { next } $2 == "" { printf " %s", $1 }' "$acme_env")
grep -q '^ACME_EMAIL=.' "$acme_env" || [[ $missing == *" ACME_EMAIL"* ]] || missing+=" ACME_EMAIL"
[[ -z $missing ]] || fail "fill in$missing in $acme_env (see docs/deploy.md), then run the same command again"

# Read the documented KEY=value subset of EnvironmentFile without executing it.
config_keys=(MAC_DESKTOP_PORT MAC_DESKTOP_DATA_DIR
             TLS_CERT_FILE TLS_KEY_FILE TLS_TRUST_ROOTS_FILE TURN_URLS
             TURN_SHARED_SECRET TURN_REALM TURN_PRIVATE_IP TURN_PUBLIC_IP
             MAC_DESKTOP_MIN_PROTOCOL_VERSION MAC_DESKTOP_MIN_APP_VERSION)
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
        # Only a key that looks like one is named: the rest of the line may be a secret.
        *)
            [[ $line == *=* && $key =~ ^[A-Z_]{1,64}$ ]] ||
                fail 'ENV_FILE contains an unsupported line (expected KEY=value or a comment)'
            fail "ENV_FILE contains an unsupported line for $key (not a setting install.sh knows; remove it)"
            ;;
    esac
done < "$env_file"

cfg_MAC_DESKTOP_DATA_DIR=${cfg_MAC_DESKTOP_DATA_DIR:-$state_dir}
[[ $cfg_MAC_DESKTOP_DATA_DIR == "$state_dir" ]] ||
    fail "MAC_DESKTOP_DATA_DIR must match systemd StateDirectory ($state_dir)"

[[ ${cfg_TURN_SHARED_SECRET:-} =~ ^[[:xdigit:]]{64}$ ]] ||
    fail 'TURN_SHARED_SECRET must be generated with openssl rand -hex 32'

# An upgrade keeps the minimum versions already in server.env (they may have been edited there by
# hand) unless ENV_FILE sets them. A protocol version from ENV_FILE never takes the kept App version,
# which names the first App for an older protocol. As in systemd, the last assignment counts.
kept_keys=()
if [[ -z ${cfg_MAC_DESKTOP_MIN_PROTOCOL_VERSION:-} ]]; then
    kept_keys+=(MAC_DESKTOP_MIN_PROTOCOL_VERSION)
    [[ -n ${cfg_MAC_DESKTOP_MIN_APP_VERSION:-} ]] || kept_keys+=(MAC_DESKTOP_MIN_APP_VERSION)
fi
if [[ -f $config_dir/server.env && ${#kept_keys[@]} -gt 0 ]]; then
    for key in "${kept_keys[@]}"; do
        value=$(sed -n "s/^[[:space:]]*$key=//p" "$config_dir/server.env" | tail -n 1)
        if [[ -n $value ]]; then
            printf -v "cfg_$key" '%s' "$value"
            printf 'install: keeping %s=%s from %s\n' "$key" "$value" "$config_dir/server.env" >&2
        fi
    done
fi

# The Go service refuses to start without a valid App version for a minimum above 0
# (server/protocol_version.go), so stop here instead of installing a service that cannot start.
min_protocol=${cfg_MAC_DESKTOP_MIN_PROTOCOL_VERSION:-0}
[[ $min_protocol =~ ^[0-9]{1,9}$ ]] ||
    fail "MAC_DESKTOP_MIN_PROTOCOL_VERSION must be a non-negative integer (at most 9 digits), got $min_protocol"
if [[ ! $min_protocol =~ ^0+$ ]]; then
    [[ -n ${cfg_MAC_DESKTOP_MIN_APP_VERSION:-} ]] ||
        fail "MAC_DESKTOP_MIN_PROTOCOL_VERSION=$min_protocol requires MAC_DESKTOP_MIN_APP_VERSION," \
            "the first App version that speaks protocol $min_protocol (for example 0.2)"
    [[ $cfg_MAC_DESKTOP_MIN_APP_VERSION =~ ^[0-9][0-9A-Za-z.+-]{0,31}$ ]] ||
        fail "MAC_DESKTOP_MIN_APP_VERSION must be an App version such as 0.2" \
            "(starting with a digit; digits, letters, '.', '+' or '-'; at most 32 characters)," \
            "got $cfg_MAC_DESKTOP_MIN_APP_VERSION"
fi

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
if ! valid_go_port "$port"; then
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

[[ -r $trust_roots ]] || fail 'install ca-certificates as described in docs/deploy.md'

if [[ $bundle == yes ]]; then
    dependencies=$(bash "$deploy_dir/fetch-dependencies.sh" "$cache_dir") ||
        fail 'could not prepare coturn and lego'
    read -r turn_binary lego_binary <<< "$dependencies"
fi
for binary in "$go_binary" "$turn_binary" "$lego_binary"; do
    [[ -f $binary && -x $binary ]] || fail "provide an executable Linux binary at $binary"
done

# Back up an existing installation before it changes, so a failed upgrade can be undone with
# --rollback. A run that stopped partway leaves the marker behind; retrying it must not replace
# the last good backup with the half-installed state, so it takes no new backup.
backup_installation() {
    [[ -e $install_dir/server ]] || return 0
    if [[ -e $in_progress ]]; then
        printf 'install: the previous install did not finish; keeping the existing backups\n' >&2
        return 0
    fi
    local stamp archive n=0 backups excess
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    while archive=$(printf '%s/mac-desktop-%s-%02d.tar.gz' "$backup_dir" "$stamp" "$n") && [[ -e $archive ]]; do
        n=$((n + 1))
    done
    archive_installation "$archive"
    printf 'install: backed up the current installation to %s\n' "$archive" >&2
    backups=("$backup_dir"/mac-desktop-*.tar.gz)
    excess=$(( ${#backups[@]} - keep_backups ))
    if (( excess > 0 )); then
        rm -f -- "${backups[@]:0:excess}"
    fi
}
backup_installation

getent group mac-desktop-tls >/dev/null || groupadd --system mac-desktop-tls
for user in mac-desktop mac-desktop-turn; do
    getent passwd "$user" >/dev/null ||
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$user"
done

install -d -m 0755 "$install_dir"
: > "$in_progress"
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
    if [[ -n ${!setting:-} ]]; then
        printf '%s=%s\n' "$key" "${!setting}"
    fi
done > "$config_stage/server.env"
install -m 0755 -o root -g root "$go_binary" "$binary_stage/server"
install -m 0755 -o root -g root "$turn_binary" "$binary_stage/turnserver"
install -m 0755 -o root -g root "$lego_binary" "$binary_stage/lego"
install -m 0755 -o root -g root "$deploy_dir/publish-certificate.sh" "$binary_stage/publish-certificate"
install -m 0755 -o root -g root "$deploy_dir/trim-turn-log.sh" "$binary_stage/trim-turn-log"
# Keep this script next to the programs so --rollback works without a deploy bundle.
install -m 0755 -o root -g root "$deploy_dir/install.sh" "$binary_stage/install.sh"

mv -fT "$config_stage/server.env" "$config_dir/server.env"
mv -fT "$config_stage/turnserver.conf" "$config_dir/turnserver.conf"
for binary in server turnserver lego publish-certificate trim-turn-log install.sh; do
    mv -fT "$binary_stage/$binary" "$install_dir/$binary"
done
install -m 0644 -o root -g root "$deploy_dir"/mac-desktop*.service "$deploy_dir"/mac-desktop-certificate.timer \
    "$deploy_dir/$log_timer" /etc/systemd/system/
# coturn's log directory exists before the Go service starts, so its ReadWritePaths= takes hold (DKS-514).
install -m 0644 -o root -g root "$deploy_dir/mac-desktop-turn.tmpfiles" "$tmpfiles_conf"
systemd-tmpfiles --create "$tmpfiles_conf"
# The owner setup code from before the admin opened accounts (ADR 0005); nothing reads it any more.
rm -f -- "$state_dir/owner-setup-code"

turn_ready() {
    local pid udp
    pid=$(systemctl show --property=MainPID --value mac-desktop-turn.service) &&
        [[ $pid =~ ^[1-9][0-9]*$ ]] &&
        has_tcp_listener "$turn_port" "$pid" &&
        udp=$(ss -H -lunp "sport = :$turn_port") &&
        [[ $udp == *"pid=$pid,"* ]] &&
        timeout 1s openssl s_client -brief -connect "$private_ip:$turn_tls_port" -servername "$realm" \
            -verify_hostname "$realm" -verify_return_error -CAfile "$trust_roots" </dev/null >/dev/null 2>&1
}

startup_failed() {
    local unit=$1
    show_service_diagnostics "$unit"
    # coturn logs to turn.log only (no-stdout-log).
    if [[ $unit == mac-desktop-turn.service && -f $turn_log_dir/turn.log ]]; then
        tail -n 30 -- "$turn_log_dir/turn.log" >&2 || true
    fi
    fail "$unit did not become ready. After an upgrade, restore the previous installation with: sudo bash $install_dir/install.sh --rollback"
}

restart_and_wait() {
    local unit=$1
    shift
    systemctl restart "$unit" || startup_failed "$unit"
    wait_for_ready "$@" || startup_failed "$unit"
}

systemctl daemon-reload
systemctl start mac-desktop-certificate.service
restart_and_wait mac-desktop.service go_ready "$port"
restart_and_wait mac-desktop-turn.service turn_ready
systemctl enable mac-desktop.service mac-desktop-turn.service
systemctl enable --now mac-desktop-certificate.timer "$log_timer"
if [[ -f $deploy_dir/VERSION ]]; then
    install -m 0644 -o root -g root "$deploy_dir/VERSION" "$install_dir/VERSION"
fi
rm -f -- "$in_progress"
# The Go service saves the admin only once the initial password is changed (ADR 0005).
if ! grep -qs '"admin"' "$state_dir/accounts.json"; then
    printf 'install: sign in to the admin console now as admin with the initial password 123qwe and change it; until then anyone who knows it can sign in\n' >&2
fi
