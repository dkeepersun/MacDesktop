#!/usr/bin/env bash
# Run by Xcode as a build phase of both apps, after Sparkle.framework is embedded and before the app is signed
# (DKS-503). Neither app uses App Sandbox, so Sparkle's Installer and Downloader XPC services are not needed and
# are removed. Xcode re-signs only the embedded framework itself, so Sparkle's Autoupdate and Updater.app are
# signed here with the app's identity and Hardened Runtime, then the framework once more.
set -euo pipefail

framework="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/Sparkle.framework"
if [[ ! -d $framework ]]; then
    printf 'error: %s does not embed Sparkle.framework\n' "$FULL_PRODUCT_NAME" >&2
    exit 1
fi
rm -rf "$framework/Versions/Current/XPCServices" "$framework/XPCServices"

# The unsigned builds of scripts/verify.sh only need the layout.
[[ ${CODE_SIGNING_ALLOWED:-NO} == YES ]] || exit 0
identity=${EXPANDED_CODE_SIGN_IDENTITY:-}
if [[ -z $identity ]]; then
    printf 'error: no code signing identity to sign Sparkle with\n' >&2
    exit 1
fi
# Like Xcode: no secure timestamp unless the build asks for one (scripts/release.sh does with Developer ID).
read -r -a flags <<<"${OTHER_CODE_SIGN_FLAGS:-}"
[[ " ${flags[*]-} " == *" --timestamp"* ]] || flags+=(--timestamp=none)

sign() {
    /usr/bin/codesign --force --sign "$identity" --options runtime "${flags[@]}" "$@"
}
sign "$framework/Versions/Current/Autoupdate"
sign "$framework/Versions/Current/Updater.app"
sign --preserve-metadata=identifier,entitlements "$framework/Versions/Current"
