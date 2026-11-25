#!/usr/bin/env bash
# Run one Symphony instance for this repo. Used by the launchd agents that
# scripts/symphony/install-launchd.sh installs; also fine to run by hand.
#
# Usage: scripts/symphony/run.sh <workflow-file> <logs-dir> <port>
#
# The Linear API key is read from the login keychain (service name below), so it
# never lives in a file or in the launchd plist. Store it once with:
#   security add-generic-password -a "$USER" -s mac_desktop-symphony-linear-api-key -w
set -euo pipefail

if (( $# != 3 )); then
    echo "usage: $0 <workflow-file> <logs-dir> <port>" >&2
    exit 64
fi

repo_root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
workflow="$1"
logs_dir="$2"
port="$3"
keychain_service="mac_desktop-symphony-linear-api-key"

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

if ! LINEAR_API_KEY="$(security find-generic-password -s "$keychain_service" -w 2>/dev/null)"; then
    echo "No Linear API key in the keychain under service '$keychain_service'." >&2
    echo "Store it with: security add-generic-password -a \"\$USER\" -s $keychain_service -w" >&2
    exit 78
fi
export LINEAR_API_KEY

mkdir -p "$logs_dir"
cd "$repo_root"
exec symphony \
    --i-understand-that-this-will-be-running-without-the-usual-guardrails \
    --logs-root "$logs_dir" \
    --port "$port" \
    "$workflow"
