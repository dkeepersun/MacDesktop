#!/bin/bash
set -euo pipefail

anchor=com.apple/mac-desktop-weak-network
state=/var/run/mac-desktop-weak-network
out_pipe=42870
in_pipe=42871
jitter_pipe=42872

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

open_lock() {
    umask 077
    exec 9>"$state.lock"
}

pf_enable_token() {
    local output
    output=$(<"$state/enable")
    [[ "$output" =~ Token[[:blank:]]*:[[:blank:]]*([0-9]+) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

pf_read() {
    local output
    # Some pfctl show commands print ioctl errors while exiting successfully.
    if output=$(LC_ALL=C /sbin/pfctl -q "$@" 2>&1) &&
        [[ "$output" != pfctl:* && "$output" != *$'\n'pfctl:* ]]; then
        printf '%s' "$output"
    else
        printf '%s\n' "$output" >&2
        return 1
    fi
}

release_pf_reference() {
    local result
    if result=$(LC_ALL=C /sbin/pfctl -q -X "$1" 2>&1); then return 0; fi
    # A previous restore may have released the token before deleting state.
    case "$result" in
        "pfctl: pf: token invalid"|"pfctl: DIOCSTOPREF: No such file or directory") return 0 ;;
    esac
    printf '%s\n' "$result" >&2
    return 1
}

require_inert_pf_ruleset() {
    local kind listing rule
    local anchor_hook='^(anchor|(nat|binat|rdr|dummynet)-anchor) "[^"]+"( all)?$'
    local scrub_hook='^scrub-anchor "[^"]+"( all( fragment reassemble)?)?$'
    for kind in rules nat dummynet; do
        listing=$(pf_read "$@" -s "$kind") || die "Cannot inspect loaded PF $kind."
        while read -r rule; do
            case "$rule" in
                ""|"FILTER RULES:"|"TRANSLATION RULES:"|"DUMMYNET RULES:") continue ;;
            esac
            [[ "$rule" =~ $anchor_hook || "$rule" =~ $scrub_hook ]] ||
                die "PF 当前停用且已载有其他规则，启用会影响整机网络，已取消"
        done <<< "$listing"
    done
}

require_pf_can_enable() {
    local info status states rulesets ruleset disabled=no
    info=$(pf_read -s info) || die "Cannot read PF status."
    read -r status <<< "$info"
    case "$status" in
        "Status: Enabled"|"Status: Enabled for "*) ;;
        "Status: Disabled"|"Status: Disabled for "*) disabled=yes ;;
        *) die "Cannot determine whether PF is enabled." ;;
    esac

    # Enabling PF activates every loaded ruleset. Check the root and all named
    # anchors, since pfctl's NAT and dummynet listings do not recurse.
    if [[ "$disabled" == yes ]]; then
        states=$(pf_read -s states) || die "Cannot inspect existing PF states."
        [[ -z "$states" || "$states" == "STATES:" ]] ||
            die "PF is disabled and has existing states. Refusing to enable it."
        require_inert_pf_ruleset
    fi
    rulesets=$(pf_read -v -s Anchors) || die "Cannot list loaded PF anchors."
    while read -r ruleset; do
        [[ -n "$ruleset" ]] || continue
        [[ "$ruleset" != "$anchor" && "$ruleset" != "$anchor/"* ]] ||
            die "The weak-network PF anchor is already in use."
        if [[ "$disabled" == yes ]]; then require_inert_pf_ruleset -a "$ruleset"; fi
    done <<< "$rulesets"
}

cleanup() {
    # Remove packet classification before deleting pipes that can still hold packets.
    if [[ -f "$state/anchor" ]]; then
        /sbin/pfctl -a "$anchor" -F dummynet || return 1
        rm "$state/anchor"
    fi
    local pipe
    for pipe in "$out_pipe" "$in_pipe" "$jitter_pipe"; do
        if [[ -f "$state/$pipe" ]]; then
            if pipe_exists "$pipe"; then
                /usr/sbin/dnctl pipe delete "$pipe" || return 1
            fi
            rm "$state/$pipe"
        fi
    done
    if [[ -f "$state/enable" ]]; then
        local token
        if token=$(pf_enable_token); then
            release_pf_reference "$token" || return 1
        fi
        rm "$state/enable"
    fi
    rm -f "$state/running" "$state/rules"
    rmdir "$state"
}

finish() {
    local result=$?
    trap '' INT TERM HUP
    cleanup || result=1
    exit "$result"
}

pipe_exists() {
    local listing
    listing=$(/usr/sbin/dnctl pipe show "$1") || die "Cannot read dummynet pipes."
    [[ "$listing" == "$1:"* ]]
}

restore() (
    # Keep a reference to the original directory while waiting for its owner.
    cd "$state" 2>/dev/null || exit 0
    open_lock
    local deadline=$((SECONDS + 5))
    until /usr/bin/lockf -s -t 0 9; do
        [[ $? == 75 ]] || die "Cannot lock the weak-network state."
        # A stop request must never recreate a file during cleanup.
        rm -f running
        (( SECONDS < deadline )) || die "Weak-network cleanup is still running."
        sleep 0.1
    done
    [[ . -ef "$state" ]] || exit 0
    trap '' INT TERM HUP
    cleanup
)

