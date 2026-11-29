#!/usr/bin/env bash
# Build, sign, notarize and package the 主机 (Host) and 控制端 (Controller) apps as DMGs.
# See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
schemes=(Host Controller)
notary_profile="${NOTARY_PROFILE:-mac-desktop-notary}"

fail() {
    printf 'package: %s\n' "$*" >&2
    exit 1
}

step() {
    printf '\n==> %s\n' "$*"
}

mode=release
case "$#:${1:-}" in
    0:) ;;
    1:--development) mode=development ;;
    1:--dry-run)
        cat <<'EOF'
Check for a Developer ID Application certificate of the project's team and the notarytool keychain profile.
Archive Host and Controller in the Release configuration and export them with Developer ID signing.
Verify each app: strict signature, the project's team, Hardened Runtime, and a re-signed WebRTC.framework.
Put each app in a DMG with an Applications link, sign the DMG, notarize it and staple the ticket.
Check both DMGs and the apps inside them with Gatekeeper.
Write dist/<version>/MacDesktop-{Host,Controller}-<version>.dmg and SHA256SUMS.
With --development: export with Apple Development signing, skip notarization, write dist/<version>-dev/.
EOF
        exit 0
        ;;
    *)
        printf 'Usage: %s [--dry-run | --development]\n' "$0" >&2
        exit 2
        ;;
esac

[[ "${CODEX_SANDBOX:-}" != seatbelt ]] ||
    fail 'codesign hangs inside the Codex sandbox; run this outside it'

project_args=(-project "$repo_root/macOS/RemoteDesktop.xcodeproj"
              -clonedSourcePackagesDirPath "$repo_root/.build/SourcePackages"
              -packageCachePath "$repo_root/.cache/xcode-packages")

step 'Read signing team'
team=$(xcodebuild "${project_args[@]}" -scheme Host -configuration Release -showBuildSettings 2>/dev/null |
    awk '$1 == "DEVELOPMENT_TEAM" && $2 == "=" && !found++ { print $3 }')
[[ -n $team ]] || fail 'DEVELOPMENT_TEAM is not set in the Release configuration'
printf 'Team %s\n' "$team"

identity=
if [[ $mode == release ]]; then
    step 'Check Developer ID certificate and notary credentials'
    identity=$(security find-identity -v -p codesigning |
        awk -v team="($team)\"" '/"Developer ID Application: / && index($0, team) && !found++ { print $2 }')
    [[ -n $identity ]] ||
        fail "no \"Developer ID Application\" certificate for team $team in the keychain." \
             'Create one in Xcode > Settings > Accounts > Manage Certificates (needs the Account Holder or Admin role), then rerun.'
    xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1 ||
        fail "notary credentials \"$notary_profile\" are missing or invalid. Store them once with:" \
             "xcrun notarytool store-credentials $notary_profile --apple-id <Apple ID> --team-id $team" \
             '(it asks for an app-specific password created at account.apple.com)'
    method=developer-id
    suffix=
else
    method=debugging
    suffix=-dev
fi

work="$repo_root/.build/package"
rm -rf "$work"
mkdir -p "$work"
cat >"$work/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>$method</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$team</string>
</dict>
</plist>
EOF

plist_value() {
    plutil -extract "$2" raw -o - "$1/Contents/Info.plist"
}

check_app() {
    local app=$1 details framework
    codesign --verify --deep --strict --verbose=2 "$app" || fail "$app failed signature verification"
    details=$(codesign --display --verbose=4 "$app" 2>&1)
    grep -qx "TeamIdentifier=$team" <<<"$details" || fail "$app is not signed by team $team"
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$details" ||
        fail "$app is missing the Hardened Runtime"
    if [[ $mode == release ]]; then
        grep -q '^Authority=Developer ID Application: ' <<<"$details" ||
            fail "$app is not signed with a Developer ID Application certificate"
    fi
    framework="$app/Contents/Frameworks/WebRTC.framework"
    [[ -d $framework ]] || fail "missing embedded framework $framework"
    # Capture first: grep -q closing the pipe early would fail the pipeline under pipefail.
    details=$(codesign --display --verbose=4 "$framework" 2>&1)
    grep -qx "TeamIdentifier=$team" <<<"$details" || fail "$framework is not re-signed by team $team"
}

