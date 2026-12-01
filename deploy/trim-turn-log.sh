#!/usr/bin/env bash
# Bound coturn's log file without the Go service (DKS-514). mac-desktop-turn-log.timer runs this every
# minute as mac-desktop-turn. The Go service reads /var/log/mac-desktop-turn/turn.log for the admin
# console's relay traffic and empties it itself; this empties it when nobody reads it, because the Go
# service is not running, or when it grew past 128 MiB all the same. coturn appends to it (simple-log),
# so it writes on at the start of the emptied file. What it holds is lost, uncounted.
#
# Whether the Go service runs comes from the exit status of `systemctl is-active`, whose meanings are
# fixed (systemctl(1), EXIT STATUS, and verb_is_active in systemd's src/systemctl/systemctl-is-active.c,
# the same in systemd 252 of Amazon Linux 2023):
#   0  the unit is active (or reloading): the Go service runs.
#   3  the unit is not active, LSB's "program is not running": inactive, failed, activating while it
#      waits to restart, deactivating. An unknown unit reads as inactive, so it is 3 too.
#   1  and anything else: systemctl could not tell, such as the system bus refusing it from this
#      sandbox (ProtectSystem=strict, User=mac-desktop-turn): systemctl returns EXIT_FAILURE for any
#      error. 127 is a missing systemctl. (DKS-583)
# Only 3 empties the file. When systemctl could not tell, the Go service may well be running and
# reading the file, so only the 128 MiB limit applies, and the failure goes to the journal.
set -euo pipefail

log=/var/log/mac-desktop-turn/turn.log
limit_kib=$((128 * 1024))

if [[ ${1:-} == --dry-run ]]; then
    printf 'Empty %s when mac-desktop.service is not running or the file is larger than %d KiB.\n' "$log" "$limit_kib"
    printf 'When systemctl cannot tell whether mac-desktop.service is running, empty it only past %d KiB.\n' "$limit_kib"
    exit 0
fi
[[ -f $log && ! -L $log ]] || exit 0
status=0
systemctl is-active --quiet mac-desktop.service || status=$?
case $status in
    0) go_reads=yes ;;
    3) go_reads=no ;;
    *)
        go_reads=unknown
        printf 'trim-turn-log: systemctl is-active mac-desktop.service failed (exit status %d); emptying %s only past %d KiB\n' \
            "$status" "$log" "$limit_kib" >&2
        ;;
esac
if [[ $go_reads == no ]]; then
    : > "$log"
elif [[ -n $(find "$log" -maxdepth 0 -size +"${limit_kib}k") ]]; then
    : > "$log"
fi
