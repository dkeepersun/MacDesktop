#!/usr/bin/env bash
# One-time setup of the EdDSA key that signs the Sparkle update archives and appcasts (DKS-502, ADR 0007).
# dk runs it himself on the Mac he releases from: creating the key is creating a credential.
#
#   scripts/setup-update-signing.sh                 create the private key in the login keychain unless one
#                                                   exists, and write its public key into Updates.xcconfig
#   scripts/setup-update-signing.sh --export FILE   back the private key up into FILE (generate_keys -x)
#   scripts/setup-update-signing.sh --import FILE   restore a backed-up private key (generate_keys -f)
#
# Sparkle's own tools do the keychain work; this script never prints the private key. See docs/release.md.
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
xcconfig="$repo_root/macOS/Config/Updates.xcconfig"
setting=SPARKLE_PUBLIC_ED_KEY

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

keychain_key() {
    "$sparkle/generate_keys" -p 2>/dev/null
}

configured_key() {
    awk -v name="$setting" '$1 == name && $2 == "=" { print $3 }' "$xcconfig"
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
             "先在「钥匙串访问」里删掉「Private key for signing Sparkle updates」，再运行 $0 --import <备份文件>。" \
             "确定要换一个密钥时，先手动清空 $setting 这一行的值，再运行本脚本。"
    awk -v name="$setting" -v key="$key" \
        '$1 == name && $2 == "=" { print name " = " key; next } { print }' "$xcconfig" >"$work/Updates.xcconfig"
    cat "$work/Updates.xcconfig" >"$xcconfig"
    printf '公钥已写进 macOS/Config/Updates.xcconfig：%s = %s\n' "$setting" "$key"
    printf '把这一行的改动提交并推送，之后构建的主机和控制端才认这个密钥签的更新：\n'
    printf '  git add macOS/Config/Updates.xcconfig && git commit -m "写入 Sparkle 更新签名公钥"\n'
}

print_backup_help() {
    cat <<EOF

私钥只在这台 Mac 的登录钥匙串里（「Private key for signing Sparkle updates」）。丢了它，已经装好的主机和控制端
就再也收不到自动更新，只能等换 Developer ID 那一次手动重装。请马上离线备份一份：

  $0 --export <文件>      导出私钥（就是 Sparkle 的 generate_keys -x <文件>）
                          把文件存进密码管理器或加密的 U 盘，然后删掉这个文件

在另一台 Mac 上恢复：

  $0 --import <文件>      导入私钥（就是 Sparkle 的 generate_keys -f <文件>）
EOF
}

case $mode in
    setup)
        if key=$(keychain_key) && [[ -n $key ]]; then
            printf '登录钥匙串里已经有 Sparkle 的 EdDSA 私钥，不重新生成。\n'
        else
            printf '在登录钥匙串里生成 Sparkle 的 EdDSA 私钥。macOS 可能请你允许 generate_keys 访问钥匙串，点「允许」。\n'
            "$sparkle/generate_keys" >/dev/null || fail 'generate_keys 没能生成私钥（见上面的原因）'
            key=$(keychain_key) || fail '生成之后仍然读不到私钥，请在「钥匙串访问」里检查'
            printf '已生成新的私钥。\n'
        fi
        write_public_key "$key"
        print_backup_help
        ;;
    export)
        [[ ! -e $file ]] || fail "$file 已经存在，不覆盖。换一个文件名"
        keychain_key >/dev/null || fail '登录钥匙串里没有 Sparkle 的 EdDSA 私钥，没有可导出的'
        "$sparkle/generate_keys" -x "$file" >/dev/null || fail 'generate_keys 没能导出私钥（见上面的原因）'
        chmod 600 "$file"
        printf '私钥已导出到 %s（权限 600）。存进密码管理器或加密的 U 盘后，删掉这个文件。\n' "$file"
        ;;
    import)
        [[ -f $file ]] || fail "找不到备份文件 $file"
        if key=$(keychain_key) && [[ -n $key ]]; then
            fail "登录钥匙串里已经有私钥（公钥 ${key}），不导入。要换成备份里的私钥，先在「钥匙串访问」里删掉" \
                 '「Private key for signing Sparkle updates」，再重新运行。'
        fi
        "$sparkle/generate_keys" -f "$file" >/dev/null || fail 'generate_keys 没能导入私钥（见上面的原因）'
        key=$(keychain_key) || fail '导入之后仍然读不到私钥，请在「钥匙串访问」里检查'
        printf '私钥已导入登录钥匙串。\n'
        write_public_key "$key"
        ;;
esac
