#!/usr/bin/env bash
# Install or upgrade the optional Go service for the current macOS login.
# Shipped as install.sh in MacDesktop-Server-<version>-macos-universal.tar.gz, next to bin/.
set -euo pipefail

label=com.dkeepersun.macdesktop.server
script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
support="$HOME/Library/Application Support/mac-desktop-server"
binary="$support/mac-desktop-server"
default_data="$support/data"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
log="$HOME/Library/Logs/mac-desktop-server.log"
domain="gui/$(id -u)"
job="$domain/$label"

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

uninstall=no
case "$#:${1:-}" in
    1:--uninstall) uninstall=yes ;;
    0:|1:*) source_binary="${1:-$script_dir/bin/mac-desktop-server}"
            [[ -f "$source_binary" && -x "$source_binary" ]] ||
                fail "Missing executable Go service: $source_binary" ;;
    *) fail "Usage: $0 [mac-desktop-server-binary]" ;;
esac

launchctl print "$domain" >/dev/null 2>&1 ||
    fail "LaunchAgent requires a macOS login session ($domain)."
mkdir -p "$agents"
work=$(mktemp -d "$agents/.$label.XXXXXXXX")
phase=staging
was_loaded=no

# shellcheck disable=SC2329 # Called by restore from the EXIT trap.
restore_file() {
    local previous="$1" current="$2"
    if [[ ! -f "$previous" ]]; then
        rm -f "$current"
    elif cmp -s "$previous" "$current" &&
        [[ $(stat -f '%p:%u:%g' "$previous") == "$(stat -f '%p:%u:%g' "$current")" ]]; then
        # A failed replacement can leave the original file in place.
        return 0
    else
        mv -f "$previous" "$current"
    fi
}

# shellcheck disable=SC2329 # Called by the EXIT trap through cleanup.
restore() {
    if [[ $phase == replacing ]]; then
        if launchctl print "$job" >/dev/null 2>&1; then
            launchctl bootout "$job" || return
        fi
        restore_file "$work/previous-binary" "$binary" || return
        restore_file "$work/previous.plist" "$plist" || return
    fi
    if [[ $was_loaded == yes ]] && ! launchctl print "$job" >/dev/null 2>&1; then
        launchctl bootstrap "$domain" "$plist"
    fi
}

