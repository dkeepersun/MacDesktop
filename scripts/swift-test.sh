#!/usr/bin/env bash
# Run the Swift Package tests in the current directory one test target at a time.
# Every argument is passed to each swift command (cache paths, --disable-sandbox).
#
# A test process that exits with status 0 before its suite finishes leaves
# `swift test` with status 0. Running each target on its own lets the check name
# the target whose log does not show the end of every run it started.
set -uo pipefail

check="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/check_swift_test_run.py"

swift build --build-tests "$@" || exit
targets=$(swift package "$@" describe --type json | python3 "$check" targets) || exit
if [[ -z $targets ]]; then
    printf 'No Swift test targets found.\n' >&2
    exit 1
fi

mkdir -p .build
logs=$(mktemp -d .build/swift-test-logs.XXXXXXXX) || exit
trap 'rm -rf "$logs"' EXIT
status=0
failed=()
for target in $targets; do
    printf '\n--- %s\n' "$target"
    swift test --skip-build "$@" --filter "^$target\\." 2>&1 | tee "$logs/$target.log"
    result=${PIPESTATUS[0]}
    if ! python3 "$check" check "$target" "$logs/$target.log" && (( result == 0 )); then
        result=1
    fi
    if (( result != 0 )); then
        status=$result
        failed+=("$target")
    fi
done
if (( status != 0 )); then
    printf 'Swift test targets that failed or exited early: %s\n' "${failed[*]}" >&2
fi
exit "$status"
