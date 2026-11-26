#!/usr/bin/env bash
# Store the Linear personal API key that is currently on the clipboard in the
# login keychain, where scripts/symphony/run.sh reads it. Never prints the key.
#
# Usage: copy the key in Linear (Settings > Security & access > Personal API keys),
# then run: scripts/symphony/store-linear-key.sh
set -euo pipefail

service="mac_desktop-symphony-linear-api-key"
key="$(pbpaste)"

if [[ "$key" != lin_api_* ]]; then
    echo "The clipboard does not hold a Linear API key (it should start with lin_api_). Nothing stored." >&2
    exit 1
fi

security add-generic-password -U -a "$USER" -s "$service" -w "$key"

status="$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: $key" -H "Content-Type: application/json" \
    --data '{"query":"{ viewer { id } }"}' https://api.linear.app/graphql)"
unset key

if [[ "$status" == 200 ]]; then
    echo "Stored in the keychain; Linear accepted the key (HTTP 200)."
else
    echo "Stored in the keychain, but Linear rejected the key (HTTP $status). Create a new key and run this again." >&2
    exit 1
fi
