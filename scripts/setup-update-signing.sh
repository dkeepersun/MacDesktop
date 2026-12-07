#!/usr/bin/env bash
# One-time setup of the EdDSA key that signs the Sparkle update archives and appcasts (DKS-502, ADR 0007).
# dk runs it himself on the Mac he releases from: creating the key is creating a credential.
#
#   scripts/setup-update-signing.sh                 create the private key in the login keychain unless one
#                                                   exists, and write its public key into Updates.xcconfig
#   scripts/setup-update-signing.sh --export FILE   back the private key up into FILE (generate_keys -x)
#   scripts/setup-update-signing.sh --import FILE   restore a backed-up private key (generate_keys -f)
#
# The key lives under this project's own keychain account, not Sparkle's default "ed25519" that every Sparkle
# project on the Mac shares; scripts/release.sh uses the same account. Sparkle's own tools do the keychain work;
# this script never prints the private key. See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
xcconfig="$repo_root/macOS/Config/Updates.xcconfig"
setting=SPARKLE_PUBLIC_ED_KEY
account=com.dkeepersun.macdesktop
keychain_item="「Private key for signing Sparkle updates」（账户 ${account}）"

fail() {
    printf 'setup-update-signing: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'Usage: %s [--export FILE | --import FILE]\n' "$0" >&2
    exit 2
}

mode=setup
file=
case "$#:${1:-}" in
    0:) ;;
    2:--export) mode="export"; file=$2 ;;
    2:--import) mode="import"; file=$2 ;;
    *) usage ;;
esac