# shellcheck disable=SC2329 # Called by the EXIT trap.
cleanup() {
    local status=$?
    if (( status != 0 )) && [[ $phase != staging ]]; then
        if restore; then
            printf 'Restored the Go service to its previous installation state.\n' >&2
        else
            printf 'Could not restore the Go service. Recovery files remain in %s.\n' "$work" >&2
            return
        fi
    fi
    rm -rf "$work"
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if launchctl print "$job" >/dev/null 2>&1; then
    was_loaded=yes
fi
[[ ! -e "$binary" || -f "$binary" ]] || fail "Go service path is not a file: $binary"
[[ ! -e "$plist" || -f "$plist" ]] || fail "LaunchAgent path is not a file: $plist"
if [[ -f "$binary" ]]; then
    cp -p "$binary" "$work/previous-binary"
fi
if [[ -f "$plist" ]]; then
    cp -p "$plist" "$work/previous.plist"
elif [[ $was_loaded == yes ]]; then
    fail "Loaded LaunchAgent has no plist at $plist."
fi

new_plist="$work/new.plist"
if [[ $uninstall == no ]]; then
    mkdir -p "$support" "$(dirname -- "$log")"
    install -m 755 "$source_binary" "$work/new-binary"
    if [[ -f "$plist" ]]; then
        cp "$plist" "$new_plist"
        plutil -lint -s "$new_plist"
    else
        plutil -create xml1 "$new_plist"
    fi

    # Keep existing arguments and settings when adopting an earlier local install.
    if ! plutil -extract ProgramArguments raw -expect array -o /dev/null "$new_plist" 2>/dev/null; then
        plutil -replace ProgramArguments -array "$new_plist"
    fi
    if plutil -type ProgramArguments.0 "$new_plist" >/dev/null 2>&1; then
        plutil -remove ProgramArguments.0 "$new_plist"
    fi
    plutil -insert ProgramArguments.0 -string "$binary" "$new_plist"
    if plutil -type Program "$new_plist" >/dev/null 2>&1; then
        plutil -remove Program "$new_plist"
    fi
    plutil -replace Label -string "$label" "$new_plist"
    plutil -replace RunAtLoad -bool YES "$new_plist"
    plutil -replace KeepAlive -bool YES "$new_plist"
    plutil -replace StandardOutPath -string "$log" "$new_plist"
    plutil -replace StandardErrorPath -string "$log" "$new_plist"
    if ! plutil -type WorkingDirectory "$new_plist" >/dev/null 2>&1; then
        plutil -insert WorkingDirectory -string "$support" "$new_plist"
    fi

    # The admin, accounts and device credentials live in MAC_DESKTOP_DATA_DIR and
    # are lost on restart without it. Keep a value the installation already sets,
    # including an empty one, which keeps the in-memory development setup.
    if [[ $(plutil -type EnvironmentVariables "$new_plist" 2>/dev/null) != dictionary ]]; then
        plutil -replace EnvironmentVariables -dictionary "$new_plist"
    fi
    if ! plutil -type EnvironmentVariables.MAC_DESKTOP_DATA_DIR "$new_plist" >/dev/null 2>&1; then
        plutil -insert EnvironmentVariables.MAC_DESKTOP_DATA_DIR -string "$default_data" "$new_plist"
    fi
    # Devices sign in to accounts instead of the access key (DKS-266).
    if plutil -type EnvironmentVariables.MAC_DESKTOP_ACCESS_KEY "$new_plist" >/dev/null 2>&1; then
        plutil -remove EnvironmentVariables.MAC_DESKTOP_ACCESS_KEY "$new_plist"
        printf 'Removed MAC_DESKTOP_ACCESS_KEY: devices now sign in to accounts.\n'
    fi
    data=$(plutil -extract EnvironmentVariables.MAC_DESKTOP_DATA_DIR raw -expect string -o - "$new_plist") ||
        fail "MAC_DESKTOP_DATA_DIR in $plist must be a string."
    if [[ $data == "$default_data" ]]; then
        mkdir -p "$data"
        chmod 700 "$data"
    fi
fi

if [[ $was_loaded == yes ]]; then
    phase=stopping
    launchctl bootout "$job"
fi
phase=replacing
if [[ $uninstall == yes ]]; then
    rm -f "$plist" "$binary"
    data=$default_data
    if [[ -f "$work/previous.plist" ]]; then
        data=$(plutil -extract EnvironmentVariables.MAC_DESKTOP_DATA_DIR raw -expect string -o - \
            "$work/previous.plist" 2>/dev/null) || data=$default_data
    fi
    printf 'Removed %s. Logs are retained in %s.\n' "$label" "$log"
    if [[ -n $data && -d $data ]]; then
        printf 'Accounts and device data are retained in %s.\n' "$data"
    fi
    exit
fi

mv -f "$work/new-binary" "$binary"
mv -f "$new_plist" "$plist"
# The admin console's address on this Mac, from the address the Go service reports it listens on.
admin_console_address() {
    local listening scheme port host
    listening=$(tail -c "+$((log_size + 1))" "$log" | awk '/signaling listening on/ { address = $NF } END { print address }')
    scheme=${listening%%://*}
    port=${listening##*:}
    host=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || hostname)
    printf '%s://%s:%s/' "$scheme" "$host" "$port"
}

log_size=0
if [[ -f "$log" ]]; then
    log_size=$(stat -f %z "$log")
fi
launchctl bootstrap "$domain" "$plist"
launchctl kickstart "$job"

for ((attempt=0; attempt<20; attempt++)); do
    # launchd can briefly report a process that is about to exit on a bind error.
    if [[ -f "$log" ]] &&
        tail -c "+$((log_size + 1))" "$log" |
        awk '/signaling listening on https?:\/\// { ready=1 } END { exit !ready }' &&
        launchctl print "$job" 2>/dev/null |
        awk '$1 == "state" && $3 == "running" { running=1 } END { exit !running }'; then
        printf 'Running %s. Log: %s\n' "$label" "$log"
        if [[ -z $data ]]; then
            printf 'MAC_DESKTOP_DATA_DIR is empty: accounts and device credentials are lost when the Go service restarts.\n'
        else
            printf 'Accounts and device data: %s\n' "$data"
        fi
        # The Go service saves the admin only once the initial password is changed (ADR 0005).
        if [[ -z $data ]] || ! grep -qs '"admin"' "$data/accounts.json"; then
            printf 'Admin console: %s\nSign in as admin with the initial password 123qwe and change it, then create the users.\n' \
                "$(admin_console_address)"
        fi
        exit
    fi
    sleep 0.5
done
fail "Go service did not start. See $log."
