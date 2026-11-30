#!/usr/bin/env bash
# Build the release artifacts: a DMG and a .pkg for each app, the Go service packages for
# macOS, linux-amd64 and linux-arm64, and SHA256SUMS. See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
notary_profile="${NOTARY_PROFILE:-mac-desktop-notary}"

fail() {
    printf 'release: %s\n' "$*" >&2
    exit 1
}

out_root="$repo_root/dist/releases"
ci=no
case "$#:${1:-}" in
    0:) ;;
    2:--ci) ci=yes; out_root="$2" ;;
    *)
        printf 'Usage: %s [--ci output-directory]\n' "$0" >&2
        exit 2
        ;;
esac
[[ "${CODEX_SANDBOX:-}" != seatbelt ]] ||
    fail "Xcode signing is unavailable inside the Codex sandbox"

unsigned_notice='the .pkg files are not signed and nothing is notarized'
signing=()
package_options=()
if [[ $ci == yes ]]; then
    # CI has no certificates: sign the apps ad hoc and never touch the keychain.
    signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
    printf 'release: --ci signs the apps ad hoc; %s\n' "$unsigned_notice"
else
    team=$(xcodebuild -project "$repo_root/macOS/RemoteDesktop.xcodeproj" -scheme Host -configuration Release \
        -showBuildSettings 2>/dev/null | awk '$1 == "DEVELOPMENT_TEAM" && $2 == "=" && !found++ { print $3 }')
    [[ -n $team ]] || fail 'DEVELOPMENT_TEAM is not set in the Release configuration'
    identities=$(security find-identity -v -p basic)
    identity() {
        awk -F'"' -v kind="$1: " -v team="($team)" \
            'index($2, kind) == 1 && substr($2, length($2) - length(team) + 1) == team && !found++ { print $2 }' \
            <<<"$identities"
    }
    installer_identity=$(identity 'Developer ID Installer')
    if [[ -n $installer_identity ]]; then
        application_identity=$(identity 'Developer ID Application')
        [[ -n $application_identity ]] ||
            fail "no \"Developer ID Application\" certificate for team $team in the keychain." \
                 'Notarization needs the apps signed with it. Create one in Xcode > Settings > Accounts >' \
                 'Manage Certificates (needs the Account Holder or Admin role), then rerun.'
        xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1 ||
            fail "notary credentials \"$notary_profile\" are missing or invalid. Store them once with:" \
                 "xcrun notarytool store-credentials $notary_profile --apple-id <Apple ID> --team-id $team" \
                 '(it asks for an app-specific password created at account.apple.com)'
        printf 'release: signing with %s and %s, notarizing with keychain profile %s\n' \
            "$application_identity" "$installer_identity" "$notary_profile"
        signing=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$application_identity" "DEVELOPMENT_TEAM=$team"
                 OTHER_CODE_SIGN_FLAGS=--timestamp)
        package_options=(--developer-id "$application_identity" "$installer_identity")
    else
        printf 'release: no Developer ID Installer certificate for team %s: %s\n' "$team" "$unsigned_notice"
    fi
fi

build=$(date -u +%Y%m%d%H%M)
revision=$(git -C "$repo_root" rev-parse --short HEAD)
mkdir -p "$repo_root/.build" "$repo_root/.cache/xcode-home" "$out_root"
work=$(mktemp -d "$repo_root/.build/release.XXXXXXXX")
artifacts="$work/artifacts"
mkdir "$artifacts"
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

version=
for app in Host Controller; do
    # The scheme keeps the target name; the built product carries the installed app name.
    product="MacDesktop $app.app"
    printf '\n==> %s Release build (%s)\n' "$app" "$build"
    CFFIXED_USER_HOME="$repo_root/.cache/xcode-home" \
        SWIFTPM_MODULECACHE_OVERRIDE="$repo_root/.cache/xcode-swiftpm-module-cache" \
        xcodebuild -project "$repo_root/macOS/RemoteDesktop.xcodeproj" -scheme "$app" \
        -configuration Release -destination generic/platform=macOS \
        -clonedSourcePackagesDirPath "$repo_root/.build/SourcePackages" \
        -packageCachePath "$repo_root/.cache/xcode-packages" \
        -derivedDataPath "$work/DerivedData" \
        "CURRENT_PROJECT_VERSION=$build" "MAC_DESKTOP_SOURCE_REVISION=$revision" \
        ${signing[@]+"${signing[@]}"} -quiet build

    bundle="$work/DerivedData/Build/Products/Release/$product"
    plist="$bundle/Contents/Info.plist"
    app_version=$(plutil -extract CFBundleShortVersionString raw -o - "$plist")
    app_build=$(plutil -extract CFBundleVersion raw -o - "$plist")
    app_revision=$(plutil -extract MacDesktopSourceRevision raw -o - "$plist")
    [[ $app_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid $app version: $app_version"
    [[ $app_build == "$build" ]] || fail "$app build number $app_build differs from $build"
    [[ $app_revision == "$revision" ]] || fail "$app Git revision $app_revision differs from $revision"
    if [[ -z $version ]]; then
        version=$app_version
        [[ ! -e $out_root/$version ]] || fail "release already exists: $out_root/$version"
    fi
    [[ $app_version == "$version" ]] || fail "$app version $app_version differs from Host version $version"

    # The DMG and the .pkg carry this same signed bundle.
    "$repo_root/scripts/package.sh" ${package_options[@]+"${package_options[@]}"} "$bundle" "$artifacts"
done

printf '\n==> Go service packages\n'
"$repo_root/scripts/build-server-package.sh" "$version" "$build" "$artifacts" \
    macos-universal linux-amd64 linux-arm64 >/dev/null
(
    cd "$artifacts"
    shasum -a 256 MacDesktop-* >SHA256SUMS
)

# Rename the completed directory so a failed build never publishes a partial release.
python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$artifacts" "$out_root/$version"
printf '\nRelease %s (%s): %s\n' "$version" "$build" "$out_root/$version"
printf 'GitHub Release tag: v%s-%s\n' "$version" "$build"