mkdir -p "$repo_root/.build"
work=$(mktemp -d "$repo_root/.build/update-signing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
sparkle="$work/sparkle"
python3 "$repo_root/scripts/sparkle_tools.py" "$sparkle" || fail '取不到 Sparkle 的命令行工具（见上面的原因）'

generate_keys() {
    "$sparkle/generate_keys" --account "$account" "$@"
}

# Set `key` to the public key of the project's private key in the login keychain. Return 1 when there is none.
# generate_keys -p also fails when the keychain is locked or refuses access: that stops the script, because
# creating or importing a key then would leave the committed public key without its private key (DKS-680).
read_keychain_key() {
    local error
    key=
    if key=$(generate_keys -p 2>"$work/generate_keys.err") && [[ -n $key ]]; then
        return 0
    fi
    error=$(printf '%s\n' "$key" "$(<"$work/generate_keys.err")")
    key=
    [[ $error != *"No existing signing key found"* ]] || return 1
    # Sparkle colours its errors on a terminal; the message goes on one line.
    error=$(printf '%s\n' "$error" | sed $'s/\x1b\\[[0-9;]*m//g' | tr -s '\n' ' ')
    fail "读不了登录钥匙串里本项目（账户 ${account}）的 Sparkle EdDSA 私钥，什么都没有改。" \
         "generate_keys 说：${error% }" \
         '登录钥匙串被锁时先解锁它；macOS 弹窗问 generate_keys 能否访问钥匙串时，输入登录密码并点「始终允许」。' \
         '还不行就在「钥匙串访问」里把登录钥匙串锁上再解锁，然后重试。'
}

# The value as Xcode reads it: "//" starts a comment, and "$()" (an empty setting) expands to nothing.
configured_key() {
    awk -v name="$setting" '{ sub(/\/\/.*/, "") } $1 == name && $2 == "=" { v = $3; gsub(/\$\(\)/, "", v); print v }' \
        "$xcconfig"
}

# Write the keychain's public key into the one SPARKLE_PUBLIC_ED_KEY line, or explain why not.
write_public_key() {
    local key=$1 configured
    [[ $key =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail "generate_keys 给出的公钥格式不对：$key"
    grep -Eq "^${setting}[[:space:]]*=" "$xcconfig" || fail "$xcconfig 里没有 $setting 这一行"
    configured=$(configured_key)
    if [[ $configured == "$key" ]]; then
        printf '%s 里已经是这个公钥，不用改。\n' "macOS/Config/Updates.xcconfig"
        return
    fi
    [[ -z $configured ]] ||
        fail "Updates.xcconfig 里已经有另一个公钥 ${configured}，钥匙串里的私钥对应的是 ${key}。" \
             '已发布的 App 只认仓库里那个公钥。如果换了发布用的 Mac，从备份导入原来的私钥：' \
             "先在「钥匙串访问」里删掉${keychain_item}，再运行 $0 --import <备份文件>。" \
             "确定要换一个密钥时，先手动清空 $setting 这一行的值，再运行本脚本。"
    # A base64 key can contain "//", which Xcode would read as a comment and cut the key short. Written as
    # "/$()/", Xcode puts the "//" back (DKS-505).
    awk -v name="$setting" -v key="$key" \
        'BEGIN { while (index(key, "//")) sub(/\/\//, "/$()/", key) }
         $1 == name && $2 == "=" { print name " = " key; next } { print }' "$xcconfig" >"$work/Updates.xcconfig"
    cat "$work/Updates.xcconfig" >"$xcconfig"
    [[ $(configured_key) == "$key" ]] || fail "写进 $xcconfig 的公钥读回来不对：$(configured_key)"
    printf '公钥已写进 macOS/Config/Updates.xcconfig：%s = %s\n' "$setting" "$key"
    [[ $key != *//* ]] ||
        printf "（公钥里有「//」，Xcode 会把它当成注释的开头，所以文件里写成「/\$()/」，构建时还原成「//」。）\n"
    printf '把这一行的改动提交并推送，之后构建的主机和控制端才认这个密钥签的更新：\n'
    printf '  git add macOS/Config/Updates.xcconfig && git commit -m "写入 Sparkle 更新签名公钥"\n'
}

print_backup_help() {
    cat <<EOF

私钥只在这台 Mac 的登录钥匙串里：${keychain_item}。丢了它，已经装好的主机和控制端
就再也收不到自动更新，只能等换 Developer ID 那一次手动重装。请马上离线备份一份：

  $0 --export <文件>      导出私钥（就是 Sparkle 的 generate_keys --account $account -x <文件>）
                          文件直接写到加密的 U 盘，或者先写到不同步的位置（例如 ~/ 下）再存进
                          密码管理器，然后删掉它。不要放在 iCloud Drive、桌面或文稿目录里：
                          打开了「桌面与文稿」同步时，它们会被传到 iCloud。

在另一台 Mac 上恢复：

  $0 --import <文件>      导入私钥（就是 Sparkle 的 generate_keys --account $account -f <文件>）
EOF
}

case $mode in
    setup)
        if read_keychain_key; then
            printf '登录钥匙串里已经有本项目（账户 %s）的 Sparkle EdDSA 私钥，不重新生成。\n' "$account"
        else
            printf '在登录钥匙串里生成 Sparkle 的 EdDSA 私钥（账户 %s）。macOS 可能请你允许 generate_keys 访问钥匙串，点「允许」。\n' \
                "$account"
            generate_keys >/dev/null || fail 'generate_keys 没能生成私钥（见上面的原因）'
            read_keychain_key || fail '生成之后仍然读不到私钥，请在「钥匙串访问」里检查'
            printf '已生成新的私钥。\n'
        fi
        write_public_key "$key"
        print_backup_help
        ;;
    export)
        [[ ! -e $file ]] || fail "$file 已经存在，不覆盖。换一个文件名"
        read_keychain_key || fail "登录钥匙串里没有本项目（账户 ${account}）的 Sparkle EdDSA 私钥，没有可导出的"
        # umask 077: the file is never readable by others, not even before the chmod below.
        (umask 077 && generate_keys -x "$file" >/dev/null) || fail 'generate_keys 没能导出私钥（见上面的原因）'
        chmod 600 "$file"
        printf '私钥已导出到 %s（权限 600）。存进加密的 U 盘或密码管理器后，删掉这个文件。\n' "$file"
        ;;
    import)
        [[ -f $file ]] || fail "找不到备份文件 $file"
        if read_keychain_key; then
            fail "登录钥匙串里已经有私钥（公钥 ${key}），不导入。要换成备份里的私钥，先在「钥匙串访问」里删掉" \
                 "${keychain_item}，再重新运行。"
        fi
        generate_keys -f "$file" >/dev/null || fail 'generate_keys 没能导入私钥（见上面的原因）'
        read_keychain_key || fail '导入之后仍然读不到私钥，请在「钥匙串访问」里检查'
        printf '私钥已导入登录钥匙串（账户 %s）。\n' "$account"
        write_public_key "$key"
        ;;
esac
