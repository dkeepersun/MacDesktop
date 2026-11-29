#!/usr/bin/env bash
# Install or upgrade the optional Go service for the current macOS login.
set -euo pipefail

label=com.dkeepersun.macdesktop.server
script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
support="$HOME/Library/Application Support/mac-desktop-server"
binary="$support/mac-desktop-server"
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
    0:|1:*) source_binary="${1:-$script_dir/mac-desktop-server}"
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
fi

if [[ $was_loaded == yes ]]; then
    phase=stopping
    launchctl bootout "$job"
fi
phase=replacing
if [[ $uninstall == yes ]]; then
    rm -f "$plist" "$binary"
    printf 'Removed %s. Logs and Go service data are retained.\n' "$label"
    exit
fi

mv -f "$work/new-binary" "$binary"
mv -f "$new_plist" "$plist"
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
        exit
    fi
    sleep 0.5
done
fail "Go service did not start. See $log."
