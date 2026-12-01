#!/usr/bin/env bash
# Bound coturn's log file without the Go service (DKS-514). mac-desktop-turn-log.timer runs this every
# minute as mac-desktop-turn. The Go service reads /var/log/mac-desktop-turn/turn.log for the admin
# console's relay traffic and empties it itself; this empties it when nobody reads it, because the Go
# service is not running, or when it grew past 128 MiB all the same. coturn appends to it (simple-log),
# so it writes on at the start of the emptied file. What it holds is lost, uncounted.
set -euo pipefail

log=/var/log/mac-desktop-turn/turn.log
limit_kib=$((128 * 1024))

if [[ ${1:-} == --dry-run ]]; then
    printf 'Empty %s when mac-desktop.service is not running or the file is larger than %d KiB.\n' "$log" "$limit_kib"
    exit 0
fi
[[ -f $log && ! -L $log ]] || exit 0
if ! systemctl is-active --quiet mac-desktop.service; then
    : > "$log"
elif [[ -n $(find "$log" -maxdepth 0 -size +"${limit_kib}k") ]]; then
    : > "$log"
fi