version=
for scheme in "${schemes[@]}"; do
    step "Archive $scheme"
    xcodebuild "${project_args[@]}" -scheme "$scheme" -configuration Release \
        -destination generic/platform=macOS \
        -derivedDataPath "$repo_root/.build/ReleaseDerivedData" \
        -archivePath "$work/$scheme.xcarchive" -quiet archive

    step "Export $scheme ($method)"
    xcodebuild -exportArchive -archivePath "$work/$scheme.xcarchive" \
        -exportPath "$work/$scheme-export" -exportOptionsPlist "$work/ExportOptions.plist" \
        -allowProvisioningUpdates -quiet

    app="$work/$scheme-export/MacDesktop $scheme.app"
    [[ -d $app ]] || fail "export did not produce $app"
    check_app "$app"

    app_version=$(plist_value "$app" CFBundleShortVersionString)
    if [[ -z $version ]]; then
        version=$app_version
    elif [[ $app_version != "$version" ]]; then
        fail "$scheme version $app_version differs from Host version $version"
    fi
    printf '%s %s (%s) signed and verified\n' "$scheme" "$app_version" "$(plist_value "$app" CFBundleVersion)"
done

out="$repo_root/dist/$version$suffix"
if [[ $mode == release ]]; then
    for scheme in "${schemes[@]}"; do
        dmg_name="MacDesktop-$scheme-$version.dmg"
        [[ ! -e $out/$dmg_name ]] ||
            fail "$out/$dmg_name already exists. Raise MARKETING_VERSION in the Xcode project for a new release."
    done
fi

notarize() {
    local dmg=$1 result="$work/notary.json" id status
    xcrun notarytool submit "$dmg" --keychain-profile "$notary_profile" --wait --output-format json \
        >"$result" || true
    id=$(plutil -extract id raw -o - "$result" 2>/dev/null || true)
    status=$(plutil -extract status raw -o - "$result" 2>/dev/null || true)
    if [[ $status != Accepted ]]; then
        cat "$result" >&2
        if [[ -n $id ]]; then
            xcrun notarytool log "$id" --keychain-profile "$notary_profile" >&2 || true
        fi
        fail "notarization of $(basename "$dmg") ended with status ${status:-unknown}"
    fi
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
}

assess() {
    local dmg=$1 app_name=$2 mount assessment
    assessment=$(spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg" 2>&1) ||
        fail "Gatekeeper rejected $(basename "$dmg"): $assessment"
    grep -q 'source=Notarized Developer ID' <<<"$assessment" ||
        fail "Gatekeeper does not see $(basename "$dmg") as notarized: $assessment"

    mount=$(hdiutil attach -nobrowse -readonly -noautoopen "$dmg" | awk -F'\t' '$NF ~ /^\// { print $NF }' | tail -n 1)
    [[ -n $mount ]] || fail "could not mount $(basename "$dmg")"
    assessment=$(spctl --assess --type execute --verbose=2 "$mount/$app_name" 2>&1) || {
        hdiutil detach -quiet "$mount" || true
        fail "Gatekeeper rejected $app_name inside $(basename "$dmg"): $assessment"
    }
    hdiutil detach -quiet "$mount"
    grep -q 'source=Notarized Developer ID' <<<"$assessment" ||
        fail "Gatekeeper does not see $app_name as notarized: $assessment"
}

mkdir -p "$work/dmg"
for scheme in "${schemes[@]}"; do
    app="$work/$scheme-export/MacDesktop $scheme.app"
    dmg="$work/dmg/MacDesktop-$scheme-$version$suffix.dmg"
    staging="$work/$scheme-staging"

    step "Create $(basename "$dmg")"
    mkdir -p "$staging"
    ditto "$app" "$staging/MacDesktop $scheme.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -quiet -volname "$(plist_value "$app" CFBundleDisplayName)" -srcfolder "$staging" \
        -fs HFS+ -format UDZO -ov "$dmg"

    if [[ $mode == release ]]; then
        step "Sign, notarize and staple $(basename "$dmg")"
        codesign --sign "$identity" --timestamp "$dmg"
        notarize "$dmg"
        assess "$dmg" "MacDesktop $scheme.app"
    fi
done

mkdir -p "$out"
for scheme in "${schemes[@]}"; do
    mv -f "$work/dmg/MacDesktop-$scheme-$version$suffix.dmg" "$out/"
done
(
    cd "$out"
    shasum -a 256 MacDesktop-*.dmg >SHA256SUMS
)

step 'Done'
for scheme in "${schemes[@]}"; do
    printf '%s\n' "$out/MacDesktop-$scheme-$version$suffix.dmg"
done
printf '%s\n' "$out/SHA256SUMS"
if [[ $mode == development ]]; then
    printf 'Development build: signed with Apple Development and not notarized. Gatekeeper blocks it once downloaded to another Mac.\n'
fi
