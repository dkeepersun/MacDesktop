#!/usr/bin/env bash
set -eu

repo_root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
started_at=$SECONDS
exit_status=0
summary="Verification summary"
verify_remaining_steps=no

mode=""
window_tests=no
for arg in "$@"; do
    case "$arg" in
        --signed | --release-ci)
            if [[ -n "$mode" ]]; then mode=invalid; else mode="$arg"; fi ;;
        --window-tests) window_tests=yes ;;
        *) mode=invalid ;;
    esac
done
if [[ "$mode" == invalid ]]; then
    printf 'Usage: %s [--signed | --release-ci] [--window-tests]\n' "$0" >&2
    exit 2
fi

# Tests that open windows on screen, fill it or launch another app interrupt whoever
# is using this Mac (DKS-526). They run only with --window-tests, never by default or in CI.
if [[ "$window_tests" == yes ]]; then
    export MAC_DESKTOP_WINDOW_TESTS=1
else
    unset MAC_DESKTOP_WINDOW_TESTS
fi

run_step() {
    local name="$1"
    local result="SKIP"
    shift
    if (( exit_status == 0 )) || [[ "$verify_remaining_steps" == yes ]]; then
        printf '\n==> %s\n' "$name"
        if "$@"; then
            result="PASS"
        else
            local failure=$?
            if (( exit_status == 0 )); then
                exit_status=$failure
            fi
            result="FAIL"
            printf 'Failed: %s (exit %s)\n' "$name" "$failure" >&2
        fi
    fi
    summary+=" | $name=$result"
}

test_package() (
    cd "$repo_root" &&
        shellcheck scripts/package.sh scripts/release.sh scripts/build-server-package.sh \
            scripts/{install,uninstall}-macos-server.sh packaging/pkg/{preinstall,postinstall} \
            scripts/prepare-embedded-sparkle.sh scripts/setup-update-signing.sh &&
        bash scripts/package.sh --dry-run >/dev/null &&
        python3 scripts/test_package.py &&
        python3 scripts/test_release.py &&
        python3 scripts/test_update_signing.py &&
        python3 scripts/test_macos_server_install.py
)

test_release_ci() (
    set -e
    work=$(mktemp -d "$repo_root/.build/release-check.XXXXXXXX") || exit
    trap 'rm -rf "$work"' EXIT
    "$repo_root/scripts/release.sh" --ci "$work" &&
        cd "$repo_root" &&
        python3 scripts/check_release.py "$work"
)

test_go() (
    cd "$repo_root/server" &&
        GOPATH="$repo_root/.cache/go" GOCACHE="$repo_root/.cache/go-build" \
        GOMODCACHE="$repo_root/.cache/go-mod" go test ./...
)

test_deploy() (
    cd "$repo_root" &&
        shellcheck deploy/install.sh deploy/uninstall.sh deploy/publish-certificate.sh deploy/fetch-dependencies.sh \
            deploy/trim-turn-log.sh scripts/build-deploy-bundle.sh scripts/deploy-ec2.sh &&
        bash deploy/install.sh --dry-run &&
        bash deploy/publish-certificate.sh --dry-run &&
        bash deploy/trim-turn-log.sh --dry-run &&
        python3 scripts/test_deploy.py
)

test_swift() (
    args=(--cache-path "$repo_root/.cache/swiftpm"
          --config-path "$repo_root/.cache/swiftpm-config"
          --security-path "$repo_root/.cache/swiftpm-security")
    # Seatbelt rejects SwiftPM's attempt to start a second sandbox.
    if [[ "${CODEX_SANDBOX:-}" == seatbelt ]]; then
        args+=(--disable-sandbox)
    fi

    cd "$repo_root" &&
        shellcheck scripts/swift-test.sh &&
        python3 scripts/test_swift_test.py &&
        cd macOS/RemoteDesktopKit &&
        SWIFTPM_MODULECACHE_OVERRIDE="$repo_root/.cache/swiftpm-module-cache" \
        "$repo_root/scripts/swift-test.sh" "${args[@]}"
)

# The icon renderer is a pinned download kept in a cache (scripts/cached_download.py); the tests check
# with a fake curl that a cached copy needs no network and that failed downloads are retried (DKS-563).
test_app_icons() (
    cd "$repo_root" &&
        python3 scripts/generate_app_icons.py --check &&
        python3 scripts/test_cached_download.py
)

build_app() (
    set -o pipefail
    configuration="$2"
    signing_allowed="$3"
    derived_data="$repo_root/.build/DerivedData"
    args=(-project RemoteDesktop.xcodeproj
          -scheme "$1"
          -configuration "$configuration"
          -destination "platform=macOS,arch=$(uname -m)"
          -derivedDataPath "$derived_data"
          -clonedSourcePackagesDirPath "$repo_root/.build/SourcePackages"
          -packageCachePath "$repo_root/.cache/xcode-packages")
    if [[ "${CODEX_SANDBOX:-}" == seatbelt ]]; then
        # The outer sandbox also rejects the Swift compiler plugin sandbox.
        args+=(-IDEPackageSupportDisableManifestSandbox=1
              'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox')
    fi

    # Xcode's manifest loader uses the Core Foundation home directory for its cache.
    xcode_home="$repo_root/.cache/xcode-home"
    mkdir -p "$xcode_home" &&
        cd "$repo_root/macOS" &&
        CFFIXED_USER_HOME="$xcode_home" SWIFTPM_MODULECACHE_OVERRIDE="$repo_root/.cache/xcode-swiftpm-module-cache" \
        xcodebuild "${args[@]}" "CODE_SIGNING_ALLOWED=$signing_allowed" build || exit $?

    app="$derived_data/Build/Products/$configuration/MacDesktop $1.app"
    python3 "$repo_root/scripts/check_app_bundle.py" "$app"
)

run_step "Land watcher tests" python3 "$repo_root/scripts/test_land_watch.py"
run_step "Deployment checks" test_deploy
run_step "Packaging checks" test_package
run_step "Go tests" test_go
run_step "Swift Package tests" test_swift
run_step "App icon sources" test_app_icons
run_step "Host build (Debug)" build_app Host Debug NO
run_step "Controller build (Debug)" build_app Controller Debug NO
run_step "Host build (Release)" build_app Host Release NO
run_step "Controller build (Release)" build_app Controller Release NO

if [[ "$mode" == --signed ]]; then
    if (( exit_status == 0 )); then
        verify_remaining_steps=yes
    fi
    run_step "Host signed build" build_app Host Debug YES
    run_step "Controller signed build" build_app Controller Debug YES
fi

if [[ "$mode" == --release-ci ]]; then
    run_step "Release artifacts" test_release_ci
fi

printf '%s | total=%ss\n' "$summary" "$((SECONDS - started_at))"
exit "$exit_status"
