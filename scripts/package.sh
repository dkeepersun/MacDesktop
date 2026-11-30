#!/usr/bin/env bash
# Package one built 主机 (Host) or 控制端 (Controller) app as MacDesktop-<app>-<version>.dmg and .pkg.
# scripts/release.sh calls this for both apps. See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
notary_profile="${NOTARY_PROFILE:-mac-desktop-notary}"

fail() {
    printf 'package: %s\n' "$*" >&2
    exit 1
}

usage='Usage: scripts/package.sh --dry-run
       scripts/package.sh [--developer-id APPLICATION_IDENTITY INSTALLER_IDENTITY] APP OUTPUT_DIRECTORY'

application_identity=
installer_identity=
case "${1:-}" in
    --dry-run)
        [[ $# == 1 ]] || fail "$usage"
        cat <<'EOF'
Check that the app's signature passes codesign --verify --deep --strict.
Write MacDesktop-<app>-<version>.dmg: the app, an Applications link and the app's own background
(packaging/dmg/background-<app>.png), laid out by scripts/dmg_layout.py.
Write MacDesktop-<app>-<version>.pkg with pkgbuild and productbuild: the same app, installed to
/Applications (not relocatable), a welcome page, the license, a preinstall script that stops while the
app is running, and a postinstall script that gives the app to the user logged in at the console.
Without --developer-id: leave the .pkg and the DMG unsigned (scripts/release.sh says so once).
With --developer-id: check the app's Developer ID signature, Hardened Runtime and the team that signed
WebRTC.framework, sign the DMG with codesign and the .pkg with productsign, notarize both with notarytool
(keychain profile $NOTARY_PROFILE, default mac-desktop-notary), staple the tickets and check both with
Gatekeeper.
EOF
        exit 0
        ;;
    --developer-id)
        [[ $# == 5 ]] || fail "$usage"
        application_identity=$2
        installer_identity=$3
        shift 3
        ;;
esac
[[ $# == 2 ]] || fail "$usage"
app=$1
output=$2

[[ "${CODEX_SANDBOX:-}" != seatbelt ]] ||
    fail 'codesign and hdiutil cannot run inside the Codex sandbox; run this outside it'

product=$(basename -- "$app")
[[ $product =~ ^MacDesktop\ (Host|Controller)\.app$ && -d $app ]] ||
    fail "expected a built MacDesktop Host.app or MacDesktop Controller.app, got $app"
scheme=${BASH_REMATCH[1]}
[[ -d $output ]] || fail "no output directory $output"

plist_value() {
    plutil -extract "$1" raw -o - "$app/Contents/Info.plist"
}
version=$(plist_value CFBundleShortVersionString)
volume=$(plist_value CFBundleDisplayName)
bundle_id=$(plist_value CFBundleIdentifier)
minimum_system=$(plist_value LSMinimumSystemVersion)
dmg_name="MacDesktop-$scheme-$version.dmg"
pkg_name="MacDesktop-$scheme-$version.pkg"
for name in "$dmg_name" "$pkg_name"; do
    [[ ! -e $output/$name ]] || fail "$output/$name already exists"
done

work=$(mktemp -d -t mac-desktop-package)
image_mount="$work/mount"
mkdir "$image_mount" "$work/dmg" "$work/pkg"

cleanup() {
    local image_device work_device
    # Inspect the live mount even when attach was interrupted before returning.
    image_device=$(stat -f %d "$image_mount") || return
    work_device=$(stat -f %d "$work") || return
    if [[ $image_device != "$work_device" ]]; then
        hdiutil detach -quiet "$image_mount" || hdiutil detach -quiet -force "$image_mount" || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

codesign --verify --deep --strict --verbose=2 "$app" || fail "$product failed signature verification"
if [[ -n $application_identity ]]; then
    # Notarization rejects anything but a Developer ID signature with the Hardened Runtime.
    team=${application_identity##*(}
    team=${team%)}
    details=$(codesign --display --verbose=4 "$app" 2>&1)
    grep -qx "TeamIdentifier=$team" <<<"$details" || fail "$product is not signed by team $team"
    grep -q '^Authority=Developer ID Application: ' <<<"$details" ||
        fail "$product is not signed with a Developer ID Application certificate"
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$details" ||
        fail "$product is missing the Hardened Runtime"
    # The Hardened Runtime loads only frameworks signed by the app's own team.
    framework="$app/Contents/Frameworks/WebRTC.framework"
    details=$(codesign --display --verbose=4 "$framework" 2>&1)
    grep -qx "TeamIdentifier=$team" <<<"$details" || fail "WebRTC.framework is not re-signed by team $team"
fi

printf '\n==> %s\n' "$dmg_name"
staging="$work/dmg-staging"
mkdir -p "$staging/.background"
ditto "$app" "$staging/$product"
ln -s /Applications "$staging/Applications"
cp "$repo_root/packaging/dmg/background-$scheme.png" "$staging/.background/background.png"
python3 "$repo_root/scripts/dmg_layout.py" "$staging" "$product" "$volume"
image="$work/image.dmg"
hdiutil makehybrid -quiet -hfs -hfs-volume-name "$volume" -hfs-openfolder "$staging" -o "$image" "$staging"
hdiutil attach -quiet -readwrite -nobrowse -noautoopen -mountpoint "$image_mount" "$image"
# makehybrid sets legacy Finder types on bundle resources. Strict signatures reject them.
xattr -rs -d com.apple.FinderInfo "$image_mount/$product"
codesign --verify --deep --strict --verbose=2 "$image_mount/$product"
hdiutil detach -quiet "$image_mount"
hdiutil convert "$image" -quiet -format UDZO -o "$work/dmg/$dmg_name"

printf '\n==> %s\n' "$pkg_name"
payload="$work/pkg-root"
mkdir "$payload" "$work/pkg-scripts" "$work/pkg-resources" "$work/components"
ditto "$app" "$payload/$product"
# Install into /Applications even when another copy of the app exists elsewhere, such as on a mounted DMG.
pkgbuild --analyze --root "$payload" "$work/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$work/components.plist"
for script in preinstall postinstall; do
    sed "s/@APP_NAME@/MacDesktop $scheme/g" "$repo_root/packaging/pkg/$script" >"$work/pkg-scripts/$script"
    chmod 755 "$work/pkg-scripts/$script"
done
pkgbuild --quiet --root "$payload" --component-plist "$work/components.plist" --identifier "$bundle_id.pkg" \
    --version "$version" --install-location /Applications --scripts "$work/pkg-scripts" \
    "$work/components/$scheme.pkg"

case $scheme in
    Host) role='主机装在被远程控制的 Mac 上。' ;;
    Controller) role='控制端装在你用来操作的 Mac 上。' ;;
esac
sed -e "s/@APP_NAME@/MacDesktop $scheme/g" -e "s/@APP_ROLE@/$role/g" "$repo_root/packaging/pkg/welcome.html" \
    >"$work/pkg-resources/welcome.html"
cp "$repo_root/LICENSE" "$work/pkg-resources/LICENSE.txt"
cat >"$work/distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>$volume</title>
    <welcome file="welcome.html" mime-type="text/html"/>
    <license file="LICENSE.txt" mime-type="text/plain"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="$minimum_system"/>
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="default">
            <line choice="$bundle_id.pkg"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="$bundle_id.pkg" visible="false">
        <pkg-ref id="$bundle_id.pkg"/>
    </choice>
    <pkg-ref id="$bundle_id.pkg" version="$version" onConclusion="none">$scheme.pkg</pkg-ref>
</installer-gui-script>
EOF
if [[ -n $installer_identity ]]; then
    mkdir "$work/unsigned"
    productbuild --quiet --distribution "$work/distribution.xml" --resources "$work/pkg-resources" \
        --package-path "$work/components" "$work/unsigned/$pkg_name"
    productsign --sign "$installer_identity" --timestamp "$work/unsigned/$pkg_name" "$work/pkg/$pkg_name"
else
    productbuild --quiet --distribution "$work/distribution.xml" --resources "$work/pkg-resources" \
        --package-path "$work/components" "$work/pkg/$pkg_name"
fi

notarize() {
    local file=$1 result="$work/notary.json" id status
    xcrun notarytool submit "$file" --keychain-profile "$notary_profile" --wait --output-format json \
        >"$result" || true
    id=$(plutil -extract id raw -o - "$result" 2>/dev/null || true)
    status=$(plutil -extract status raw -o - "$result" 2>/dev/null || true)
    if [[ $status != Accepted ]]; then
        cat "$result" >&2
        if [[ -n $id ]]; then
            xcrun notarytool log "$id" --keychain-profile "$notary_profile" >&2 || true
        fi
        fail "notarization of $(basename "$file") ended with status ${status:-unknown}"
    fi
    xcrun stapler staple "$file"
    xcrun stapler validate "$file"
}

assess() {
    local file=$1 assessment
    shift
    assessment=$(spctl --assess "$@" --verbose=2 "$file" 2>&1) ||
        fail "Gatekeeper rejected $(basename "$file"): $assessment"
    grep -q 'source=Notarized Developer ID' <<<"$assessment" ||
        fail "Gatekeeper does not see $(basename "$file") as notarized: $assessment"
}

if [[ -n $application_identity ]]; then
    printf '\n==> Sign, notarize and staple %s\n' "$dmg_name"
    codesign --sign "$application_identity" --timestamp "$work/dmg/$dmg_name"
    notarize "$work/dmg/$dmg_name"
    assess "$work/dmg/$dmg_name" --type open --context context:primary-signature
    printf '\n==> Notarize and staple %s\n' "$pkg_name"
    notarize "$work/pkg/$pkg_name"
    assess "$work/pkg/$pkg_name" --type install
fi

mv "$work/dmg/$dmg_name" "$work/pkg/$pkg_name" "$output/"
