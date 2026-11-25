#!/usr/bin/env bash
set -eu

repo_root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
started_at=$SECONDS
exit_status=0
summary="Verification summary"

run_step() {
    local name="$1"
    local result="SKIP"
    shift
    if (( exit_status == 0 )); then
        printf '\n==> %s\n' "$name"
        if "$@"; then
            result="PASS"
        else
            exit_status=$?
            result="FAIL"
            printf 'Failed: %s (exit %s)\n' "$name" "$exit_status" >&2
        fi
    fi
    summary+=" | $name=$result"
}

test_go() (
    cd "$repo_root/server" &&
        GOPATH="$repo_root/.cache/go" GOCACHE="$repo_root/.cache/go-build" \
        GOMODCACHE="$repo_root/.cache/go-mod" go test ./...
)

test_swift() (
    args=(--cache-path "$repo_root/.cache/swiftpm"
          --config-path "$repo_root/.cache/swiftpm-config"
          --security-path "$repo_root/.cache/swiftpm-security")
    # Seatbelt rejects SwiftPM's attempt to start a second sandbox.
    if [[ "${CODEX_SANDBOX:-}" == seatbelt ]]; then
        args+=(--disable-sandbox)
    fi

    cd "$repo_root/macOS/RemoteDesktopKit" &&
        swift test "${args[@]}"
)

build_app() (
    args=(-project RemoteDesktop.xcodeproj
          -scheme "$1"
          -destination "platform=macOS,arch=$(uname -m)"
          -derivedDataPath "$repo_root/.build/DerivedData"
          -clonedSourcePackagesDirPath "$repo_root/.build/SourcePackages"
          -packageCachePath "$repo_root/.cache/xcode-packages")
    if [[ "${CODEX_SANDBOX:-}" == seatbelt ]]; then
        args+=(-IDEPackageSupportDisableManifestSandbox=1)
    fi

    # Xcode's manifest loader uses the Core Foundation home directory for its cache.
    xcode_home="$repo_root/.cache/xcode-home"
    mkdir -p "$xcode_home" &&
        cd "$repo_root/macOS" &&
        CFFIXED_USER_HOME="$xcode_home" xcodebuild "${args[@]}" CODE_SIGNING_ALLOWED=NO build
)

run_step "Go tests" test_go
run_step "Swift Package tests" test_swift
run_step "Host build" build_app Host
run_step "Controller build" build_app Controller

printf '%s | total=%ss\n' "$summary" "$((SECONDS - started_at))"
exit "$exit_status"
