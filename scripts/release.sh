#!/usr/bin/env bash
# Build the macOS release artifacts. See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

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

build=$(date -u +%Y%m%d%H%M)
revision=$(git -C "$repo_root" rev-parse --short HEAD)
mkdir -p "$repo_root/.build" "$repo_root/.cache/xcode-home" "$out_root"
work=$(mktemp -d "$repo_root/.build/release.XXXXXXXX")
artifacts="$work/artifacts"
image_mount="$work/mount"
mkdir "$artifacts" "$image_mount"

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

version=
for app in Host Controller; do
    # The scheme keeps the target name; the built product carries the installed app name.
    product="MacDesktop $app.app"
    printf '\n==> %s Release build (%s)\n' "$app" "$build"
    signing=()
    if [[ $ci == yes ]]; then
        signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
    fi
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

    volume=$(plutil -extract CFBundleDisplayName raw -o - "$plist")
    staging="$work/$app"
    mkdir -p "$staging/.background"
    ditto "$bundle" "$staging/$product"
    ln -s /Applications "$staging/Applications"
    cp "$repo_root/scripts/dmg-background.png" "$staging/.background/background.png"
    python3 "$repo_root/scripts/dmg_layout.py" "$staging" "$product" "$volume"
    image="$work/$app.dmg"
    hdiutil makehybrid -quiet -hfs -hfs-volume-name "$volume" -hfs-openfolder "$staging" \
        -o "$image" "$staging"
    hdiutil attach -quiet -readwrite -nobrowse -noautoopen -mountpoint "$image_mount" "$image"
    # makehybrid sets legacy Finder types on bundle resources. Strict signatures reject them.
    xattr -rs -d com.apple.FinderInfo "$image_mount/$product"
    codesign --verify --deep --strict --verbose=2 "$image_mount/$product"
    hdiutil detach -quiet "$image_mount"
    hdiutil convert "$image" -quiet -format UDZO -o "$artifacts/$app-$version.dmg"
done

printf '\n==> Build macOS Go service (arm64 and amd64)\n'
(
    cd "$repo_root/server"
    export GOOS=darwin CGO_ENABLED=0
    export GOPATH="$repo_root/.cache/go"
    export GOCACHE="$repo_root/.cache/go-build"
    export GOMODCACHE="$repo_root/.cache/go-mod"
    for arch in arm64 amd64; do
        GOARCH="$arch" go build -trimpath -o "$work/server-$arch" .
    done
)
xcrun lipo -create "$work/server-arm64" "$work/server-amd64" -output "$artifacts/mac-desktop-server"
chmod 755 "$artifacts/mac-desktop-server"
for script in install-macos-server.sh uninstall-macos-server.sh; do
    install -m 755 "$repo_root/scripts/$script" "$artifacts/$script"
done
(
    cd "$artifacts"
    shasum -a 256 ./*.dmg mac-desktop-server ./*.sh >SHA256SUMS
)

# Rename the completed directory so a failed build never publishes a partial release.
python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$artifacts" "$out_root/$version"
printf '\nRelease %s (%s): %s\n' "$version" "$build" "$out_root/$version"