address_family() {
    local address="$1"
    if [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octet
        local -a octets
        IFS=. read -ra octets <<< "$address"
        for octet in "${octets[@]}"; do
            [[ "$octet" != 0?* ]] && (( 10#$octet <= 255 )) || return 1
        done
        printf 'inet'
    elif [[ "$address" == *:* && "$address" =~ ^[[:xdigit:]:]+$ ]]; then
        # pfctl validates the IPv6 literal before installing any rules.
        printf 'inet6'
    else
        return 1
    fi
}

print_rules() {
    if [[ "$preset" == lan-wifi ]]; then
        # Positive delay on one direction only. Tag reinjected packets so
        # the 25 ms branch never falls through to the ordinary outbound pipe.
        printf 'dummynet out quick %s proto udp from %s to %s probability 20%% tag MAC_DESKTOP_NETEM pipe %s\n' \
            "$family" "$host" "$peer" "$jitter_pipe"
        printf 'dummynet out quick %s proto udp from %s to %s ! tagged MAC_DESKTOP_NETEM pipe %s\n' \
            "$family" "$host" "$peer" "$out_pipe"
    else
        printf 'dummynet out quick %s proto udp from %s to %s pipe %s\n' "$family" "$host" "$peer" "$out_pipe"
    fi
    printf 'dummynet in quick %s proto udp from %s to %s pipe %s\n' "$family" "$peer" "$host" "$in_pipe"
}

configure_pipe() {
    local pipe="$1" delay="$2"
    if [[ "$dry_run" == yes ]]; then
        printf 'dnctl pipe %s config bw %s delay %s plr %s\n' "$pipe" "$bandwidth" "$delay" "$loss"
    else
        touch "$state/$pipe"
        /usr/sbin/dnctl pipe "$pipe" config bw "$bandwidth" delay "$delay" plr "$loss"
    fi
}

configure_pipes() {
    configure_pipe "$out_pipe" "$delay"
    configure_pipe "$in_pipe" "$delay"
    if [[ "$preset" == lan-wifi ]]; then configure_pipe "$jitter_pipe" 25; fi
}

if [[ "${1:-}" == --restore && $# == 1 ]]; then
    (( EUID == 0 )) || die "Run --restore with sudo."
    restore
    exit
fi

dry_run=no
if [[ "${1:-}" == --dry-run ]]; then dry_run=yes; shift; fi
[[ $# == 3 ]] || die "Usage: $0 [--dry-run] {lan-wifi|wan-good|wan-fair|wan-poor} HOST_IP PEER_IP
       sudo $0 --restore"

preset="$1" host="$2" peer="$3"
case "$preset" in
    lan-wifi) bandwidth=0; delay=0; loss=0.02 ;;
    wan-good) bandwidth=20Mbit/s; delay=20; loss=0.005 ;;
    wan-fair) bandwidth=8Mbit/s; delay=50; loss=0.02 ;;
    wan-poor) bandwidth=4Mbit/s; delay=75; loss=0.03 ;;
    *) die "Unknown weak-network preset: $preset" ;;
esac
family=$(address_family "$host") || die "Use a literal host IP address."
peer_family=$(address_family "$peer") || die "Use a literal peer IP address."
[[ "$host" != "$peer" && "$family" == "$peer_family" ]] || die "Use distinct IP addresses of the same family."

if [[ "$dry_run" == yes ]]; then
    print_rules
    configure_pipes
    exit
fi

(( EUID == 0 )) || die "Run the weak-network session with sudo."
open_lock
/usr/bin/lockf -s -t 0 9 || die "A weak-network session already holds the lock. Use --restore."
mkdir "$state" || die "A weak-network session already exists. Use --restore."
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
touch "$state/running"

require_pf_can_enable
root_rules=$(pf_read -s dummynet)
[[ "$root_rules" == *'dummynet-anchor "com.apple/*"'* ]] || die "PF does not have the macOS dummynet anchor."
for pipe in "$out_pipe" "$in_pipe" "$jitter_pipe"; do
    if pipe_exists "$pipe"; then die "Dummynet pipe $pipe is already in use."; fi
done
print_rules > "$state/rules"
/sbin/pfctl -n -a "$anchor" -f "$state/rules"
configure_pipes
# Preserve the reference token even when Ctrl+C arrives during pfctl -E.
(trap '' INT TERM HUP; exec /sbin/pfctl -E) > "$state/enable" 2>&1 || die "$(<"$state/enable")"
pf_enable_token >/dev/null || die "$(<"$state/enable")"
touch "$state/anchor"
/sbin/pfctl -a "$anchor" -f "$state/rules"
printf '%s\n' "$preset active for UDP between $host and $peer. Ctrl+C or --restore ends it."
while [[ -f "$state/running" ]]; do sleep 1; done
