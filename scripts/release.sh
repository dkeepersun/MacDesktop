#!/usr/bin/env bash
# Build the release artifacts: a DMG, a .pkg and a Sparkle update archive (zip) for each app, the Go service
# packages for macOS, linux-amd64 and linux-arm64, the two signed appcasts and SHA256SUMS. With --publish,
# upload them to a GitHub Release of dkeepersun/MacDesktop. See docs/release.md and ADR 0007.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
notary_profile="${NOTARY_PROFILE:-mac-desktop-notary}"
github_repo=dkeepersun/MacDesktop
# The EdDSA key's keychain account: this project's own, not Sparkle's default "ed25519" that every Sparkle
# project on the Mac shares. scripts/setup-update-signing.sh uses the same one.
sparkle_account=com.dkeepersun.macdesktop

fail() {
    printf 'release: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'Usage: %s [--ci output-directory | --publish [--notes file]]\n' "$0" >&2
    exit 2
}

out_root="$repo_root/dist/releases"
ci=no
publish=no
notes_file=
while (($#)); do
    case $1 in
        --ci) [[ $# -ge 2 ]] || usage; ci=yes; out_root=$2; shift 2 ;;
        --publish) publish=yes; shift ;;
        --notes) [[ $# -ge 2 ]] || usage; notes_file=$2; shift 2 ;;
        *) usage ;;
    esac
done
[[ $ci == no || $publish == no ]] || usage
[[ -z $notes_file || $publish == yes ]] || usage
[[ "${CODEX_SANDBOX:-}" != seatbelt ]] ||
    fail "Xcode signing is unavailable inside the Codex sandbox"
if [[ -n $notes_file ]]; then
    [[ -s $notes_file ]] || fail "发行说明文件不存在或是空的：$notes_file"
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

unsigned_notice='the .pkg files are not signed and nothing is notarized'
signing=()
package_options=()
expected_version=
appcasts=no
if [[ $ci == yes ]]; then
    # CI has no certificates: sign the apps ad hoc and never touch the keychain.
    signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
    printf 'release: --ci signs the apps ad hoc; %s\n' "$unsigned_notice"
    printf 'release: --ci 不读钥匙串里的 EdDSA 私钥，不生成 appcast\n'
else
    settings=$(xcodebuild -project "$repo_root/macOS/RemoteDesktop.xcodeproj" -scheme Host -configuration Release \
        -showBuildSettings 2>"$work/build-settings.err") || {
        settings_status=$?
        cat "$work/build-settings.err" >&2
        printf 'release: 读不了 Xcode 构建设置，没有构建任何东西\n' >&2
        exit "$settings_status"
    }
    setting() {
        awk -v name="$1" '$1 == name && $2 == "=" && !found++ { print $3 }' <<<"$settings"
    }
    team=$(setting DEVELOPMENT_TEAM)
    expected_version=$(setting MARKETING_VERSION)
    [[ -n $team ]] || fail 'DEVELOPMENT_TEAM is not set in the Release configuration'
    [[ -n $expected_version ]] || fail 'MARKETING_VERSION is not set in the Release configuration'
    [[ ! -e $out_root/$expected_version ]] || fail "release already exists: $out_root/$expected_version"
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

    # The appcasts are signed with the EdDSA private key in the login keychain, which only
    # scripts/setup-update-signing.sh creates or imports. Its public key is the one built into both apps.
    sparkle="$work/sparkle"
    python3 "$repo_root/scripts/sparkle_tools.py" "$sparkle" ||
        fail '取不到 Sparkle 的命令行工具（见上面的原因），没有构建任何东西'
    # The public key as Xcode resolves it from macOS/Config/Updates.xcconfig, which is what goes into both apps'
    # SUPublicEDKey: Xcode reads "//" as the start of a comment, so a key written with a bare "//" is cut short.
    configured_key=$(setting SPARKLE_PUBLIC_ED_KEY)
    # generate_keys -p also fails when the keychain is locked or refuses access (DKS-680). Only its
    # "No existing signing key found" means there is no key; anything else stops the release.
    if keychain_key=$("$sparkle/generate_keys" --account "$sparkle_account" -p 2>"$work/generate_keys.err") &&
        [[ -n $keychain_key ]]; then
        [[ $keychain_key == "$configured_key" ]] ||
            fail "macOS/Config/Updates.xcconfig 里的 SPARKLE_PUBLIC_ED_KEY（${configured_key:-空}）和钥匙串里的" \
                 "EdDSA 私钥不配对（它的公钥是 ${keychain_key}）。运行 scripts/setup-update-signing.sh 检查，" \
                 '它会说明是该写入公钥还是该导入备份的私钥。'
        appcasts=yes
    elif [[ $keychain_key$(<"$work/generate_keys.err") != *"No existing signing key found"* ]]; then
        # Sparkle colours its errors on a terminal; the message goes on one line.
        keychain_error=$(printf '%s\n' "$keychain_key" "$(<"$work/generate_keys.err")" |
            sed $'s/\x1b\\[[0-9;]*m//g' | tr -s '\n' ' ')
        fail "读不了登录钥匙串里本项目（账户 ${sparkle_account}）的 Sparkle EdDSA 私钥，没有构建任何东西。" \
             "generate_keys 说：${keychain_error% }" \
             '登录钥匙串被锁时先解锁它；macOS 弹窗问 generate_keys 能否访问钥匙串时，输入登录密码并点「始终允许」。' \
             '还不行就在「钥匙串访问」里把登录钥匙串锁上再解锁，然后重试。'
    elif [[ $publish == yes ]]; then
        fail "登录钥匙串里没有本项目（账户 ${sparkle_account}）的 Sparkle EdDSA 私钥，发布不了自动更新。" \
             '先运行 scripts/setup-update-signing.sh（换了发布用的 Mac 时，用' \
             'scripts/setup-update-signing.sh --import <备份文件> 导入私钥）'
    else
        printf 'release: 登录钥匙串里没有 EdDSA 私钥（账户 %s），跳过 appcast，只出 DMG、.pkg 和 zip。要发自动更新，先运行 scripts/setup-update-signing.sh\n' \
            "$sparkle_account"
    fi
fi

tag=
if [[ $publish == yes ]]; then
    tag="v$expected_version-$build"
    gh auth status >/dev/null 2>&1 || fail 'gh 没有登录 GitHub。先运行 gh auth login，然后重试'
    changes=$(git -C "$repo_root" status --porcelain)
    [[ -z $changes ]] ||
        fail "工作区有未提交的改动或未跟踪的文件，发布只能从干净的提交构建。先提交或清理：" $'\n'"$changes"
    commit=$(git -C "$repo_root" rev-parse HEAD)
    gh api "repos/$github_repo/commits/$commit" --silent >/dev/null 2>&1 ||
        fail "HEAD（${revision}）还不在 GitHub 上。先 git push，然后重试"
    if tag_lookup=$(gh api "repos/$github_repo/git/ref/tags/$tag" --silent 2>&1); then
        fail "tag $tag 已存在于 ${github_repo}。等一分钟换一个构建号再发布，或者先删掉这个 tag"
    fi
    [[ $tag_lookup == *"HTTP 404"* ]] || fail "查不到 tag $tag 是否已存在：$tag_lookup"
fi

# The release notes go into the GitHub Release and, signed, into both appcasts. Without --notes they are the
# commit titles since the previous release tag (on --publish fetched first: the tags exist on GitHub).
notes="$work/notes.md"
if [[ -n $notes_file ]]; then
    cp "$notes_file" "$notes"
elif [[ $appcasts == yes ]]; then
    if [[ $publish == yes ]]; then
        git -C "$repo_root" fetch --quiet --tags origin || fail '取不到 GitHub 上的 tag，生成不了发行说明'
    fi
    if previous=$(git -C "$repo_root" describe --tags --abbrev=0 --match 'v[0-9]*' HEAD 2>/dev/null); then
        titles=$(git -C "$repo_root" log --no-merges --format='- %s' "$previous..HEAD")
        printf '%s 以来的变更：\n\n%s\n' "$previous" "${titles:-- 没有新的提交}" >"$notes"
    else
        printf '首个自动更新版本，提交 %s。\n' "$revision" >"$notes"
    fi
fi
[[ $publish == no ]] || printf 'release: 构建前的检查都通过了，构建完发布到 %s 的 %s\n' "$github_repo" "$tag"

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
    [[ -z $expected_version || $app_version == "$expected_version" ]] ||
        fail "$app version $app_version differs from MARKETING_VERSION $expected_version"

    # Xcode adds get-task-allow to code it signs for development unless the Release configuration turns that off
    # (CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO). Notarization rejects it, and on the Host it would lend screen
    # recording and accessibility to any process that attaches a debugger (DKS-646).
    python3 "$repo_root/scripts/check_app_bundle.py" --debug-entitlements "$bundle" ||
        fail "$product 里有允许调试器附加的代码（get-task-allow，见上面），没有打包"

    # The DMG, the .pkg and the update archive carry this same signed bundle.
    "$repo_root/scripts/package.sh" ${package_options[@]+"${package_options[@]}"} "$bundle" "$artifacts"
    ditto -c -k --sequesterRsrc --keepParent "$bundle" "$artifacts/MacDesktop-$app-$version-$build.zip"
done

printf '\n==> Go service packages\n'
"$repo_root/scripts/build-server-package.sh" "$version" "$build" "$artifacts" \
    macos-universal linux-amd64 linux-arm64 >/dev/null

feeds=()
if [[ $appcasts == yes ]]; then
    # Each appcast offers this release only. The apps read the appcast of the latest release, and its archive
    # address names this release's tag, so it stays valid after newer releases.
    download_prefix="https://github.com/$github_repo/releases/download/v$version-$build/"
    for app in Host Controller; do
        feed=$(tr '[:upper:]' '[:lower:]' <<<"appcast-$app.xml")
        archive="MacDesktop-$app-$version-$build"
        printf '\n==> %s\n' "$feed"
        # generate_appcast embeds release notes named like the archive and signs the feed and the notes,
        # because the apps set SURequireSignedFeed. No delta updates.
        feed_source="$work/$feed.source"
        mkdir "$feed_source"
        cp "$artifacts/$archive.zip" "$feed_source/"
        cp "$notes" "$feed_source/$archive.md"
        "$sparkle/generate_appcast" --account "$sparkle_account" --maximum-deltas 0 --embed-release-notes \
            --download-url-prefix "$download_prefix" -o "$artifacts/$feed" "$feed_source"
        signature=$(python3 "$repo_root/scripts/check_appcast.py" "$artifacts/$feed" "$artifacts/$archive.zip" \
            "$version" "$build" "$download_prefix") || fail "$feed 不能发布（见上面的原因）"
        "$sparkle/sign_update" --account "$sparkle_account" --verify "$artifacts/$feed" ||
            fail "$feed 的签名验证不通过"
        "$sparkle/sign_update" --account "$sparkle_account" --verify "$artifacts/$archive.zip" "$signature" ||
            fail "$archive.zip 的签名验证不通过"
        feeds+=("$feed")
    done
fi
(
    cd "$artifacts"
    shasum -a 256 MacDesktop-* ${feeds[@]+"${feeds[@]}"} >SHA256SUMS
)

# Rename the completed directory so a failed build never publishes a partial release.
release="$out_root/$version"
python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$artifacts" "$release"
printf '\nRelease %s (%s): %s\n' "$version" "$build" "$release"
printf 'GitHub Release tag: v%s-%s\n' "$version" "$build"
[[ $publish == yes ]] || exit 0

# Upload exactly these files: Sparkle finds the appcasts by name in the latest release.
uploads=()
for app in Host Controller; do
    uploads+=("MacDesktop-$app-$version.dmg" "MacDesktop-$app-$version.pkg" "MacDesktop-$app-$version-$build.zip")
done
for platform in macos-universal linux-amd64 linux-arm64; do
    uploads+=("MacDesktop-Server-$version-$platform.tar.gz")
done
uploads+=(appcast-host.xml appcast-controller.xml SHA256SUMS)
present=$(cd "$release" && find . -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)
wanted=$(printf '%s\n' "${uploads[@]}" | LC_ALL=C sort)
[[ $present == "$wanted" ]] ||
    fail "$release 里的文件和要上传的清单不一致，没有发布。" $'\n'"目录里：$present"$'\n'"清单：$wanted"

printf '\n==> GitHub Release %s\n' "$tag"
# A draft is invisible to the apps until every file is uploaded; publishing creates the tag at this commit
# and makes the release the latest one, whose appcasts the apps read.
(
    cd "$release"
    gh release create "$tag" --repo "$github_repo" --draft --target "$commit" \
        --title "${version}（${build}）" --notes-file "$notes" -- "${uploads[@]}"
) || fail "上传没有完成。App 看不到草稿 Release；GitHub 上已经有这个草稿时，补传并发布：" $'\n' \
    "  (cd '$release' && gh release upload $tag --repo $github_repo --clobber ${uploads[*]})" $'\n' \
    "  gh release edit $tag --repo $github_repo --draft=false --latest" $'\n' \
    "或者删掉草稿重新发布：gh release delete $tag --repo $github_repo --yes，再删掉 $release"
gh release edit "$tag" --repo "$github_repo" --draft=false --latest >/dev/null ||
    fail "文件都传上去了，但草稿没能发布。运行：gh release edit $tag --repo $github_repo --draft=false --latest"
printf '已发布：https://github.com/%s/releases/tag/%s\n' "$github_repo" "$tag"
