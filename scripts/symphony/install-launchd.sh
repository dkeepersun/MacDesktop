#!/usr/bin/env bash
# Install (or reinstall) the two Symphony launchd agents for this repo:
#   - implementer: WORKFLOW.md        (Todo, In Progress, Merging, Rework), status page http://127.0.0.1:4040
#   - reviewer:    WORKFLOW-review.md (AI Review),                         status page http://127.0.0.1:4041
# They start at login, restart if they exit, and write logs under ~/Library/Logs/mac_desktop-symphony.
#
# Usage: scripts/symphony/install-launchd.sh [--uninstall]
set -euo pipefail

repo_root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
agents_dir="$HOME/Library/LaunchAgents"
logs_root="$HOME/Library/Logs/mac_desktop-symphony"
domain="gui/$(id -u)"

instances=(
    "implementer|WORKFLOW.md|4040"
    "reviewer|WORKFLOW-review.md|4041"
)

label_for() { printf 'local.mac-desktop.symphony.%s' "$1"; }

unload() {
    local label="$1" plist="$agents_dir/$1.plist"
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
}

if [[ "${1:-}" == "--uninstall" ]]; then
    for entry in "${instances[@]}"; do
        IFS='|' read -r name _ _ <<<"$entry"
        unload "$(label_for "$name")"
        echo "removed $(label_for "$name")"
    done
    exit 0
fi

if ! security find-generic-password -s mac_desktop-symphony-linear-api-key >/dev/null 2>&1; then
    echo "Store the Linear API key in the keychain first:" >&2
    echo "  security add-generic-password -a \"\$USER\" -s mac_desktop-symphony-linear-api-key -w" >&2
    exit 78
fi

mkdir -p "$agents_dir" "$logs_root"
for entry in "${instances[@]}"; do
    IFS='|' read -r name workflow port <<<"$entry"
    label="$(label_for "$name")"
    plist="$agents_dir/$label.plist"
    unload "$label"
    cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$repo_root/scripts/symphony/run.sh</string>
        <string>$repo_root/$workflow</string>
        <string>$logs_root/$name</string>
        <string>$port</string>
    </array>
    <key>WorkingDirectory</key><string>$repo_root</string>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>60</integer>
    <key>ProcessType</key><string>Background</string>
    <!-- The terminal dashboard is meaningless without a TTY; use the status page instead. -->
    <key>StandardOutPath</key><string>/dev/null</string>
    <key>StandardErrorPath</key><string>$logs_root/$name.stderr.log</string>
</dict>
</plist>
PLIST
    plutil -lint "$plist" >/dev/null
    launchctl bootstrap "$domain" "$plist"
    echo "installed $label -> http://127.0.0.1:$port (logs: $logs_root/$name)"
done
